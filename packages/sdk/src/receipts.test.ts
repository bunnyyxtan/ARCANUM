import { signedTestReceipt } from "@arcanum/shared/testing";
import { describe, expect, it, vi } from "vitest";

import { ReceiptApi, type ReceiptRequestError } from "./receipts";
import type { PaymentIntentInput } from "./types";

const API_URL = "https://arcanum.test";
const TX_HASH = `0x${"a1".repeat(32)}` as const;

function jsonResponse(status: number, body: unknown) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

async function fixtures(overrides: Parameters<typeof signedTestReceipt>[0] = {}) {
  const envelope = await signedTestReceipt(overrides);
  const request = envelope.receipt.request;
  const intent: PaymentIntentInput = {
    chainId: request.chainId,
    governedWalletAddress: request.governedWalletAddress,
    agentSignerAddress: request.agentSignerAddress,
    vendorAddress: request.vendorAddress,
    tokenAddress: request.tokenAddress,
    tokenSymbol: request.tokenSymbol,
    amount: request.amount,
    purpose: request.purpose,
    reference: request.reference,
  };
  return { envelope, intent };
}

/** A client whose chain side is stubbed and whose receipt side talks to `fetch`. */

const api = (fetch: typeof globalThis.fetch) => new ReceiptApi({ apiUrl: `${API_URL}/`, fetch });

describe("receipt api", () => {
  it("posts the signed intent and returns the parsed receipt", async () => {
    const { envelope, intent } = await fixtures();
    const fetch = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
      expect(String(url)).toBe(`${API_URL}/api/receipts`);
      const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
      expect(body.reference).toBe(intent.reference);
      return jsonResponse(201, { receipt: envelope, replayed: false });
    });

    const requested = await api(fetch as typeof globalThis.fetch).requestReceipt({
      ...intent,
      signature: "0x00",
    } as never);

    expect(requested.replayed).toBe(false);
    expect(requested.receipt.receiptDigest).toBe(envelope.receiptDigest);
  });

  it("surfaces API domain errors with their code and status", async () => {
    const { intent } = await fixtures();
    const fetch = async () =>
      jsonResponse(403, { error: { code: "AGENT_NOT_AUTHORIZED", message: "not a signer" } });

    await expect(api(fetch).requestReceipt(intent as never)).rejects.toMatchObject({
      name: "ReceiptRequestError",
      code: "AGENT_NOT_AUTHORIZED",
      status: 403,
    } satisfies Partial<ReceiptRequestError>);
  });

  it("refuses a malformed receipt body instead of trusting it", async () => {
    const { envelope, intent } = await fixtures();
    const fetch = async () =>
      jsonResponse(201, { receipt: { ...envelope, signature: "0x00" }, replayed: false });

    await expect(api(fetch).requestReceipt(intent as never)).rejects.toMatchObject({
      code: "MALFORMED_RESPONSE",
      status: 201,
      message: expect.stringContaining("signature"),
    });
  });

  it("treats a missing replayed flag as a malformed response", async () => {
    const { envelope, intent } = await fixtures();
    const fetch = async () => jsonResponse(201, { receipt: envelope });

    await expect(api(fetch).requestReceipt(intent as never)).rejects.toMatchObject({
      code: "MALFORMED_RESPONSE",
      message: expect.stringContaining("replayed"),
    });
  });

  it("refuses an evidence payload without rows", async () => {
    const fetch = async () => jsonResponse(200, { receiptId: "r1" });

    await expect(api(fetch).attachEvidence("r1", TX_HASH)).rejects.toMatchObject({
      code: "MALFORMED_RESPONSE",
    });
  });
});
