import { Link, useMDXComponents as getThemeComponents } from "nextra-theme-docs";
import type { ComponentProps } from "react";

// The theme adds an arrow and a gap after plain-text outside links; wrapped text stays as written.
const PlainLink = ({ children, ...props }: ComponentProps<typeof Link>) => (
  <Link {...props}>
    <span>{children}</span>
  </Link>
);

const components = getThemeComponents({ a: PlainLink });

// Nextra loads this file by name: the components every page's Markdown is drawn with.
export const useMDXComponents = () => components;
