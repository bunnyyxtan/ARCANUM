import type { AppProps } from "next/app";
import { Geist, Geist_Mono } from "next/font/google";
import Script from "next/script";
import { useEffect } from "react";
import "../styles/arcanum.css";

const geist = Geist({ subsets: ["latin"], display: "swap" });
const geistMono = Geist_Mono({ subsets: ["latin"], display: "swap" });

// Cloudflare Web Analytics: page views and load timing for the docs. Public token, set at build
// time; with none set nothing loads. The same site token as the main site covers this subdomain.
const CF_ANALYTICS_TOKEN = process.env.NEXT_PUBLIC_CF_ANALYTICS_TOKEN;

export default function App({ Component, pageProps }: AppProps) {
  useEffect(() => {
    if (process.env.NEXT_PUBLIC_ARCANUM_TELEMETRY !== "on") {
      return;
    }

    const key = process.env.NEXT_PUBLIC_POSTHOG_KEY;
    if (!key) {
      return;
    }

    void import("posthog-js").then(({ default: posthog }) => {
      posthog.init(key, {
        api_host: process.env.NEXT_PUBLIC_POSTHOG_HOST ?? "https://app.posthog.com",
        autocapture: false,
        capture_pageview: true,
        disable_session_recording: true,
      });
    });
  }, []);

  return (
    <>
      <style jsx global>{`
        :root {
          --arc-font-body: ${geist.style.fontFamily};
          --arc-font-mono: ${geistMono.style.fontFamily};
        }
      `}</style>
      <Component {...pageProps} />
      {CF_ANALYTICS_TOKEN && (
        <Script
          type="module"
          src="https://static.cloudflareinsights.com/beacon.min.js"
          data-cf-beacon={JSON.stringify({ token: CF_ANALYTICS_TOKEN })}
          strategy="afterInteractive"
        />
      )}
    </>
  );
}
