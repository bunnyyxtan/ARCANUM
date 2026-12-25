import type { Metadata } from "next";
import { generateStaticParamsFor, importPage } from "nextra/pages";
import { MobileToc } from "../../components/mobile-toc";
import { lastChanged } from "../../last-changed";
import { useMDXComponents as getMDXComponents } from "../../mdx-components";
import { SITE, pageMetadata } from "../../site";

type Props = { params: Promise<{ mdxPath?: string[] }> };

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

export const generateStaticParams = generateStaticParamsFor("mdxPath");

export async function generateMetadata({ params }: Props): Promise<Metadata> {
  const { mdxPath = [] } = await params;
  const { metadata } = await importPage(mdxPath);
  const path = mdxPath.length > 0 ? `/${mdxPath.join("/")}` : "";
  return pageMetadata({ title: metadata.title, description: metadata.description, path });
}

const Wrapper = getMDXComponents().wrapper;

export default async function Page({ params }: Props) {
  const { mdxPath = [] } = await params;
  const { default: MDXContent, toc, metadata, sourceCode } = await importPage(mdxPath);
  // Nextra dates a page by its file's last commit, which counts moves; show when the text changed.
  const changed = lastChanged(mdxPath.join("/"));
  // Midday, so the day is the same whatever time zone the site is built in.
  const timestamp = changed ? Date.parse(`${changed}T12:00:00Z`) : undefined;
  return (
    <Wrapper toc={toc} metadata={{ ...metadata, timestamp }} sourceCode={sourceCode}>
      <MobileToc toc={toc} />
      <MDXContent />
      {mdxPath.length === 0 && (
        <script
          type="application/ld+json"
          // biome-ignore lint/security/noDangerouslySetInnerHtml: static JSON-LD, `<` escaped above
          dangerouslySetInnerHTML={{ __html: STRUCTURED_DATA }}
        />
      )}
    </Wrapper>
  );
}
