import type { ReactNode } from "react";

// Replaces nextra/components Callout: line icons instead of emoji, no coloured edge.
type CalloutProps = {
  type?: "default" | "info" | "warning" | "error";
  children: ReactNode;
};

function InfoIcon() {
  return (
    <>
      <circle cx="12" cy="12" r="9" />
      <path d="M12 16v-4.5M12 8h.01" />
    </>
  );
}

function AlertIcon() {
  return (
    <path d="M10.3 4.2 2.6 17.5A2 2 0 0 0 4.3 20.5h15.4a2 2 0 0 0 1.7-3L13.7 4.2a2 2 0 0 0-3.4 0ZM12 9.5v4M12 17h.01" />
  );
}

export function Callout({ type = "default", children }: CalloutProps) {
  const isAlert = type === "warning" || type === "error";
  return (
    <aside className="arc-note" data-type={isAlert ? "warning" : "info"}>
      <svg
        className="arc-note-icon"
        viewBox="0 0 24 24"
        width="16"
        height="16"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        {isAlert ? <AlertIcon /> : <InfoIcon />}
      </svg>
      <div className="arc-note-body">{children}</div>
    </aside>
  );
}
