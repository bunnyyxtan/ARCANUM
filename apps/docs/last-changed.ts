import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";

const git = (...args: string[]) => {
  try {
    return execFileSync("git", args, { encoding: "utf8" }).trim();
  } catch {
    return "";
  }
};

// A shallow clone would give every page the same date, which is worse than none.
export const fullHistory = git("rev-parse", "--is-shallow-repository") === "false";

// When the page's text last changed (as YYYY-MM-DD), or "" when it cannot be told. Commits that
// only moved the file do not count: --follow reads past them and the filter leaves them out. A move
// that also edits the page does count, because -M100% sees it as a new file.
export function lastChanged(path: string): string {
  if (!fullHistory) return "";
  const base = join("content", path || "index");
  const source = [`${base}.mdx`, join(base, "index.mdx")].find(existsSync);
  if (!source) return "";
  return git("log", "--follow", "-M100%", "--diff-filter=AM", "-1", "--format=%cs", "--", source);
}
