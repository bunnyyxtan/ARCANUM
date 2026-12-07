import * as z from "zod";

import { supportedPaymentTokenSchema } from "../schemas/payment-intents";

export const PAYMENT_RECEIPT_SCHEMA_V2 = "arcanum.payment-receipt.v2";

/** First line of the message the issuer signs; the second line is the receipt digest. */
export const PAYMENT_RECEIPT_SIGNATURE_PREFIX = "ARCANUM_PAYMENT_RECEIPT_V1";

/**
 * Receipts attest policy decisions only. Input problems and infrastructure
 * failures are reported as errors and never become signed receipts.
 */
export const PAYMENT_RECEIPT_VERDICTS = ["allow", "escalate", "deny", "freeze"] as const;

// The body schemas are strict and transform-free on purpose. Verification
// re-serializes the parsed body, so parsing must neither drop unknown members
// nor rewrite values, or a digest computed over the parsed object would stop
// matching what was signed.
const lowercaseAddressSchema = z.string().regex(/^0x[0-9a-f]{40}$/, "Expected a lowercase address");
const bytes32Schema = z
  .string()
  .regex(/^0x[0-9a-f]{64}$/, "Expected a lowercase 32-byte hex value");
const uintDecimalSchema = z
  .string()
  .regex(/^(?:0|[1-9]\d*)$/, "Expected an unsigned decimal string");
const isoTimestampSchema = z.string().datetime();
// Request fields must already be in the normalized form `paymentIntentInputSchema`
// produces, so one signed message corresponds to exactly one receipt body.
const usdcAmountSchema = z
  .string()
  .regex(/^(?:0|[1-9]\d*)(?:\.\d{1,6})?$/, "Expected a USDC amount with up to 6 decimals")
  .refine((value) => !/^0(?:\.0{1,6})?$/.test(value), "Amount must be greater than zero");
const trimmedTextSchema = (max: number) =>
  z
    .string()
    .min(1)
    .max(max)
    .refine((value) => value === value.trim(), "Expected trimmed text");

export const paymentReceiptRequestSchema = z
  .object({
    chainId: z.number().int().positive(),
    governedWalletAddress: lowercaseAddressSchema,
    agentSignerAddress: lowercaseAddressSchema,
    vendorAddress: lowercaseAddressSchema,
    tokenAddress: lowercaseAddressSchema,
    tokenSymbol: supportedPaymentTokenSchema.optional(),
    amount: usdcAmountSchema,
    purpose: trimmedTextSchema(280),
    reference: z
      .string()
      .min(8)
      .max(128)
      .regex(/^[A-Za-z0-9._:-]+$/),
    signature: z.string().regex(/^0x[0-9a-f]+$/, "Expected a lowercase hex signature"),
  })
  .strict();

/**
 * What the wallet looked like at the pinned block. The verdict itself comes from a
 * `pay` call simulated at that block, so no limits or fees are copied in here.
 */
export const paymentReceiptEvaluationSchema = z
  .object({
    blockNumber: uintDecimalSchema,
    blockHash: bytes32Schema,
    blockTimestamp: z.number().int().nonnegative(),
    evaluatedAt: isoTimestampSchema,
    escalationManager: lowercaseAddressSchema,
    agentActive: z.boolean(),
    frozen: z.boolean(),
    usdcBalance: uintDecimalSchema,
  })
  .strict();

export const paymentReceiptDecisionSchema = z
  .object({
    verdict: z.enum(PAYMENT_RECEIPT_VERDICTS),
    reasonCode: z.string().regex(/^[A-Z][A-Z0-9_]{0,63}$/),
    explanation: trimmedTextSchema(500),
  })
  .strict();

export const paymentReceiptIssuerRefSchema = z
  .object({
    keyId: z.string().min(1).max(64),
    address: lowercaseAddressSchema,
  })
  .strict();

export const paymentReceiptBodySchema = z
  .object({
    schema: z.literal(PAYMENT_RECEIPT_SCHEMA_V2),
    receiptId: z.string().uuid(),
    issuedAt: isoTimestampSchema,
    issuer: paymentReceiptIssuerRefSchema,
    request: paymentReceiptRequestSchema,
    requestDigest: bytes32Schema,
    amountBaseUnits: uintDecimalSchema,
    decision: paymentReceiptDecisionSchema,
    evaluation: paymentReceiptEvaluationSchema,
  })
  .strict();

export const paymentReceiptEnvelopeSchema = z
  .object({
    receipt: paymentReceiptBodySchema,
    receiptDigest: bytes32Schema,
    signature: z.string().regex(/^0x[0-9a-fA-F]{130}$/, "Expected a 65-byte signature"),
  })
  .strict();

/**
 * Evidence links a receipt to what later happened onchain. `execution`
 * evidence comes from the agent's `pay` transaction; `escalation`
 * evidence tracks the council's outcome for an escalated payment.
 */
export const PAYMENT_RECEIPT_EVIDENCE_KINDS = ["execution", "escalation"] as const;
export const PAYMENT_RECEIPT_EVIDENCE_OUTCOMES = [
  "executed",
  "escalated",
  "frozen",
  "reverted",
  "pending",
  "released",
  "rejected",
  "expired",
  "denied",
  "cancelled",
  "invalidated",
] as const;

export const paymentReceiptEvidenceSchema = z
  .object({
    id: z.string().uuid(),
    receiptId: z.string().uuid(),
    kind: z.enum(PAYMENT_RECEIPT_EVIDENCE_KINDS),
    outcome: z.enum(PAYMENT_RECEIPT_EVIDENCE_OUTCOMES),
    txHash: bytes32Schema.nullable(),
    logIndex: z.number().int().nonnegative().nullable(),
    blockNumber: z.number().int().nonnegative().nullable(),
    escalationKey: bytes32Schema.nullable(),
    // Whether the transaction's memo carried this receipt digest. Absent
    // means the agent did not opt in, not that the link is doubtful: the
    // wallet, signer, vendor and amount were still matched against the chain.
    calldataNamesReceipt: z.boolean().nullable(),
    observedAt: isoTimestampSchema,
    details: z.record(z.string(), z.unknown()),
  })
  .strict();

export type PaymentReceiptVerdict = (typeof PAYMENT_RECEIPT_VERDICTS)[number];
export type PaymentReceiptEvidenceKind = (typeof PAYMENT_RECEIPT_EVIDENCE_KINDS)[number];
export type PaymentReceiptEvidenceOutcome = (typeof PAYMENT_RECEIPT_EVIDENCE_OUTCOMES)[number];
export type PaymentReceiptEvidence = z.infer<typeof paymentReceiptEvidenceSchema>;
export type PaymentReceiptRequest = z.infer<typeof paymentReceiptRequestSchema>;
export type PaymentReceiptEvaluation = z.infer<typeof paymentReceiptEvaluationSchema>;
export type PaymentReceiptDecision = z.infer<typeof paymentReceiptDecisionSchema>;
export type PaymentReceiptBody = z.infer<typeof paymentReceiptBodySchema>;
export type PaymentReceiptEnvelope = z.infer<typeof paymentReceiptEnvelopeSchema>;
