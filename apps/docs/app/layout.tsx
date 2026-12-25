import type { Metadata, Viewport } from "next";
import { Geist, Geist_Mono } from "next/font/google";
import Script from "next/script";
import { Layout, Navbar } from "nextra-theme-docs";
import { Head } from "nextra/components";
import { getPageMap } from "nextra/page-map";
import type { ReactNode } from "react";
import "nextra-theme-docs/style.css";
import "../styles/arcanum.css";
import { Analytics } from "../components/analytics";
import { Footer } from "../components/footer";
import { HashHistory } from "../components/hash-history";
import { ArcanumMark } from "../components/mark";
import { Search } from "../components/search";
import { ThemeToggle } from "../components/theme-toggle";
import { SITE } from "../site";

const REPOSITORY = "https://github.com/bunnyyxtan/ARCANUM";

const geist = Geist({ subsets: ["latin"], display: "swap", variable: "--arc-font-body" });
const geistMono = Geist_Mono({ subsets: ["latin"], display: "swap", variable: "--arc-font-mono" });

// Cloudflare Web Analytics: page views and load timing for the docs. Public token, set at build
// time; with none set nothing loads. The same site token as the main site covers this subdomain.
const CF_ANALYTICS_TOKEN = process.env.NEXT_PUBLIC_CF_ANALYTICS_TOKEN;

export const metadata: Metadata = {
  metadataBase: new URL(SITE),
  icons: {
    icon: { url: "/icon.svg", type: "image/svg+xml" },
    apple: "/apple-touch-icon.png",
  },
};

export const viewport: Viewport = { viewportFit: "cover" };

function Logo() {
  return (
    <span className="arcanum-logo">
      <ArcanumMark />
      <span className="arcanum-logo-name">Arcanum</span>
      <span className="arcanum-logo-section">Docs</span>
    </span>
  );
}

export default async function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html
      lang="en"
      dir="ltr"
      className={`${geist.variable} ${geistMono.variable}`}
      suppressHydrationWarning
    >
      <Head
        color={{
          hue: { light: 14, dark: 16 },
          saturation: 100,
          lightness: { light: 40, dark: 56 },
        }}
        backgroundColor={{ light: "rgb(250,246,241)", dark: "rgb(23,20,18)" }}
      />
      <body>
        <Layout
          navbar={
            <Navbar logo={<Logo />} projectLink={REPOSITORY}>
              <ThemeToggle />
            </Navbar>
          }
          footer={<Footer />}
          search={<Search />}
          pageMap={await getPageMap()}
          docsRepositoryBase={`${REPOSITORY}/tree/main/apps/docs`}
          sidebar={{ defaultMenuCollapseLevel: 1, toggleButton: true }}
          copyPageButton={false}
          editLink={null}
          feedback={{ content: null }}
        >
          {children}
        </Layout>
        <Analytics />
        <HashHistory />
        {CF_ANALYTICS_TOKEN && (
          <Script
            type="module"
            src="https://static.cloudflareinsights.com/beacon.min.js"
            data-cf-beacon={JSON.stringify({ token: CF_ANALYTICS_TOKEN })}
            strategy="afterInteractive"
          />
        )}
      </body>
    </html>
  );
}
