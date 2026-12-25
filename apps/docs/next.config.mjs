import nextra from "nextra";

const withNextra = nextra({
  defaultShowCopyCode: true,
  // Reason codes and SDK calls live in code blocks, so search reads those too.
  search: { codeblocks: true },
  mdxOptions: {
    rehypePrettyCodeOptions: {
      theme: { light: "vitesse-light", dark: "vitesse-dark" },
    },
  },
});

export default withNextra({
  output: "export",
  images: { unoptimized: true },
  trailingSlash: false,
});
