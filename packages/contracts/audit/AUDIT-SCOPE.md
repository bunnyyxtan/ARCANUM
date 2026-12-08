# ARCANUM contracts: audit scope

ARCANUM gives AI agents non-custodial USDC wallets on Arc (Circle's chain, USDC as gas). The owner
sets onchain rules: per-agent and per-wallet rolling limits, vendor allow and block lists, council
approval above a threshold, freeze, guardians and an owner delay. Agents pay only inside those
rules. This release is a fresh start of ARCANUM with governance from day one, so nothing has to stay
compatible with the earlier contracts.

Read `docs/PROTOCOL-DESIGN.md` first. It is the specification; this file says what to review and how.

The reviewer has full authority. The tests in `test/` were written by the same team as the code,
so treat them as untrusted. The design, invariants and trade-offs below are claims to check, not
facts, and the reviewer's severity call is final.

## Code under review

The ARCANUM repository, folder `packages/contracts` (contracts in `src/protocol`, plus the
shared `src/VendorRegistry.sol` and `src/AnomalyOracle.sol`).

| File | Lines | What it is |
| --- | --- | --- |
| `src/protocol/ArcanumWallet.sol` | 1027 | One per user. Payments, limits, owner delay queue, ERC-1271, freeze, recovery hook |
| `src/protocol/FeeController.sol` | 187 | Protocol fee quote, tiers and per-wallet discounts. Owned by a 48h timelock |
| `src/protocol/GuardianModule.sol` | 222 | Shared. m-of-n guardians per wallet: freeze, veto, ownership recovery |
| `src/protocol/EscalationCouncil.sol` | 213 | Shared. Per-wallet council approves held payments |
| `src/protocol/ArcanumFactory.sol` | 201 | CREATE2 factory, wallet code stored with SSTORE2, per-role list of approved adapters and modules |
| `src/protocol/interfaces/IArcanumProtocol.sol` | 196 | Shared types and interfaces |
| `src/protocol/libraries/RollingWindow.sol` | 100 | Ring of time buckets for rolling 24h and 30d limits |
| `src/protocol/libraries/FeeMath.sol` | 30 | Fee arithmetic and the 0.3% clamp, shared by FeeController and every wallet |
| `src/protocol/adapters/TransferAuthorizationAdapter.sol` | 66 | Builds EIP-3009 hashes the wallet may sign |
| `src/protocol/adapters/GatewayBurnIntentAdapter.sol` | 171 | Builds Circle Gateway burn intent hashes the wallet may sign |
| `src/VendorRegistry.sol` | 102 | Reused from the earlier release. Per-wallet vendor lists |
| `src/AnomalyOracle.sol` | 125 | Reused from the earlier release. Signed freeze requests |

About 2,600 lines. Out of scope: the other files in `src/` (earlier release), OpenZeppelin 5.0.2,
Solady 0.1.22, forge-std, Circle's own contracts.

## Build and test

From the zip (not a git checkout) add `--no-git` to `forge install`.

```
forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts@v5.0.2 OpenZeppelin/openzeppelin-contracts-upgradeable@v5.0.2 Vectorized/solady@v0.1.22
forge build
forge test --match-path "test/protocol/*"
FOUNDRY_PROFILE=ci forge test --match-contract ArcanumInvariants
```

Compiler: solc 0.8.24, via-IR, optimizer 200 runs, `evm_version = shanghai`. The wallet's runtime
code is about 23.1 KB, under the 24,576-byte limit.

The target is Arc mainnet with real money.

Arc fork tests (real USDC, real Arc rules) need Circle's Arc build of Foundry. Run them against
an Arc Mainnet fork:

```
ARC_FORK=true FOUNDRY_PROFILE=arc arc-forge test --match-contract ArcForkTest --fork-url https://rpc.mainnet.arc.io
```

| | Arc mainnet |
| --- | --- |
| Chain id | 5042 |
| USDC (ERC-20 face) | `0x3600000000000000000000000000000000000000` |
| EURC | `0xbEf5f6d51CB62b58e6A8f77868681825C6fe21c1` |
| Circle GatewayWallet | `0x77777777Dcc4d5A8B6E418Fd04D8997ef11000eE` |
| Gateway domain | 26 |

## Arc facts that matter

- USDC is one balance with two faces: native value with 18 decimals and an ERC-20 at
  `0x3600000000000000000000000000000000000000` with 6 decimals. The wallet uses only the ERC-20
  face and has no payable functions.
- Transfers to or from a blocklisted address revert.
- `PREVRANDAO` is 0.
- Arc USDC and EURC accept ERC-1271 signatures for EIP-3009 `transferWithAuthorization` and
  `receiveWithAuthorization`. Anyone holding a valid signature can pull funds, so ERC-1271 is the
  biggest new attack surface.
- Circle Gateway checks ERC-1271 by read-only simulation in a Circle enclave (2-of-3 RPC quorum),
  against state up to about 5 minutes old, when a burn intent is submitted with
  `contractSigner: true`.

## Trust model

| Role | Trusted for |
| --- | --- |
| Owner | Everything, but weakening changes wait for the owner delay when it is on |
| Guardians (2 to 8, threshold at least 2) | Freeze, veto queued owner actions, recover ownership after at least 2 days. A threshold of guardians acting together is trusted |
| Agents | Nothing. Treat every agent key as stolen |
| Council | Approving held payments for its own wallet only |
| Anomaly oracle | Freeze only. The owner can opt out |
| Protocol timelock | Factory defaults, the per-role list of approved adapters and modules, and fee settings, within the hard 0.3% ceiling |
| Fee manager | Lowering one wallet's fee rate, never raising it (only the timelock can remove a rate) |
| Hooks and adapters | Nothing beyond what the owner installed them for. A hook can deny, escalate or freeze, never allow. Adapters and modules must be approved for their role on the factory |

## What must always hold

The full list is in `docs/PROTOCOL-DESIGN.md` under Invariants. In short:

1. An agent never moves more than its own limits, fees included, in any rolling window.
2. All agents together never move more than the wallet's limits.
3. While the owner delay is on, the owner moves at most the instant allowance per 24h without a
   matured queued action.
4. No one but the owner moves tokens to an address that was not checked against the rules, except
   the fee recipient.
5. `isValidSignature` returns the magic value only for hashes the wallet stored through
   `approveSignature`.
6. The owner, or the recovered owner, can always get every token out.
7. Each piece of state changes only through its listed role.
8. The fee never goes above 0.3%, never above the per-payment cap, and is never charged on owner
   withdrawals.

## Changed since the last review

- Owner delay and guardians: while guardians exist the owner delay must be at least their
  recovery delay plus one day. Guardians at their threshold can cancel every queued owner action at
  once (`GuardianModule.cancelQueued`). `ArcanumWallet.execute` reverts `RecoveryMatured` while a
  guardian recovery is due, so a due recovery always lands before any queued action. Cancelling a
  recovery (owner plus one guardian) now also cancels the queue (`cancelQueued`, called directly
  and skipped explicitly when the wallet has rotated to another guardian module; it is not a
  try/catch, which a tuned gas limit could starve; a gas sweep covers it). The longest
  recovery delay is 29 days (was 90), so an owner delay (30 days at most, recovery plus one day at
  least) is always possible.
- The oracle signer can never be the oracle owner (not by `setSigner`, not by ownership transfer),
  and the oracle freezes a given wallet at most once an hour.
- The owner clears an oracle-only freeze at once; every other freeze still waits the owner delay.
- A zero USDC instant allowance is allowed under the delay (owner's choice).
- The fee transfer has a fixed 200,000 gas stipend, ignores the token's success flag and return
  data, counts the balance that really left, and reverts the payment if more than the quote left.
- A payment above the escalation line on a wallet with no council is denied with
  `PaymentDenied(ESCALATION_THRESHOLD)`.
- Council reject is a vote (audit F-2): a hold closes as REJECTED only when approval can no longer
  reach the threshold, that is when rejections reach `members - threshold + 1` of the council the
  hold opened under. Approve and reject share one vote per member per hold. `EscalationRejectVoted`
  is new; `EscalationSettled(REJECTED)` still marks the closed hold. `Escalation` gained `size` and
  `rejections` at the end. Where the threshold equals the number of members, any member can still
  veto.
- Gateway burn intents: `maxBlockHeight` is bounded to 200,000 blocks.
- The deploy page checks the GatewayMinter and refuses to start if a planned address already holds
  code.

## Known trade-offs

These are deliberate choices. Report any of them anyway if you think it's wrong or more dangerous
than it looks. The reviewer has the final say.

- The free fee allowance is per wallet and wallets are cheap, so a user can split volume across
  wallets. This costs fee revenue, never user funds.
- The fee path fails open: if the fee controller reverts, or the fee transfer reverts, returns
  garbage, runs out of its fixed 200,000 gas stipend or moves less than quoted, the payment goes
  through. Whatever balance actually left is counted against the limits. A fee transfer that moves
  MORE than quoted reverts the payment (`UnsupportedToken`). A token that needs more than the
  stipend never pays a fee. A broken fee path must never block user payments.
- A guardian recovery that is due blocks `execute` until it is executed (anyone) or cancelled
  (owner plus one guardian): `RecoveryMatured`. Cancel-all votes have no such committed time, so a
  cancel-all landing the same second a queued action matures is a same-block race, like a veto.
- The anomaly oracle will not freeze the same wallet again within an hour of freezing it
  (`FREEZE_COOLDOWN`); the Safe replacing the signer is the final remedy for a hostile signer.
- Council members vote on a held payment, once each, and a vote is final. When the threshold
  equals the number of members, any single member can still veto it. With a lower threshold, a
  minority of rejecters cannot block the rest (see "Changed since the last review"). A hold that
  gets some rejections but not enough to close it stays open until it expires (at most 30 days) or
  the owner cancels it; a pending hold reserves no limit budget.
- Guardians reaching the threshold can take the wallet if the owner and all other guardians stay
  silent for the recovery delay.
- The owner key plus one guardian can cancel every recovery, again and again, so a recovery never
  lands while they collude. Each cancel also wipes the queue, so the thief only gets the instant
  allowance; guardians should veto or cancel-all first and recover second.
- Cancel-all and recovery votes never expire: an old vote still counts when another guardian votes
  later.
- Oracle scores are only as short-lived as the deadline the signer picks: any outsider can submit
  a signed score until its deadline and picks which of two same-nonce scores to submit, and
  `maxScoreAge` counts from submission. The scoring service must use 1 to 2 minute deadlines and
  one score per nonce.
- The freeze reason is caller-chosen bytes in `WalletFrozen.data` (untrusted text), and no event
  shows the quoted fee next to the paid fee.
- A signed authorization counts against limits and fee volume at signing time, even if nobody
  ever uses it.
- Gateway: Circle's documentation describes ERC-1271 contract signers without an allowlist. Whether
  Circle applies any extra approval to a given wallet is not confirmed.
- Gateway burn intents carry their own `maxBlockHeight`. The adapter bounds it to 200,000 blocks
  (about 28 hours on Arc) past the approval block. Once Gateway validated an intent inside the
  wallet's one-hour approval, it may honour it until that height.
- The owner picks council members and guardians freely. Making an agent key a council member lets
  that agent approve its own escalations.
- `execute` is open to anyone. It reverts while a payment, batch, release, approval, withdrawal
  or `ownerCall` is in progress, so a hook or token callback cannot run a matured owner action in
  the middle of one; a scheduled action whose own target calls `execute` back has to be run
  separately.
- Freeze and agent validity are checked again after the hooks run. A hook that sets off a
  freeze (for example through the oracle) turns the payment into a FREEZE verdict, and a hook
  that runs a matured recovery makes the old agent's payment revert, recovery included; the
  recovery can then be executed on its own.
- Withdrawing the approval of a module that is still a factory default stops `createWallet` until
  the timelock sets a replacement default.

## Where we want the most attention

1. ERC-1271 and the adapters: can any hash that was never approved, expired, revoked or issued
   before a tightening come back valid? Can a Gateway burn intent or EIP-3009 hash send funds to
   an address other than the one checked, on any domain?
2. Rolling windows: can bucket boundaries, long gaps or time jumps let more than the cap through
   in some 24h or 30d span?
3. Owner delay: can a stolen owner key take more than the instant allowance before guardians or
   the real owner react, through `ownerCall`, module rotation, adapters, hooks or agents?
4. Recovery: races between recovery, cancel, guardian reconfiguration and ownership transfer.
5. Gas: can a caller pick a gas limit that makes a `try/catch` or hook call fail in a way that
   helps them?
6. Fee accounting: wrong charges, charges to the wrong wallet, a fee above the ceiling or skipped.
7. Factory: address prediction, front-running a `createWallet`, code integrity.

## How to report

For each issue give: severity (critical, high, medium, low, info), the file and line, what breaks,
the steps, and a Foundry test that fails today and passes once fixed. Put tests in
`test/protocol/audit/`. Use `ArcanumBase.sol` for setup.
