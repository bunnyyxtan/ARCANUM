"use client";

import type { Heading } from "nextra";
import { setMenu } from "nextra-theme-docs";
import { useEffect, useState } from "react";
import { createPortal } from "react-dom";

// Nextra 4 builds the phone menu outside the page, so it cannot list the page's headings there.
// This puts them back under the current page's name.
export function MobileToc({ toc }: { toc: Heading[] }) {
  const [current, setCurrent] = useState<Element | null>(null);
  const headings = toc.filter((heading) => heading.depth === 2);

  // On a folder's own page the folder is marked active too; the innermost entry is the page.
  // biome-ignore lint/correctness/useExhaustiveDependencies: a new page has a new list and menu entry
  useEffect(() => {
    setCurrent(document.querySelector(".nextra-mobile-nav li.active:not(:has(li.active))"));
  }, [toc]);

  if (!current || headings.length === 0) return null;
  return createPortal(
    <ul className="arc-mobile-toc">
      {headings.map(({ id, value }) => (
        <li key={id}>
          <a href={`#${id}`} onClick={() => setMenu(false)}>
            {value}
          </a>
        </li>
      ))}
    </ul>,
    current,
  );
}
