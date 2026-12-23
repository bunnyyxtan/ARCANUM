import { readFileSync } from "node:fs";
import { ArcanumWalletAbi } from "@arcanum/contracts";
import {
  createPaymentIntentMessage,
  paymentIntentInputSchema,
  paymentRequestDigest,
} from "@arcanum/shared";
import { signedTestReceipt, testAgentAccount, testIssuer } from "@arcanum/shared/testing";
import {
  ContractFunctionRevertedError,
  defineChain,
  encodeAbiParameters,
  encodeErrorResult,
  encodeEventTopics,
} from "viem";
import { describe, expect, it, vi } from "vitest";

import { ArcanumError, TransactionRecoveryError, TransferRevertedError } from "./errors";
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

  async function setup(verdict: "allow" | "deny" | "freeze", replayed = false) {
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

  it("sends nothing when the receipt says freeze", async () => {
    const { wallet, api, pay } = await setup("freeze");

    const out = await wallet.payWithReceipt(payment, api, { issuers: [testIssuer] });

    expect(out.status).toBe("not_sent");
    expect(pay).not.toHaveBeenCalled();
    expect(api.attachEvidence).not.toHaveBeenCalled();
  });

  it("refuses an otherwise matching receipt from an issuer outside the registry", async () => {
    const { wallet, api, pay } = await setup("allow");

    // No issuers option: the published registry, which does not hold the test key.
    await expect(wallet.payWithReceipt(payment, api)).rejects.toMatchObject({
      code: "RECEIPT_UNVERIFIED",
    });
    expect(pay).not.toHaveBeenCalled();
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

describe("WALLET_REASONS", () => {
  it("matches the Solidity Reason enum member for member", () => {
    const source = readFileSync(
      new URL("../../contracts/src/protocol/interfaces/IArcanumProtocol.sol", import.meta.url),
      "utf8",
    );
    const body = source.match(/enum Reason \{([^}]*)\}/)?.[1] ?? "";
    const members = body
      .split(",")
      .map((member) => member.trim())
      .filter(Boolean);
    expect(members[0]).toBe("NONE");
    expect([...WALLET_REASONS]).toEqual(members);
  });
});

describe("pay and payBatch read the chain's own outcome", () => {
  const arc = defineChain({
    id: 5042,
    name: "Arc",
    nativeCurrency: { name: "USDC", symbol: "USDC", decimals: 18 },
    rpcUrls: { default: { http: ["http://127.0.0.1:1"] } },
  });
  const WALLET = "0x1000000000000000000000000000000000000001" as const;
  const OTHER = "0x5000000000000000000000000000000000000005" as const;
  const VENDOR = "0x2000000000000000000000000000000000000002" as const;
  const USDC = "0x3600000000000000000000000000000000000000" as const;
  const TX = `0x${"22".repeat(32)}` as const;
  const payment = { token: USDC, to: VENDOR, amount: 12_500_000n };

  // A real encoded log, so parseEventLogs and the wallet-address filter both run.
  function eventLog(address: string, eventName: string, args: Record<string, unknown>) {
    const item = ArcanumWalletAgentAbi.find(
      (entry) => entry.type === "event" && entry.name === eventName,
    ) as { inputs: readonly { name: string; type: string; indexed?: boolean }[] };
    const plain = item.inputs.filter((input) => !input.indexed);
    return {
      address,
      topics: encodeEventTopics({ abi: ArcanumWalletAgentAbi, eventName, args } as never),
      data: encodeAbiParameters(plain as never, plain.map((input) => args[input.name]) as never),
    };
  }
  const executed = (address: string, fee: bigint) =>
    eventLog(address, "PaymentExecuted", {
      agent: testAgentAccount.address,
      token: USDC,
      to: VENDOR,
      amount: payment.amount,
      fee,
      memo: `0x${"00".repeat(32)}`,
      escalationId: `0x${"00".repeat(32)}`,
    });
  const frozen = (reason: number) =>
    eventLog(WALLET, "WalletFrozen", { source: 1, reason, by: WALLET, data: "0x" });

  function onChain(receipt: { status: "success" | "reverted"; logs: unknown[] }) {
    const wallet = new ArcanumWalletClient({
      walletAddress: WALLET,
      chain: arc,
      agentSigner: testAgentAccount,
    });
    const clients = wallet as unknown as {
      publicClient: Record<string, (...args: never[]) => unknown>;
      walletClient: Record<string, (...args: never[]) => unknown>;
    };
    const simulate = vi
      .spyOn(clients.publicClient, "simulateContract")
      .mockResolvedValue({ request: { functionName: "pay" } } as never);
    vi.spyOn(clients.publicClient, "estimateContractGas").mockResolvedValue(1_000_000n as never);
    vi.spyOn(clients.publicClient, "estimateFeesPerGas").mockResolvedValue({
      maxFeePerGas: 1_000_000_000n,
      maxPriorityFeePerGas: 1_000_000_000n,
    } as never);
    const write = vi.spyOn(clients.walletClient, "writeContract").mockResolvedValue(TX as never);
    vi.spyOn(clients.publicClient, "waitForTransactionReceipt").mockResolvedValue(receipt as never);
    return { wallet, simulate, write };
  }

  it("submits the requested units and reports the fee emitted by this wallet", async () => {
    const { wallet, simulate, write } = onChain({
      status: "success",
      logs: [executed(OTHER, 999n), executed(WALLET, 37_500n)],
    });

    const out = await wallet.pay(payment);

    expect(out).toEqual({ status: "paid", txHash: TX, fee: 37_500n });
    expect(simulate.mock.calls[0]?.[0]).toMatchObject({
      functionName: "pay",
      args: [USDC, VENDOR, 12_500_000n, `0x${"00".repeat(32)}`],
    });
    // 30% gas headroom and the 20 gwei floor Arc needs, as literal protocol values.
    expect(write.mock.calls[0]?.[0]).toMatchObject({
      gas: 1_300_000n,
      maxFeePerGas: 20_000_000_000n,
    });
  });

  it("does not take a payment event from another contract as this wallet's", async () => {
    const { wallet } = onChain({ status: "success", logs: [executed(OTHER, 1n)] });

    await expect(wallet.pay(payment)).rejects.toMatchObject({
      code: "OUTCOME_MISSING",
      txHash: TX,
    });
  });

  it("keeps the hash when the evidence is empty", async () => {
    const { wallet } = onChain({ status: "success", logs: [] });

    const error = await wallet.pay(payment).catch((caught: unknown) => caught);

    expect(error).toBeInstanceOf(TransactionRecoveryError);
    expect(error).toMatchObject({ code: "OUTCOME_MISSING", txHash: TX });
  });

  it("reports a reverted transaction as reverted, never as paid", async () => {
    const { wallet } = onChain({ status: "reverted", logs: [executed(WALLET, 1n)] });

    const error = await wallet.pay(payment).catch((caught: unknown) => caught);

    expect(error).toBeInstanceOf(TransferRevertedError);
    expect(error).toMatchObject({ txHash: TX });
  });

  it("refuses to call an incomplete batch settled", async () => {
    const { wallet } = onChain({ status: "success", logs: [executed(WALLET, 1n)] });

    await expect(wallet.payBatch([payment, payment])).rejects.toMatchObject({
      code: "OUTCOME_INCONSISTENT",
      txHash: TX,
    });
  });

  it("returns a frozen batch with only the earlier items paid", async () => {
    const reason = WALLET_REASONS.indexOf("HOOK");
    const { wallet } = onChain({
      status: "success",
      logs: [executed(WALLET, 5n), frozen(reason)],
    });

    await expect(wallet.payBatch([payment, payment])).resolves.toEqual({
      txHash: TX,
      fees: [5n],
      frozen: "HOOK",
    });
  });
});
