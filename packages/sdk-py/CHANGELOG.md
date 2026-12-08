# Changelog

## 4.0.1 (2026-12-08)

- Documentation only: README updated for Arcanum v2. No code changes.

## 4.0.0 (2026-12-06)

- Breaking: Arcanum runs on Arc Mainnet only. Removed `arc_testnet`, the
  `ARC_TESTNET_*` constants and `resolve_chain`; use `arc_mainnet`.
- Breaking: removed `ArcanumClient` and `AsyncArcanumClient`. Use `ArcanumWalletClient`.
  Wallets of the earlier deployment are no longer supported.
- Breaking: requires `web3` 7 and `eth-account` 0.13 or later (was `web3` 6, which fails to import
  on Python 3.14 without `setuptools`). Tested on Python 3.11, 3.12 and 3.14.
- Breaking: added `TransactionRecoveryError` (not an `ArcanumError`), as in the TypeScript SDK.
  `pay` and `pay_batch` raise it with `tx_hash` when a sent transaction can't be confirmed, or
  when it succeeded without the expected payment events. These cases used to raise a web3 timeout
  or `TransferRevertedError`, which invited a retry that could pay twice. Check `tx_hash`;
  do not pay again.

## 3.0.0

- Updated generated ABI fragments and SDK types for contracts v2.
- Renamed retry metadata terminology to `reference`; references do not make retries idempotent.
- Added receipt-status enforcement, `confirm(tx_hash)`, and `TransferRevertedError`.