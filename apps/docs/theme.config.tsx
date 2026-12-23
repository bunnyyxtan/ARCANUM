import { useRouter } from "next/router";
import { type DocsThemeConfig, useConfig, useTheme } from "nextra-theme-docs";
import { useEffect, useState } from "react";
import { Footer } from "./components/footer";
import { ArcanumMark } from "./components/mark";

const REPOSITORY = "https://github.com/bunnyyxtan/ARCANUM";
const SITE = "https://docs.thearcanum.in";

// Names the docs site and links it to the organization described on thearcanum.in.
const STRUCTURED_DATA = JSON.stringify({
  "@context": "https://schema.org",
  "@type": "WebSite",
  "@id": `${SITE}/#website`,
  name: "Arcanum Docs",
  url: SITE,
  publisher: {
    "@type": "Organization",
    "@id": "https://thearcanum.in/#organization",
    name: "ARCANUM",
    url: "https://thearcanum.in",
  },
}).replace(/</g, "\\u003c");

function Logo() {
  return (
    <span className="arcanum-logo">
      <ArcanumMark />
      <span className="arcanum-logo-name">Arcanum</span>
      <span className="arcanum-logo-section">Docs</span>
    </span>
  );
}

function HeaderThemeToggle() {
  const { resolvedTheme, setTheme } = useTheme();
  const [mounted, setMounted] = useState(false);
  useEffect(() => setMounted(true), []);
  const isDark = mounted && resolvedTheme === "dark";
  const label = isDark ? "Switch to light theme" : "Switch to dark theme";
  return (
    <button
      type="button"
      className="arcanum-theme-toggle"
      aria-label={label}
      title={label}
      onClick={() => setTheme(isDark ? "light" : "dark")}
    >
      <svg
        viewBox="0 0 20 20"
        width="18"
        height="18"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.5"
        aria-hidden="true"
      >
        {isDark ? (
          <>
            <circle cx="10" cy="10" r="3.5" />
            <path d="M10 2v2M10 16v2M2 10h2M16 10h2M4.3 4.3l1.4 1.4M14.3 14.3l1.4 1.4M15.7 4.3l-1.4 1.4M5.7 14.3l-1.4 1.4" />
          </>
        ) : (
          <path d="M16 12.2A6.5 6.5 0 0 1 7.8 4a6.5 6.5 0 1 0 8.2 8.2Z" />
        )}
      </svg>
    </button>
  );
}

function Head() {
  const { title, frontMatter } = useConfig();
  const { asPath } = useRouter();
  const path = asPath.split(/[?#]/)[0] ?? "/";
  const url = `${SITE}${path === "/" ? "" : path}`;
  const pageTitle = title === "Home" ? "Arcanum Docs" : `${title} | Arcanum Docs`;
  const description =
    frontMatter.description ??
    "Documentation for Arcanum: governed, non-custodial USDC wallets for AI agents on Arc.";
  return (
    <>
      <title>{pageTitle}</title>
      <meta property="og:title" content={pageTitle} />
      <meta name="description" content={description} />
      <meta property="og:description" content={description} />
      <meta property="og:type" content="website" />
      <meta property="og:site_name" content="Arcanum Docs" />
      <meta property="og:url" content={url} />
      <meta property="og:image" content="https://thearcanum.in/share.jpg" />
      <meta name="twitter:card" content="summary_large_image" />
      <link rel="canonical" href={url} />
      <link rel="icon" href="/icon.svg" type="image/svg+xml" />
      <link rel="apple-touch-icon" href="/apple-touch-icon.png" />
      {path === "/" && (
        <script
          type="application/ld+json"
          // biome-ignore lint/security/noDangerouslySetInnerHtml: static JSON-LD, `<` escaped above
          dangerouslySetInnerHTML={{ __html: STRUCTURED_DATA }}
        />
      )}
    </>
  );
}

const config: DocsThemeConfig = {
  logo: <Logo />,
  head: Head,
  project: { link: REPOSITORY },
  navbar: { extraContent: HeaderThemeToggle },
  docsRepositoryBase: `${REPOSITORY}/tree/main/apps/docs`,
  color: {
    hue: { light: 14, dark: 16 },
    saturation: 100,
    lightness: { light: 40, dark: 56 },
  },
  backgroundColor: { light: "250,246,241", dark: "23,20,18" },
  sidebar: { defaultMenuCollapseLevel: 1, toggleButton: true },
  toc: { backToTop: true },
  editLink: { component: null },
  feedback: { content: null },
  footer: { component: Footer },
};

export default config;
