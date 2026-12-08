# Changelog

## 4.0.1 (2026-12-08)

- Documentation only: README and guides updated for Arcanum v2. No code changes.

## 4.0.0 (2026-12-06)

- Added `arcanum-sdk/wallet`: `ArcanumWalletClient` for governed wallets (simulate,
  pay, payBatch and wallet reads), with the wallet's refusals mapped to
  `ArcanumError`. Added `payWithReceipt`: gets a signed decision receipt first and puts its
  digest in the payment memo.
- Breaking (4.0.0): removed `ArcanumClient`, `encodeExecuteUSDC` and the old-wallet types and
  ABIs (`GuardedWalletAbi`, `PolicyEngineAbi`, `EscalationManagerAbi`, `WalletFactoryAbi`).
  The package exports `ArcanumWalletClient` and the v2 ABIs. Wallets of the earlier
  deployment are no longer supported.
- Breaking (4.0.0): Arcanum runs on Arc Mainnet only. Removed `arcTestnet`,
  the `ARC_TESTNET_*` constants, `ARC_NETWORK` and `IS_ARC_MAINNET` from
  `arcanum-sdk/chains`; `arcChain` and the `ARC_*` constants are Arc Mainnet.
- Breaking (4.0.0): removed the `arcanum-sdk/cctp` subpath. It only bridged USDC from a
  test network, which Arcanum no longer supports.
- Added `arcanum-sdk/circle`: `circleWalletAccount` turns a Circle
  developer-controlled wallet into the agent signer (viem local account over
  Circle's signing API), with every signature and signed transaction verified
  against the request before use. Node.js only.
- The published package now exports `arcanum-sdk/wallet` and depends on `zod`, which its
  receipt types and schema use.
- The receipt issuer list now includes the `arc-mainnet-2026-12` key. The `arc-mainnet-2026-09` key
  is retired as of 2026-11-29; receipts it signed before then still verify.

## 3.0.0

- Updated exported contract ABIs and SDK types for contracts v2, including policy and escalation changes.
- Renamed payment intent `idempotencyKey` to `reference`; references do not make retries idempotent.
- Added receipt-status enforcement, `confirm(txHash)`, and `TransferRevertedError`.
- The workspace remains `@arcanum/sdk` for offline workspace linking; `build:publish`
  writes a deterministic `dist-publish/package.json` named `arcanum-sdk`.