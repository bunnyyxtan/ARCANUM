import { describe, expect, it } from "vitest";

import { PAYMENT_RECEIPT_ISSUERS, issuerActiveAt } from "./issuers";

describe("issuer registry", () => {
  it("lists each key and address once", () => {
    const ids = PAYMENT_RECEIPT_ISSUERS.map((i) => i.keyId);
    const addresses = PAYMENT_RECEIPT_ISSUERS.map((i) => i.address.toLowerCase());
    expect(new Set(ids).size).toBe(ids.length);
    expect(new Set(addresses).size).toBe(addresses.length);
  });

  it("has exactly one key that is not retired, so there is one key to issue with", () => {
    expect(PAYMENT_RECEIPT_ISSUERS.filter((i) => i.retiredAt === null)).toHaveLength(1);
  });

  it("never retires a key before it starts", () => {
    for (const issuer of PAYMENT_RECEIPT_ISSUERS) {
      if (issuer.retiredAt) {
        expect(Date.parse(issuer.retiredAt)).toBeGreaterThan(Date.parse(issuer.validFrom));
      }
    }
  });

  it("keeps receipts from the retired key valid, and refuses new ones dated after it", () => {
    const old = PAYMENT_RECEIPT_ISSUERS.find((i) => i.keyId === "arc-mainnet-2026-09");
    expect(old).toBeDefined();
    if (!old) return;
    // The newest receipt that key ever signed was on 23 September 2026.
    expect(issuerActiveAt(old, "2026-09-23T09:56:51Z")).toBe(true);
    expect(issuerActiveAt(old, "2026-12-07T00:00:00Z")).toBe(false);
  });

  it("is ready to issue today", () => {
    const current = PAYMENT_RECEIPT_ISSUERS.find((i) => i.retiredAt === null);
    expect(current).toBeDefined();
    if (!current) return;
    expect(issuerActiveAt(current, "2026-12-06T12:00:00Z")).toBe(true);
  });
});
