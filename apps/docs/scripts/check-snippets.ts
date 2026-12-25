import { spawnSync } from "node:child_process";
import { glob, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { join, resolve } from "node:path";

// Type-checks every ts/tsx block in the docs against the SDK in this repo, and syntax-checks every
// Python block. A block that cannot stand alone (a fragment) opts out with a line
// "// snippet: skip" (or "# snippet: skip" in Python); the summary counts those.
const require = createRequire(import.meta.url);
const DIR = resolve(".snippets");
const SDK = resolve("../../packages/sdk/src");

type Block = { lang: "ts" | "py"; code: string; file: string; line: number };
const blocks: Block[] = [];

for await (const file of glob("content/**/*.mdx")) {
  const source = await readFile(file, "utf8");
  for (const match of source.matchAll(/```(ts|tsx|py|python)\n([\s\S]*?)```/g)) {
    const line = source.slice(0, match.index).split("\n").length + 1;
    blocks.push({
      lang: match[1]?.startsWith("py") ? "py" : "ts",
      code: match[2] ?? "",
      file,
      line,
    });
  }
}

// Finding nothing means the folder moved, not that every sample is fine.
if (blocks.length === 0) throw new Error("No code samples found in content/");

const skipped = (b: Block) => /(\/\/|#) snippet: skip/.test(b.code);
const toCheck = blocks.filter((b) => !skipped(b));
const failures: string[] = [];

await rm(DIR, { recursive: true, force: true });
await mkdir(DIR, { recursive: true });

try {
  const names = new Map<string, Block>();
  toCheck
    .filter((b) => b.lang === "ts")
    .forEach((block, i) => {
      names.set(`snippet-${i}.ts`, block);
    });
  for (const [name, block] of names) await writeFile(join(DIR, name), `${block.code}\nexport {}\n`);
  // Many snippets continue an earlier step and use what it defined. Those names are declared loose;
  // everything a snippet imports or calls on the SDK is still checked against its real types.
  const carried = [
    "wallet",
    "usdc",
    "USDC",
    "vendor",
    "payment",
    "intent",
    "arc",
    "call",
    "council",
    "councilMembers",
    "agentAddress",
    "ownerClient",
    "publicClient",
    "escalationId",
    "alice",
    "bob",
    "carol",
    "parseUnits",
    "encodeFunctionData",
    "ArcanumWalletAbi",
    "EscalationCouncilAbi",
  ];
  await writeFile(
    join(DIR, "carried.d.ts"),
    `${carried.map((name) => `declare const ${name}: any;`).join("\n")}\n`,
  );
  await writeFile(
    join(DIR, "tsconfig.json"),
    JSON.stringify({
      compilerOptions: {
        target: "ES2022",
        lib: ["ES2024", "DOM"],
        module: "ESNext",
        moduleResolution: "Bundler",
        strict: true,
        noEmit: true,
        skipLibCheck: true,
        types: ["node"],
        baseUrl: ".",
        paths: {
          "arcanum-sdk": [`${SDK}/index.ts`],
          "arcanum-sdk/chains": [`${SDK}/chains.ts`],
          "arcanum-sdk/wallet": [`${SDK}/wallet.ts`],
          "arcanum-sdk/circle": [`${SDK}/circle.ts`],
        },
      },
      include: ["*.ts"],
    }),
  );
  const tsc = require.resolve("typescript/bin/tsc");
  const run = spawnSync(
    process.execPath,
    [tsc, "-p", join(DIR, "tsconfig.json"), "--pretty", "false"],
    { encoding: "utf8" },
  );
  const output = `${run.stdout}${run.stderr}`;
  for (const line of output.split(/\r?\n/)) {
    const m = line.match(/^(?:.*[\\/])?(snippet-\d+\.ts)\((\d+),\d+\): (.*)$/);
    if (!m) continue;
    const block = names.get(m[1] ?? "");
    if (block) failures.push(`${block.file}:${block.line + Number(m[2]) - 1}: ${m[3]}`);
  }
  // tsc failed but no error pointed at a snippet: report its output instead of passing silently.
  if (run.status !== 0 && failures.length === 0) failures.push(`tsc failed:\n${output}`);

  for (const [i, block] of toCheck.filter((b) => b.lang === "py").entries()) {
    const path = join(DIR, `snippet-${i}.py`);
    await writeFile(path, block.code);
    const py = spawnSync("python", ["-I", "-m", "py_compile", path], { encoding: "utf8" });
    if (py.status !== 0) {
      const why = py.stderr.trim().split("\n").at(-1);
      failures.push(`${block.file}:${block.line}: Python syntax error: ${why}`);
    }
  }
} finally {
  await rm(DIR, { recursive: true, force: true });
}

const typescriptCount = toCheck.filter((b) => b.lang === "ts").length;
const pythonCount = toCheck.length - typescriptCount;
console.log(
  `Checked ${typescriptCount} TypeScript and ${pythonCount} Python snippets, skipped ${blocks.length - toCheck.length}.`,
);
if (failures.length > 0) {
  console.error(`\n${failures.length} problem(s):\n${failures.join("\n")}`);
  process.exit(1);
}
