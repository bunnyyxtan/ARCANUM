import { ARC_MAINNET_CHAIN_ID } from "../chains/arc-mainnet";

/**
 * Public verification keys for payment receipt issuers.
 *
 * A receipt names its issuer by `keyId`; verifiers resolve the key here and
 * never trust the address written inside the receipt itself. Retired keys stay
 * listed with a `retiredAt` date so receipts issued while they were active keep
 * verifying, and so a receipt dated after retirement is reported as such.
 */
export type PaymentReceiptIssuer = Readonly<{
  keyId: string;
  address: `0x${string}`;
  /** The only chain this key may attest decisions for. */
  chainId: number;
  validFrom: string;
  retiredAt: string | null;
}>;

export const PAYMENT_RECEIPT_ISSUERS: readonly PaymentReceiptIssuer[] = [
  {
    keyId: "arc-mainnet-2026-09",
    address: "0xee52de6c75b868e919999c08691a9b648f8c61dd",
    chainId: ARC_MAINNET_CHAIN_ID,
    validFrom: "2026-09-16T00:00:00Z",
    // The key was lost, so nothing can be signed with it any more. Receipts it signed stay valid.
    retiredAt: "2026-11-29T00:00:00Z",
  },
  {
    keyId: "arc-mainnet-2026-12",
    address: "0x12d1d830aa7efbaed744dcbf2bd0fe6f47da36f0",
    chainId: ARC_MAINNET_CHAIN_ID,
    validFrom: "2026-12-06T00:00:00Z",
    retiredAt: null,
  },
];

export function findPaymentReceiptIssuer(
  keyId: string,
  issuers: readonly PaymentReceiptIssuer[] = PAYMENT_RECEIPT_ISSUERS,
): PaymentReceiptIssuer | null {
  return issuers.find((issuer) => issuer.keyId === keyId) ?? null;
}

export function findPaymentReceiptIssuerByAddress(
  address: string,
  issuers: readonly PaymentReceiptIssuer[] = PAYMENT_RECEIPT_ISSUERS,
): PaymentReceiptIssuer | null {
  const wanted = address.toLowerCase();
  return issuers.find((issuer) => issuer.address.toLowerCase() === wanted) ?? null;
}

/** Whether `issuedAt` falls inside the window the key was active for. */
export function issuerActiveAt(issuer: PaymentReceiptIssuer, issuedAt: string): boolean {
  const issued = Date.parse(issuedAt);
  if (Number.isNaN(issued) || issued < Date.parse(issuer.validFrom)) {
    return false;
  }
  return issuer.retiredAt === null || issued <= Date.parse(issuer.retiredAt);
}
