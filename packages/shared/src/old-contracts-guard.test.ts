import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

/**
 * The September and November 22 contract sets are gone from this repository. This test keeps
 * them gone: it scans every tracked file for their addresses and contract names, so an old
 * address or an old contract cannot slip back in by copy and paste.
 */

const OLD_ADDRESSES = [
  // September set
  "0xb2ae97dB77c8fdF8D9CE00743A4B095E4f2AdD8F",
  "0x836BEEa5C4382196393C5DF8bA345E09F7b20Bd4",
  "0x2a653D3d90BFA13bE9d8F9eB2Cc87578967128EF",
  "0x049d94DDCE32B06B5D16E496967f107B20Ef0a95",
  "0xb74De5aD09a75dea03f5ddD77A25e1Ca11724483",
  "0x77d9Da1f1a29f499da7f238a1CbD896c0Da27cAD",
  "0x722C2f83ca55503Cf3104bABeb3EaA9d676B1469",
  "0x7077A28C003D9274d45263b04Ac9cB9a58Ab5342",
  // November 22 set
  "0x15A0723088641E690b41FBC1aA79D1c8A69bf5bE",
  "0xcA34b2bbB3359be7d50f97BA163cb4b5F559ebeb",
  "0xA1C0D0F30861ee760e05c7757a326BB233047582",
  "0x581F3B457949024a91e68036344aE320C786253a",
  "0x730a2379D2961d408047C22c5b3b56970AF8E21c",
  "0x326a51059AA37be5a8aae4186dC371Cf796114Fd",
  "0x105d8E64AcF2bbBaC55C721452ECcf180FDcf4bD",
  "0x2E379cF68f2Ad1fC7Eb311FC678c2c0dDF2309A6",
  "0x513c3d083B56923a9d922CBa884e47c5106B62d0",
].map((address) => address.toLowerCase());

const OLD_NAMES = /\b(GuardedWallet|PolicyEngine|EscalationManager|WalletFactory)\b/;

/** Places that may still name the old set, each for a stated reason. */
const ALLOWED: readonly RegExp[] = [
  // This test lists the old set on purpose.
  /^packages\/shared\/src\/old-contracts-guard\.test\.ts$/,
  // Applied database migrations are history and are never edited.
  /^supabase\/migrations\//,
  // Dated posts and changelogs describe what was true on that date.
  /^apps\/docs\/content\/blog\//,
  /(^|\/)CHANGELOG[^/]*$/,
  // The one place the docs describe the earlier deployment, for wallets that still use it.
  /^apps\/docs\/content\/contracts\/deployments\.mdx$/,
  /^apps\/docs\/content\/governance\.mdx$/,
  // A test vector captured from a fork run; the council address in it is an input to a hash.
  /^apps\/web\/lib\/chain\/held\.test\.ts$/,
  // The live AnomalyOracle and VendorRegistry compile against these files. They must stay
  // byte-identical for the explorer's exact source match.
  /^packages\/contracts\/src\/(AnomalyOracle|VendorRegistry)\.sol$/,
  /^packages\/contracts\/src\/(interfaces|libraries)\//,
  /^packages\/contracts\/src\/protocol\//,
];

function repoRoot(): string | null {
  try {
    return execFileSync("git", ["rev-parse", "--show-toplevel"], { encoding: "utf8" }).trim();
  } catch {
    return null;
  }
}

const root = repoRoot();

describe.skipIf(!root)("the old contract sets stay out of the repository", () => {
  it("names no old address or old contract outside the allowed places", () => {
    const files = execFileSync("git", ["ls-files", "-z"], {
      cwd: root as string,
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    })
      .split("\0")
      .filter(Boolean)
      .filter((file) => !ALLOWED.some((rule) => rule.test(file)));

    const offenders: string[] = [];
    for (const file of files) {
      let text: string;
      try {
        text = readFileSync(join(root as string, file), "utf8");
      } catch {
        continue; // deleted in the working tree, or not readable
      }
      if (text.includes("\0")) continue; // binary
      const lower = text.toLowerCase();
      const address = OLD_ADDRESSES.find((value) => lower.includes(value));
      if (address) offenders.push(`${file}: old address ${address}`);
      const name = OLD_NAMES.exec(text);
      if (name) offenders.push(`${file}: old contract name ${name[1]}`);
    }

    expect(offenders).toEqual([]);
  });
});
