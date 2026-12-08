import {
  http,
  type Account,
  type Address,
  BaseError,
  type Chain,
  ContractFunctionRevertedError,
  type Hash,
  type Hex,
  createPublicClient,
  createWalletClient,
  formatUnits,
  parseAbi,
  parseEventLogs,
  zeroHash,
} from "viem";

import {
  type PaymentReceiptEnvelope,
  type PaymentReceiptIssuer,
  createPaymentIntentMessage,
  paymentIntentInputSchema,
  paymentRequestDigest,
  verifyPaymentReceipt,
} from "@arcanum/shared";

import { ArcanumError, TransactionRecoveryError, TransferRevertedError } from "./errors";
import type { AttachedReceiptEvidence, ReceiptApi } from "./receipts";

/** Verdict ordinals of ArcanumWallet. */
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

export type WalletVerdict = (typeof WALLET_VERDICTS)[number];
export type WalletReason = (typeof WALLET_REASONS)[number];

/** The agent-facing part of the ArcanumWallet ABI. A test checks it against the compiled ABI. */
export const ArcanumWalletAgentAbi = parseAbi([
  "struct Payment { address token; address to; uint256 amount; bytes32 memo; }",
  "struct AgentConfig { bool active; uint40 validAfter; uint40 validUntil; uint256 categories; bool allowlistOnly; }",
  "struct AgentLimits { uint256 perTx; uint256 daily; uint256 monthly; }",
  "function pay(address token, address to, uint256 amount, bytes32 memo) returns (uint8 verdict, bytes32 escalationId)",
  "function payBatch(Payment[] payments)",
  "function frozen() view returns (bool)",
  "function owner() view returns (address)",
  "function agentConfig(address agent) view returns (AgentConfig config, bool valid)",
  "function agentLimits(address agent, address token) view returns (AgentLimits)",
  "function agentSpent(address agent, address token) view returns (uint256 day, uint256 month)",
  "function walletSpent(address token) view returns (uint256 day, uint256 month)",
  "event PaymentExecuted(address indexed agent, address indexed token, address indexed to, uint256 amount, uint256 fee, bytes32 memo, bytes32 escalationId)",
  "event PaymentEscalated(bytes32 indexed escalationId, address indexed agent, address indexed token, address to, uint256 amount, bytes32 memo)",
  "event WalletFrozen(uint8 source, uint8 reason, address by, bytes data)",
  "error PaymentDenied(uint8 reason)",
  "error BatchItemRejected(uint256 index, uint8 verdict, uint8 reason)",
  "error Frozen()",
  "error NotAgent()",
  "error ZeroAmount()",
  "error ZeroAddress()",
  "error UnsupportedToken()",
]);

export interface ArcanumWalletClientConfig {
  walletAddress: Address;
  chain: Chain;
  rpcUrl?: string;
  /** The agent session key. Needed for pay and payBatch, not for reads. */
  agentSigner?: Account;
}

export interface WalletPayment {
  token: Address;
  to: Address;
  /** In the token's own units (USDC: 6 decimals). */
  amount: bigint;
  memo?: Hex;
}

export type WalletPayResult =
  | { status: "paid"; txHash: Hash; fee: bigint }
  | { status: "escalated"; txHash: Hash; escalationId: Hash }
  | { status: "frozen"; txHash: Hash; reason: WalletReason };

export type WalletPayWithReceiptResult =
  | {
      status: "sent";
      receipt: PaymentReceiptEnvelope;
      result: WalletPayResult;
      /** Null when linking the transaction to the receipt failed; see `evidenceError`. */
      evidence: AttachedReceiptEvidence | null;
      evidenceError?: unknown;
    }
  /** The receipt says deny or freeze, so nothing was sent. */
  | { status: "not_sent"; receipt: PaymentReceiptEnvelope }
  /** This reference already has a receipt; it may already have been acted on, so nothing was sent. */
  | { status: "replayed"; receipt: PaymentReceiptEnvelope };

/** Agent client for ArcanumWallet. */
export class ArcanumWalletClient {
  readonly walletAddress: Address;
  private readonly chainId: number;
  private readonly publicClient;
  private readonly walletClient;

  constructor(config: ArcanumWalletClientConfig) {
    this.walletAddress = config.walletAddress;
    this.chainId = config.chain.id;
    const transport = http(config.rpcUrl);
    this.publicClient = createPublicClient({ chain: config.chain, transport });
    this.walletClient = createWalletClient({
      account: config.agentSigner,
      chain: config.chain,
      transport,
    });
  }

  private read<T>(functionName: string, args: readonly unknown[] = []): Promise<T> {
    return this.publicClient.readContract({
      address: this.walletAddress,
      abi: ArcanumWalletAgentAbi,
      functionName,
      args,
    } as never) as Promise<T>;
  }

  isFrozen(): Promise<boolean> {
    return this.read("frozen");
  }

  async agentConfig(agent: Address) {
    const [config, valid] = await this.read<
      readonly [
        {
          active: boolean;
          validAfter: number;
          validUntil: number;
          categories: bigint;
          allowlistOnly: boolean;
        },
        boolean,
      ]
    >("agentConfig", [agent]);
    return { ...config, valid };
  }

  agentLimits(agent: Address, token: Address) {
    return this.read<{ perTx: bigint; daily: bigint; monthly: bigint }>("agentLimits", [
      agent,
      token,
    ]);
  }

  async agentSpent(agent: Address, token: Address) {
    const [day, month] = await this.read<readonly [bigint, bigint]>("agentSpent", [agent, token]);
    return { day, month };
  }

  async walletSpent(token: Address) {
    const [day, month] = await this.read<readonly [bigint, bigint]>("walletSpent", [token]);
    return { day, month };
  }

  /** What `pay` would do now, without sending anything. Denials throw, as `pay` does. */
  async simulatePay(
    payment: WalletPayment,
  ): Promise<{ verdict: WalletVerdict; escalationId: Hash }> {
    const { result } = await this.simulate("pay", payArgs(payment));
    const [verdict, escalationId] = result as readonly [number, Hash];
    return { verdict: WALLET_VERDICTS[verdict] ?? "DENY", escalationId };
  }

  /**
   * Pays one payment. Simulates first, so a denied payment throws before any gas is spent.
   * The result says whether it was paid, held for the council, or froze the wallet.
   */
  async pay(payment: WalletPayment): Promise<WalletPayResult> {
    const { request } = await this.simulate("pay", payArgs(payment));
    const txHash = await this.send(request);
    const logs = await this.confirm(txHash);
    const paid = logs.find((log) => log.eventName === "PaymentExecuted");
    if (paid) return { status: "paid", txHash, fee: (paid.args as { fee: bigint }).fee };
    const held = logs.find((log) => log.eventName === "PaymentEscalated");
    if (held) {
      return {
        status: "escalated",
        txHash,
        escalationId: (held.args as { escalationId: Hash }).escalationId,
      };
    }
    const froze = logs.find((log) => log.eventName === "WalletFrozen");
    if (froze) {
      const reason = WALLET_REASONS[(froze.args as { reason: number }).reason] ?? "NONE";
      return { status: "frozen", txHash, reason };
    }
    throw new TransactionRecoveryError(txHash, "OUTCOME_MISSING", "No payment event in receipt.");
  }

  /**
   * Receipt-first payment: ask the Arcanum API for a signed decision receipt, act on its verdict,
   * and link the transaction back to it. The receipt digest travels in the `memo` of `pay`, so
   * the chain itself names the decision it acted on. A deny or freeze verdict sends nothing.
   * A receipt that already existed for this reference is not acted on unless `payReplayed` is
   * set: the earlier attempt may already have paid, and the wallet does not deduplicate references.
   */
  async payWithReceipt(
    input: { token: Address; to: Address; amount: bigint; purpose: string; reference: string },
    receipts: ReceiptApi,
    options: { issuers?: readonly PaymentReceiptIssuer[]; payReplayed?: boolean } = {},
  ): Promise<WalletPayWithReceiptResult> {
    const account = this.requireSigner();
    const intent = paymentIntentInputSchema.parse({
      chainId: this.chainId,
      governedWalletAddress: this.walletAddress,
      agentSignerAddress: account.address,
      vendorAddress: input.to,
      tokenAddress: input.token,
      tokenSymbol: "USDC",
      amount: formatUnits(input.amount, 6),
      purpose: input.purpose,
      reference: input.reference,
    });
    const signature = await this.walletClient.signMessage({
      account,
      message: createPaymentIntentMessage(intent),
    });
    const { receipt, replayed } = await receipts.requestReceipt({ ...intent, signature });

    const verification = await verifyPaymentReceipt(receipt, {
      ...(options.issuers ? { issuers: options.issuers } : {}),
    });
    if (!verification.ok) {
      throw new ArcanumError({
        code: "RECEIPT_UNVERIFIED",
        message: `Receipt ${receipt.receipt.receiptId} failed verification.`,
        verdict: "DENY",
        reason: "RECEIPT_UNVERIFIED",
      });
    }
    // The request digest covers every field of the signed intent, so equal digests mean the
    // receipt answers this payment and no other.
    if (receipt.receipt.requestDigest !== paymentRequestDigest(intent)) {
      throw new ArcanumError({
        code: "RECEIPT_MISMATCH",
        message: `Receipt ${receipt.receipt.receiptId} describes a different payment than the one requested.`,
        verdict: "DENY",
        reason: "RECEIPT_MISMATCH",
      });
    }

    const verdict = receipt.receipt.decision.verdict;
    if (verdict === "deny" || verdict === "freeze") return { status: "not_sent", receipt };
    if (replayed && !options.payReplayed) return { status: "replayed", receipt };

    const result = await this.pay({
      token: input.token,
      to: input.to,
      amount: input.amount,
      memo: receipt.receiptDigest as Hex,
    });
    // The payment is already onchain: a linking failure must not hide its hash. The caller can
    // post the hash to the receipt API again later.
    try {
      const evidence = await receipts.attachEvidence(receipt.receipt.receiptId, result.txHash);
      return { status: "sent", receipt, result, evidence };
    } catch (evidenceError) {
      return { status: "sent", receipt, result, evidence: null, evidenceError };
    }
  }

  /**
   * Pays every item or none. Each item must be allowed outright; nothing is escalated. One
   * exception: an item with a FREEZE verdict freezes the wallet and ends the batch, so the items
   * before it stay paid. `frozen` then holds the reason and `fees` covers only the paid items.
   */
  async payBatch(
    payments: readonly WalletPayment[],
  ): Promise<{ txHash: Hash; fees: bigint[]; frozen: WalletReason | null }> {
    const items = payments.map((p) => ({
      token: p.token,
      to: p.to,
      amount: p.amount,
      memo: p.memo ?? zeroHash,
    }));
    const { request } = await this.simulate("payBatch", [items]);
    const txHash = await this.send(request);
    const logs = await this.confirm(txHash);
    const fees = logs
      .filter((log) => log.eventName === "PaymentExecuted")
      .map((log) => (log.args as { fee: bigint }).fee);
    const froze = logs.find((log) => log.eventName === "WalletFrozen");
    const frozen = froze
      ? (WALLET_REASONS[(froze.args as { reason: number }).reason] ?? "NONE")
      : null;
    if (frozen === null && fees.length !== payments.length) {
      throw new TransactionRecoveryError(
        txHash,
        "OUTCOME_INCONSISTENT",
        `Expected ${payments.length} payments in receipt, found ${fees.length}.`,
      );
    }
    return { txHash, fees, frozen };
  }

  private requireSigner() {
    const account = this.walletClient.account;
    if (!account) {
      throw new ArcanumError({
        code: "AGENT_SIGNER_REQUIRED",
        message:
          "This action needs an agent signer. Construct ArcanumWalletClient with agentSigner.",
        verdict: "DENY",
        reason: "AGENT_SIGNER_REQUIRED",
      });
    }
    return account;
  }

  private async simulate(functionName: "pay" | "payBatch", args: readonly unknown[]) {
    try {
      return await this.publicClient.simulateContract({
        address: this.walletAddress,
        abi: ArcanumWalletAgentAbi,
        functionName,
        args,
        account: this.requireSigner(),
      } as never);
    } catch (error) {
      throw toArcanumError(error);
    }
  }

  /** Sends with gas headroom over the estimate (see `withGasHeadroom`). */
  private async send(request: unknown): Promise<Hash> {
    let gas: bigint;
    try {
      gas = await this.publicClient.estimateContractGas(request as never);
    } catch (error) {
      throw toArcanumError(error);
    }
    const fees = withFeeFloor(await this.publicClient.estimateFeesPerGas());
    return this.walletClient.writeContract({
      ...(request as object),
      gas: withGasHeadroom(gas),
      ...fees,
    } as never);
  }

  private async confirm(txHash: Hash) {
    let receipt: Awaited<ReturnType<typeof this.publicClient.waitForTransactionReceipt>>;
    try {
      receipt = await this.publicClient.waitForTransactionReceipt({ hash: txHash });
    } catch (cause) {
      throw new TransactionRecoveryError(
        txHash,
        "CONFIRMATION_UNAVAILABLE",
        "Could not confirm the transaction.",
        { cause },
      );
    }
    if (receipt.status !== "success") throw new TransferRevertedError(txHash);
    return parseEventLogs({
      abi: ArcanumWalletAgentAbi,
      logs: receipt.logs.filter(
        (log) => log.address.toLowerCase() === this.walletAddress.toLowerCase(),
      ),
    });
  }
}

/**
 * Arc silently drops transactions whose maxFeePerGas is below 20 gwei: no error, never in a block.
 * The node's own estimate is used, but never less than this.
 */
export const MIN_FEE_PER_GAS = 20_000_000_000n;

/** The node's fee estimate with maxFeePerGas floored at 20 gwei (the tip never exceeds the cap). */
export function withFeeFloor(fees: { maxFeePerGas?: bigint; maxPriorityFeePerGas?: bigint }) {
  const maxFeePerGas =
    fees.maxFeePerGas !== undefined && fees.maxFeePerGas > MIN_FEE_PER_GAS
      ? fees.maxFeePerGas
      : MIN_FEE_PER_GAS;
  const tip = fees.maxPriorityFeePerGas ?? 0n;
  return { maxFeePerGas, maxPriorityFeePerGas: tip > maxFeePerGas ? maxFeePerGas : tip };
}

/**
 * Gas to send for an estimate: 30% more, and at least 60,000 more. A payment that lands in the
 * next hour or day bucket of the rolling limits than the estimate saw needs about 37,000 more gas.
 */
export function withGasHeadroom(estimate: bigint): bigint {
  const extra = (estimate * 3n) / 10n;
  return estimate + (extra > 60_000n ? extra : 60_000n);
}

function payArgs(p: WalletPayment) {
  return [p.token, p.to, p.amount, p.memo ?? zeroHash] as const;
}

/** Maps an ArcanumWallet revert to an ArcanumError; anything else is returned unchanged. */
export function toArcanumError(error: unknown): unknown {
  if (!(error instanceof BaseError)) return error;
  const revert = error.walk((e) => e instanceof ContractFunctionRevertedError);
  if (!(revert instanceof ContractFunctionRevertedError) || !revert.data) return error;
  const { errorName, args = [] } = revert.data;
  if (errorName === "PaymentDenied") {
    const reason = WALLET_REASONS[Number(args[0])] ?? "NONE";
    // The council reverts with this reason when a payment is above the escalation line and the
    // wallet has no council: it is not a limit the agent can wait out.
    if (reason === "ESCALATION_THRESHOLD") {
      return new ArcanumError({
        code: "ESCALATION_REQUIRED",
        message:
          "This payment needs council approval, but the wallet has no council. The owner must configure one.",
        verdict: "ESCALATE",
        reason: "NO_COUNCIL",
      });
    }
    return new ArcanumError({
      code: "POLICY_DENIED",
      message: `Payment denied: ${reason}`,
      verdict: "DENY",
      reason,
    });
  }
  if (errorName === "BatchItemRejected") {
    const verdict = WALLET_VERDICTS[Number(args[1])] ?? "DENY";
    const reason = WALLET_REASONS[Number(args[2])] ?? "NONE";
    return new ArcanumError({
      code: verdict === "ESCALATE" ? "ESCALATION_REQUIRED" : "POLICY_DENIED",
      message: `Batch item ${args[0]} rejected: ${verdict} ${reason}`,
      verdict,
      reason,
    });
  }
  if (errorName === "Frozen") {
    return new ArcanumError({
      code: "WALLET_FROZEN",
      message: "The wallet is frozen.",
      verdict: "FREEZE",
      reason: "FROZEN",
    });
  }
  if (errorName === "NotAgent") {
    return new ArcanumError({
      code: "AGENT_NOT_AUTHORIZED",
      message: "This signer is not an active agent of the wallet.",
      verdict: "DENY",
      reason: "NOT_AGENT",
    });
  }
  return error;
}
