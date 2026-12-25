import { readdir, writeFile } from "node:fs/promises";
import { join, relative } from "node:path";
import { fullHistory, lastChanged } from "../last-changed";
import { SITE } from "../site";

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

const body = urls
  .map((path) => {
    const date = lastChanged(path);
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
