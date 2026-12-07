import nextra from "nextra";

const withNextra = nextra({
  theme: "nextra-theme-docs",
  themeConfig: "./theme.config.tsx",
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
