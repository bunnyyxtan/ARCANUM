/** Verdict ordinals of ArcanumWallet. Append-only on the contract side. */
export const WALLET_VERDICTS = ["ALLOW", "ESCALATE", "DENY", "FREEZE"] as const;

/** Reason ordinals of ArcanumWallet. Append-only on the contract side. */
export const WALLET_REASONS = [
  "NONE",
  "AGENT_INACTIVE",
  "TOKEN_DISABLED",
  "BLOCKED_VENDOR",
  "ALLOWLIST_REQUIRED",
  "CATEGORY_DISABLED",
  "PER_TX_CAP",
  "PER_VENDOR_CAP",
  "WALLET_DAILY_CAP",
  "WALLET_MONTHLY_CAP",
  "AGENT_DAILY_CAP",
  "AGENT_MONTHLY_CAP",
  "ESCALATION_THRESHOLD",
  "HOOK",
] as const;

export type WalletVerdictName = (typeof WALLET_VERDICTS)[number];
export type WalletReasonName = (typeof WALLET_REASONS)[number];

/** Plain-English line for a decision, used in receipts and on the receipt pages. */
export function explainDecision(verdict: string, reasonCode: string): string {
  switch (reasonCode) {
    case "NONE":
      return verdict === "allow" || verdict === "ALLOW"
        ? "Within the wallet and agent limits; the vendor is permitted."
        : `The wallet returned ${verdict.toLowerCase()} without a reason code.`;
    case "AGENT_INACTIVE":
      return "The agent is not active for this wallet right now.";
    case "TOKEN_DISABLED":
      return "The wallet does not allow payments in this token.";
    case "BLOCKED_VENDOR":
      return verdict.toLowerCase() === "freeze"
        ? "The vendor is blocked and the wallet freezes on blocked-vendor attempts."
        : "The vendor is blocked for this wallet.";
    case "ALLOWLIST_REQUIRED":
      return "The wallet requires an allowlisted vendor and this vendor is not on the list.";
    case "CATEGORY_DISABLED":
      return "The vendor's category is not enabled for this agent.";
    case "PER_TX_CAP":
      return "The amount is above the per-payment limit.";
    case "PER_VENDOR_CAP":
      return "The amount is above the per-vendor limit.";
    case "WALLET_DAILY_CAP":
      return "The payment would go over the wallet's daily limit.";
    case "WALLET_MONTHLY_CAP":
      return "The payment would go over the wallet's monthly limit.";
    case "AGENT_DAILY_CAP":
      return "The payment would go over this agent's daily limit.";
    case "AGENT_MONTHLY_CAP":
      return "The payment would go over this agent's monthly limit.";
    case "ESCALATION_THRESHOLD":
      return "The amount is above the escalation line, so the council must approve it.";
    case "HOOK":
      return "A rule added to the wallet made this payment stricter.";
    case "ESCALATED":
      return "The payment would be held for council approval.";
    case "FREEZE_TRIGGERED":
      return "The payment would freeze the wallet.";
    default:
      return `Wallet reason ${reasonCode}.`;
  }
}

/** Who froze a wallet: FreezeSource ordinals of ArcanumWallet. Append-only. */
export const WALLET_FREEZE_SOURCES = ["POLICY", "ORACLE", "OWNER", "GUARDIAN", "HOOK"] as const;
