import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { readdir, writeFile } from "node:fs/promises";
import { join, relative } from "node:path";

const SITE = "https://docs.thearcanum.in";
const OUT = "out";

async function pages(dir: string): Promise<string[]> {
  const found: string[] = [];
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (!entry.name.startsWith("_")) found.push(...(await pages(path)));
    } else if (entry.name.endsWith(".html") && entry.name !== "404.html") {
      found.push(path);
    }
  }
  return found;
}

const urls = (await pages(OUT))
  .map((file) =>
    relative(OUT, file)
      .replaceAll("\\", "/")
      .replace(/\.html$/, ""),
  )
  .map((path) => (path === "index" ? "" : path.replace(/\/index$/, "")))
  .sort();

const git = (...args: string[]) => {
  try {
    return execFileSync("git", args, { encoding: "utf8" }).trim();
  } catch {
    return "";
  }
};

// A shallow clone would give every page the same date, which is worse than none.
const fullHistory = git("rev-parse", "--is-shallow-repository") === "false";

// Date of the last commit that touched the page's source, or none when it cannot be told.
function lastmod(path: string): string {
  if (!fullHistory) return "";
  const base = join("pages", path || "index");
  const source = [`${base}.mdx`, `${base}.md`, join(base, "index.mdx")].find(existsSync);
  return source ? git("log", "-1", "--format=%cs", "--", source) : "";
}

const body = urls
  .map((path) => {
    const date = lastmod(path);
    return `  <url><loc>${SITE}/${path}</loc>${date ? `<lastmod>${date}</lastmod>` : ""}</url>`;
  })
  .join("\n");
await writeFile(
  join(OUT, "sitemap.xml"),
  `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${body}\n</urlset>\n`,
);
const dated = (body.match(/<lastmod>/g) ?? []).length;
console.log(
  `sitemap.xml: ${urls.length} pages, ${dated} dated${fullHistory ? "" : " (shallow clone, no dates)"}`,
);
