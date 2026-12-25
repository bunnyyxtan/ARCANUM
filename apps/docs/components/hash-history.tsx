"use client";

import { usePathname } from "next/navigation";
import { useEffect } from "react";

// A plain "#heading" link adds a history entry without the record Next.js keeps for each page, and
// Next.js ignores such entries on Back: the address changes but the page does not. Copy it over.
export function HashHistory() {
  const pathname = usePathname();

  // biome-ignore lint/correctness/useExhaustiveDependencies: each page has its own record
  useEffect(() => {
    const record = history.state;
    const keepRecord = () => {
      if (!history.state) history.replaceState(record, "");
    };
    window.addEventListener("hashchange", keepRecord);
    return () => window.removeEventListener("hashchange", keepRecord);
  }, [pathname]);

  return null;
}
