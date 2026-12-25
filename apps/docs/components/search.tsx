"use client";

import { Search as ThemeSearch } from "nextra/components";

const PAGEFIND: string = "/_pagefind/pagefind.js";
let ranked = false;

// Puts the page named after the word first: "escalation" finds Escalations before EscalationCouncil.
// Start the module before setting this: until it has started it keeps only the last settings it
// was given, and the theme sets its own. If it cannot load, the theme shows the error.
async function rank() {
  if (ranked) return;
  ranked = true;
  const pagefind = await import(/* webpackIgnore: true */ PAGEFIND).catch(() => null);
  await pagefind?.init();
  await pagefind?.options({ ranking: { termSimilarity: 10 } });
}

export const Search = () => <ThemeSearch onSearch={() => void rank()} />;
