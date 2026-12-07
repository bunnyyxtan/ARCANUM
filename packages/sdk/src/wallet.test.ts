import { ArcanumWalletAbi } from "@arcanum/contracts";
import {
  createPaymentIntentMessage,
  paymentIntentInputSchema,
  paymentRequestDigest,
} from "@arcanum/shared";
import { signedTestReceipt, testAgentAccount, testIssuer } from "@arcanum/shared/testing";
import { ContractFunctionRevertedError, defineChain, encodeErrorResult } from "viem";
import { describe, expect, it, vi } from "vitest";

import { ArcanumError } from "./errors";
import type { ReceiptApi } from "./receipts";
import {
  ArcanumWalletAgentAbi,
  ArcanumWalletClient,
  MIN_FEE_PER_GAS,
  WALLET_REASONS,
  toArcanumError,
  withFeeFloor,
  withGasHeadroom,
} from "./wallet";

type Param = { type: string; indexed?: boolean; components?: readonly Param[] };
type Item = {
  type: string;
  name?: string;
  inputs?: readonly Param[];
  outputs?: readonly Param[];
  stateMutability?: string;
};

// Enum and struct names differ between Solidity and the hand-written ABI; the wire types must not.
const shape = (params: readonly Param[] = []): string =>
  params
    .map(
      (p) =>
        `${p.type}${p.indexed ? " indexed" : ""}${p.components ? `(${shape(p.components)})` : ""}`,
    )
    .join(",");
const signature = (item: Item) =>
  `${item.type} ${item.name}(${shape(item.inputs)}) ${item.stateMutability ?? ""} -> (${shape(item.outputs)})`;

const revert = (errorName: string, args: readonly unknown[]) =>
  new ContractFunctionRevertedError({
    abi: ArcanumWalletAgentAbi,
    functionName: "pay",
    data: encodeErrorResult({ abi: ArcanumWalletAgentAbi, errorName, args } as never),
  });

describe("ArcanumWallet agent ABI", () => {
  it("matches the compiled contract item for item", () => {
    const compiled = new Map(
      (ArcanumWalletAbi as readonly Item[])
        .filter((item) => item.name)
        .map((item) => [`${item.type}:${item.name}`, signature(item)]),
    );
    for (const item of ArcanumWalletAgentAbi as readonly Item[]) {
      expect(signature(item)).toBe(compiled.get(`${item.type}:${item.name}`));
    }
  });
});

describe("withGasHeadroom", () => {
  it("covers a payment that lands in the next rolling-limit bucket", () => {
    // Measured on an Arc fork: estimated 192,339 in one hour bucket, used 229,503 in the next.
    expect(withGasHeadroom(192_339n) >= 229_503n).toBe(true);
    expect(withGasHeadroom(100_000n)).toBe(160_000n);
    expect(withGasHeadroom(1_000_000n)).toBe(1_300_000n);
  });
});

describe("withFeeFloor", () => {
  it("never lets maxFeePerGas fall below 20 gwei, which Arc drops without an error", () => {
    expect(
      withFeeFloor({ maxFeePerGas: 1_000_000_000n, maxPriorityFeePerGas: 1_000_000_000n }),
    ).toEqual({ maxFeePerGas: MIN_FEE_PER_GAS, maxPriorityFeePerGas: 1_000_000_000n });
    expect(withFeeFloor({ maxFeePerGas: 0n, maxPriorityFeePerGas: 0n }).maxFeePerGas).toBe(
      MIN_FEE_PER_GAS,
    );
    expect(withFeeFloor({}).maxFeePerGas).toBe(MIN_FEE_PER_GAS);
  });

  it("keeps a higher estimate and caps the tip at the fee cap", () => {
    expect(
      withFeeFloor({ maxFeePerGas: 25_000_000_000n, maxPriorityFeePerGas: 5_000_000_000n }),
    ).toEqual({ maxFeePerGas: 25_000_000_000n, maxPriorityFeePerGas: 5_000_000_000n });
    expect(withFeeFloor({ maxFeePerGas: 5n, maxPriorityFeePerGas: 90_000_000_000n })).toEqual({
      maxFeePerGas: MIN_FEE_PER_GAS,
      maxPriorityFeePerGas: MIN_FEE_PER_GAS,
    });
  });
});

describe("toArcanumError", () => {
  it("names the reason of a denied payment", () => {
    const error = toArcanumError(
      revert("PaymentDenied", [WALLET_REASONS.indexOf("AGENT_DAILY_CAP")]),
    );
    expect(error).toBeInstanceOf(ArcanumError);
    expect(error).toMatchObject({
      code: "POLICY_DENIED",
      verdict: "DENY",
      reason: "AGENT_DAILY_CAP",
    });
  });

  it("reports a payment above the escalation line on a wallet with no council", () => {
    const error = toArcanumError(
      revert("PaymentDenied", [WALLET_REASONS.indexOf("ESCALATION_THRESHOLD")]),
    );
    expect(error).toMatchObject({
      code: "ESCALATION_REQUIRED",
      verdict: "ESCALATE",
      reason: "NO_COUNCIL",
    });
  });

  it("reports an escalated batch item as escalation required", () => {
    const error = toArcanumError(revert("BatchItemRejected", [2n, 1, 12]));
    expect(error).toMatchObject({
      code: "ESCALATION_REQUIRED",
      verdict: "ESCALATE",
      reason: "ESCALATION_THRESHOLD",
    });
  });

  it("maps a frozen wallet and an unknown agent", () => {
    expect(toArcanumError(revert("Frozen", []))).toMatchObject({ code: "WALLET_FROZEN" });
    expect(toArcanumError(revert("NotAgent", []))).toMatchObject({ code: "AGENT_NOT_AUTHORIZED" });
  });

  it("leaves other errors untouched", () => {
    const plain = new Error("rpc down");
    expect(toArcanumError(plain)).toBe(plain);
    const zero = revert("ZeroAmount", []);
    expect(toArcanumError(zero)).toBe(zero);
  });
});

describe("payWithReceipt", () => {
  const arc = defineChain({
    id: 5042,
    name: "Arc",
    nativeCurrency: { name: "USDC", symbol: "USDC", decimals: 18 },
    rpcUrls: { default: { http: ["http://127.0.0.1:1"] } },
  });
  const WALLET = "0x1000000000000000000000000000000000000001" as const;
  const VENDOR = "0x2000000000000000000000000000000000000002" as const;
  const USDC = "0x3600000000000000000000000000000000000000" as const;
  const payment = {
    token: USDC,
    to: VENDOR,
    amount: 12_500_000n,
    purpose: "Monthly API quota",
    reference: "inv-2026-09-0001",
  };

  async function setup(verdict: "allow" | "deny", replayed = false) {
    const wallet = new ArcanumWalletClient({
      walletAddress: WALLET,
      chain: arc,
      agentSigner: testAgentAccount,
    });
    const intent = paymentIntentInputSchema.parse({
      chainId: 5042,
      governedWalletAddress: WALLET,
      agentSignerAddress: testAgentAccount.address,
      vendorAddress: VENDOR,
      tokenAddress: USDC,
      tokenSymbol: "USDC",
      amount: "12.5",
      purpose: payment.purpose,
      reference: payment.reference,
    });
    const signature = await testAgentAccount.signMessage({
      message: createPaymentIntentMessage(intent),
    });
    const receipt = await signedTestReceipt({
      request: { ...intent, signature: signature.toLowerCase() } as never,
      requestDigest: paymentRequestDigest(intent),
      decision: { verdict, reasonCode: "NONE", explanation: "Test decision." },
    });
    const api = {
      requestReceipt: vi.fn(async () => ({ receipt, replayed })),
      attachEvidence: vi.fn(async (receiptId: string) => ({ receiptId, evidence: [] })),
    } as unknown as ReceiptApi;
    const pay = vi
      .spyOn(wallet, "pay")
      .mockResolvedValue({ status: "paid", txHash: `0x${"11".repeat(32)}`, fee: 0n });
    return { wallet, api, pay, receipt };
  }

  it("pays with the receipt digest as the memo and links the transaction", async () => {
    const { wallet, api, pay, receipt } = await setup("allow");

    const out = await wallet.payWithReceipt(payment, api, { issuers: [testIssuer] });

    expect(out.status).toBe("sent");
    expect(pay).toHaveBeenCalledWith({
      token: USDC,
      to: VENDOR,
      amount: 12_500_000n,
      memo: receipt.receiptDigest,
    });
    expect(api.attachEvidence).toHaveBeenCalledWith(
      receipt.receipt.receiptId,
      `0x${"11".repeat(32)}`,
    );
  });

  it("still returns the transaction when linking the evidence fails", async () => {
    const { wallet, api, receipt } = await setup("allow");
    vi.mocked(api.attachEvidence).mockRejectedValueOnce(new Error("not mined yet"));

    const out = await wallet.payWithReceipt(payment, api, { issuers: [testIssuer] });

    expect(out.status).toBe("sent");
    if (out.status !== "sent") throw new Error("unreachable");
    expect(out.result).toMatchObject({ status: "paid", txHash: `0x${"11".repeat(32)}` });
    expect(out.evidence).toBeNull();
    expect(out.evidenceError).toBeInstanceOf(Error);
    expect(out.receipt.receipt.receiptId).toBe(receipt.receipt.receiptId);
  });

  it("sends nothing when the receipt says deny", async () => {
    const { wallet, api, pay } = await setup("deny");

    const out = await wallet.payWithReceipt(payment, api, { issuers: [testIssuer] });

    expect(out.status).toBe("not_sent");
    expect(pay).not.toHaveBeenCalled();
    expect(api.attachEvidence).not.toHaveBeenCalled();
  });

  it("does not act on a replayed receipt unless asked", async () => {
    const { wallet, api, pay } = await setup("allow", true);

    const out = await wallet.payWithReceipt(payment, api, { issuers: [testIssuer] });
    expect(out.status).toBe("replayed");
    expect(pay).not.toHaveBeenCalled();

    const forced = await wallet.payWithReceipt(payment, api, {
      issuers: [testIssuer],
      payReplayed: true,
    });
    expect(forced.status).toBe("sent");
  });

  it("refuses a receipt for a different payment", async () => {
    const { wallet, api } = await setup("allow");

    await expect(
      wallet.payWithReceipt({ ...payment, amount: 1_000_000n }, api, { issuers: [testIssuer] }),
    ).rejects.toMatchObject({ code: "RECEIPT_MISMATCH" });
  });
});
