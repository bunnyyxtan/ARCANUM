import Link from "next/link";
import { ArcanumMark } from "./mark";

const REPOSITORY = "https://github.com/bunnyyxtan/ARCANUM";

const COLUMNS = [
  {
    title: "Start",
    links: [
      { label: "Overview", href: "/" },
      { label: "Get started", href: "/getting-started" },
      { label: "Agent quickstart", href: "/sdk/quickstart" },
      { label: "How it works", href: "/architecture" },
      { label: "Use cases", href: "/use-cases" },
      { label: "FAQ", href: "/faq" },
    ],
  },
  {
    title: "Build",
    links: [
      { label: "TypeScript SDK", href: "/sdk/typescript" },
      { label: "Python SDK", href: "/sdk/python" },
      { label: "Integrations", href: "/integrations" },
      { label: "Errors and reason codes", href: "/sdk/errors" },
      { label: "API reference", href: "/api-reference" },
    ],
  },
  {
    title: "Protocol",
    links: [
      { label: "Deployments", href: "/contracts/deployments" },
      { label: "Policies", href: "/concepts/policies" },
      { label: "Receipts", href: "/concepts/receipts" },
      { label: "Governance", href: "/governance" },
    ],
  },
  {
    title: "Trust",
    links: [
      { label: "Security", href: "/security" },
      { label: "Bug bounty", href: "/security/bug-bounty" },
      { label: "Community", href: "/community" },
      { label: "Status", href: "https://status.thearcanum.in" },
      { label: "Privacy", href: "https://thearcanum.in/privacy" },
      { label: "Terms", href: "https://thearcanum.in/terms" },
      { label: "Contact", href: "mailto:hello@thearcanum.in" },
    ],
  },
];

export function Footer() {
  const year = new Date().getFullYear();
  return (
    <footer className="arc-footer">
      <div className="arc-footer-inner">
        <div className="arc-footer-top">
          <div className="arc-footer-brand">
            <Link href="/" className="arc-footer-logo">
              <ArcanumMark size={28} />
              <span>Arcanum</span>
            </Link>
            <p>
              Governed, non-custodial USDC wallets for AI agents on Arc. Every payment is checked by
              the contract before any money moves.
            </p>
            <div className="arc-footer-actions">
              <a className="arc-btn" href="https://thearcanum.in">
                Visit website
                <span className="arc-btn-arrow" aria-hidden="true">
                  ↗
                </span>
              </a>
              <Link className="arc-btn arc-btn-ghost" href="/getting-started">
                Get started
              </Link>
            </div>
          </div>
          <nav className="arc-footer-nav" aria-label="Footer">
            {COLUMNS.map((column) => (
              <div key={column.title}>
                <h2>{column.title}</h2>
                <ul>
                  {column.links.map((link) => (
                    <li key={link.href}>
                      <Link href={link.href}>{link.label}</Link>
                    </li>
                  ))}
                </ul>
              </div>
            ))}
          </nav>
        </div>
        <div className="arc-footer-bottom">
          <p>
            © {year} Arcanum
            <span className="arc-footer-sep" aria-hidden="true" />
            Contracts and SDKs under Apache-2.0
          </p>
          <a className="arc-footer-github" href={REPOSITORY} aria-label="Arcanum on GitHub">
            <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
              <path
                fill="currentColor"
                d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0 0 16 8c0-4.42-3.58-8-8-8Z"
              />
            </svg>
            <span>GitHub</span>
          </a>
        </div>
        <p className="arc-footer-legal">
          Built on Arc Network. Arc is a trademark of Circle Internet Group, Inc. or its affiliates.
          Arcanum is an independent project and is not affiliated with, sponsored by, or endorsed by
          Circle Internet Group, Inc.
        </p>
      </div>
    </footer>
  );
}
