import NotFoundText from "../components/not-found.mdx";
import { useMDXComponents as getMDXComponents } from "../mdx-components";
import { pageMetadata } from "../site";

const page = { title: "Page not found", filePath: "", searchable: false };

export const metadata = pageMetadata({
  title: page.title,
  description: "This page does not exist in the Arcanum docs.",
});

const Wrapper = getMDXComponents().wrapper;

export default function NotFound() {
  return (
    <Wrapper toc={[]} metadata={page} sourceCode="">
      <NotFoundText />
    </Wrapper>
  );
}
