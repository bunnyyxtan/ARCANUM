import type { Metadata } from "next";

export const SITE = "https://docs.thearcanum.in";

const FALLBACK_DESCRIPTION =
  "Documentation for Arcanum: governed, non-custodial USDC wallets for AI agents on Arc.";

type Page = { title: string; description?: string | null; path?: string };

// Search and link-preview tags for one page. Without a path (the 404) there is no canonical URL.
export function pageMetadata({ title, description, path }: Page): Metadata {
  const pageTitle = `${title} | Arcanum Docs`;
  const about = description ?? FALLBACK_DESCRIPTION;
  const url = path === undefined ? undefined : `${SITE}${path}`;
  return {
    title: pageTitle,
    description: about,
    alternates: url ? { canonical: url } : undefined,
    openGraph: {
      title: pageTitle,
      description: about,
      type: "website",
      siteName: "Arcanum Docs",
      url,
      images: "https://thearcanum.in/share.jpg",
    },
    twitter: { card: "summary_large_image" },
  };
}
