# arcanum-sdk

TypeScript SDK for Arcanum governed wallets on Arc Mainnet.

The SDK talks directly to Arc RPC through `viem`. It does not require an
Arcanum-hosted API, and it does not custody agent keys. The examples below
target Arc Mainnet, where the hosted product runs; mainnet wallets hold real
USDC and the contracts are unaudited, so keep pilot caps small. The deployed
addresses are in `packages/contracts/deployments/`.

## Install

```bash
npm install arcanum-sdk viem
```

## Agent quickstart: governed wallet

`ArcanumWalletClient` (`arcanum-sdk/wallet`) pays from an Arcanum governed
wallet. The agent makes its own key where it runs; the key never leaves it and
Arcanum never sees it.

1. **The agent makes a key and shares only the address.**
2. **The owner adds that address as an agent and gives it its own limits** (the
   wallet's Agents tab, or `setAgent` and `setAgentLimits` on the wallet). An
   agent can spend nothing until it has its own limits.
3. **Send the agent address about 1 USDC.** The agent sends its own
   transactions, and on Arc the gas is USDC. A plain USDC transfer is enough.
4. **The agent checks, then pays.**

Wallets come from the ArcanumFactory on Arc Mainnet, `0x0034F45F07814976040Da5eeE490C9e70de951D5` (see `packages/contracts/deployments/protocol-arc-mainnet-v2.json`). The owner calls `createWallet(owner, salt)`, then `setToken` for USDC, `setAgent` and `setAgentLimits`; `apps/docs` Quickstart has the full owner code.

Step 1, run once. It writes the key to `agent.key` and prints only the address.
Move the key into your secret store as `AGENT_PRIVATE_KEY` and delete the file:

```ts
import { writeFileSync } from "node:fs";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";

const key = generatePrivateKey();
writeFileSync("agent.key", key, { mode: 0o600 }); // never commit this file
console.log("Give this address to the wallet owner:", privateKeyToAccount(key).address);
```

Step 4, every time the agent pays, once the owner has added the agent:

```ts
import { ArcanumWalletClient } from "arcanum-sdk/wallet";
import {
  ARC_MAINNET_RPC_URL,
  ARC_MAINNET_USDC_ADDRESS,
  arcMainnet,
} from "arcanum-sdk/chains";
import { privateKeyToAccount } from "viem/accounts";

const agentSigner = privateKeyToAccount(process.env.AGENT_PRIVATE_KEY as `0x${string}`);

const wallet = new ArcanumWalletClient({
  walletAddress: process.env.ARCANUM_WALLET as `0x${string}`,
  chain: arcMainnet,
  rpcUrl: process.env.ARC_RPC_URL ?? ARC_MAINNET_RPC_URL,
  agentSigner,
});

const payment = {
  token: ARC_MAINNET_USDC_ADDRESS,
  to: process.env.VENDOR_ADDRESS as `0x${string}`,
  amount: 5_000_000n, // 5 USDC, in 6-decimal token units
};

const check = await wallet.simulatePay(payment); // { verdict: "ALLOW" | "ESCALATE" }; a refused payment throws instead
const result = await wallet.pay(payment);
// result.status is "paid", "escalated" (held for the council) or "frozen".
```

A payment the rules refuse throws an `ArcanumError` before any gas is spent;
read `error.reason` (for example `PER_TX_CAP`). To keep the key off your server,
`arcanum-sdk/circle` can supply `agentSigner` from a Circle developer-controlled
wallet.
`payBatch` pays several items or none, with no council holds.


## Payment decision receipts

`payWithReceipt` asks the Arcanum API for a signed receipt first: the verdict
the wallet's rules give the payment, worked out at one pinned block and signed
by the published Arcanum issuer key. The client checks the receipt (issuer
signature, digest, and that it answers the payment it just signed) before it
sends anything. A receipt that fails is a `RECEIPT_UNVERIFIED` or
`RECEIPT_MISMATCH` error. A response that is not a receipt is a
`ReceiptRequestError` (`MALFORMED_RESPONSE`). Pass `issuers` to trust a
self-hosted issuer.

The receipt digest goes into the payment memo, so the payment and its receipt
are linked onchain. The transaction hash is then linked back to the receipt.
The result is one of:

- `sent`: the payment went out. `result` is the payment result and `evidence`
  the linked rows. If linking fails the hash is still returned, with
  `evidenceError` next to it.
- `not_sent`: the receipt says deny or freeze, so nothing was sent.
- `replayed`: this reference already has a receipt. The earlier attempt may
  already have paid, so nothing is sent. Establish what happened to it before
  you try again, and never use a fresh reference to recover an uncertain
  payment: it can pay twice.

```ts
import { ReceiptApi, verifyPaymentReceipt } from "arcanum-sdk";

const receipts = new ReceiptApi({ apiUrl: "https://thearcanum.in" });
const out = await wallet.payWithReceipt(
  { ...payment, purpose: "API credits", reference: "inv-0001" },
  receipts,
);
if (out.status === "sent") {
  console.log(out.result, out.evidence?.map((row) => row.outcome));
}

const verification = await verifyPaymentReceipt(out.receipt);
console.log(verification.ok, verification.issuer.status);
```

`verifyPaymentReceipt` runs offline against the issuer registry bundled in the
SDK. A passing digest shows the envelope matches the signed bytes, and a
passing signature shows who signed them. A receipt alone never proves that a
transaction was sent or settled; the contract decides at payment time. See the
repository's `docs/PAYMENT-RECEIPTS.md` for the format, the trust model and the
API.

## Circle Wallets as the agent signer

`arcanum-sdk/circle` turns a Circle developer-controlled wallet into the agent
signer, so no private key has to sit on the agent host. The wallet's key lives
in Circle's MPC service; the adapter is a viem local account that sends
messages and prepared transactions to Circle's signing API and hands the
signatures back to `ArcanumWalletClient`. viem still prepares nonce, gas and fees
over your Arc RPC and broadcasts the signed transaction itself. Node.js only
(the entity secret ciphertext needs `node:crypto`).

```ts
import { ArcanumWalletClient } from "arcanum-sdk/wallet";
import { arcMainnet, ARC_MAINNET_RPC_URL } from "arcanum-sdk/chains";
import { circleWalletAccount } from "arcanum-sdk/circle";

const agentSigner = circleWalletAccount({
  apiKey: process.env.CIRCLE_API_KEY!,
  entitySecret: process.env.CIRCLE_ENTITY_SECRET!,
  walletId: process.env.CIRCLE_WALLET_ID!,
  address: process.env.CIRCLE_WALLET_ADDRESS as `0x${string}`,
});

const wallet = new ArcanumWalletClient({
  walletAddress: process.env.ARCANUM_WALLET as `0x${string}`,
  agentSigner,
  chain: arcMainnet,
  rpcUrl: ARC_MAINNET_RPC_URL,
});
```

Create the wallet as an EOA on Circle's generic `EVM` identifier, since Circle's
transaction-signing endpoint is not available for named chains. Then the owner
adds its address as an agent with its own limits (`setAgent`, `setAgentLimits`)
and gives it a little USDC for gas. Every answer from Circle is checked before
use: a signature must recover to the wallet address, and a signed transaction
must parse back to exactly the requested recipient, calldata, value, nonce,
chain, gas and fees; otherwise a `CircleSignerError` is thrown and nothing is
broadcast. The API key and entity secret never appear in errors. See the
repository's `docs/CIRCLE-WALLETS.md` for setup and the trust model.

## Public exports

- `ArcanumWalletClient` and `ArcanumWalletAgentAbi` from `arcanum-sdk/wallet`
- Contract ABIs: `ArcanumWalletAbi`, `ArcanumFactoryAbi`, `EscalationCouncilAbi`,
  `AnomalyOracleAbi`, `VendorRegistryAbi`
- SDK error classes such as `PolicyDeniedError` and `EscalationRequiredError`
- Payment intent types such as `PaymentIntentInput` and `SignedPaymentIntentInput`
- Receipt helpers `verifyPaymentReceipt`, `paymentReceiptDigest`,
  `paymentReceiptEnvelopeSchema`, `PAYMENT_RECEIPT_ISSUERS`, the `ReceiptApi`
  REST client, `ReceiptRequestError`, and types such as `PaymentReceiptEnvelope`
  and `PaymentReceiptEvidence`
- Arc chain helpers from `arcanum-sdk/chains`: `arcMainnet`, `arcChain`,
  `ARC_MAINNET_RPC_URL`, `ARC_MAINNET_USDC_ADDRESS`, `usdcErc20`, and `usdcGas`
- `circleWalletAccount`, `CircleSignerError` and `CircleWalletAccountConfig`
  from `arcanum-sdk/circle` (Node.js only)
