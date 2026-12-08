# Arcanum protocol: contract design

Status: draft for review. Nothing here is deployed.

## Goals, in priority order

1. **Funds are never lost or locked.** There is always a path for the rightful owner to get every
   token out, whatever any module, oracle, council, agent or guardian does.
2. **Agents can never spend more than they were given.** Every outflow an agent causes, by direct
   payment, batch, or signed authorization, is counted against the same limits before it happens.
3. **A stolen owner key is survivable.** With the owner delay on, a thief can move at most the
   instant allowance before guardians react.
4. **A lost owner key is survivable.** Guardians can recover the wallet after a delay.
5. **New rules without new wallets.** Rule modules plug in; the core that holds money never changes.
6. **Small, fixed core.** No proxies, no `delegatecall`, no arbitrary `call` from agents, no
   upgradeability. Each wallet's code is immutable.

## Why not ERC-7579

ERC-7579 accounts let modules execute arbitrary calls and install fallback handlers; their
security depends on every installed module and on hook coverage of every entry point. Arcanum
needs the opposite: a fixed set of money-moving paths whose rules are enforced by the wallet
itself. Extension happens only through rule hooks that can make a payment stricter, never looser,
and through signature adapters whose output is counted against limits. Standard interfaces are
kept where they matter: ERC-165 and ERC-1271.

## Arc facts the design depends on

- USDC is one balance with two interfaces: native (18 decimals) and ERC-20 at
  `0x3600000000000000000000000000000000000000` (6 decimals). The wallet moves USDC only through the
  ERC-20 interface and never accepts native value (no `receive`, no payable functions), so there is
  one unit system. Native USDC that arrives anyway (for example via `SELFDESTRUCT`) is visible and
  withdrawable through the ERC-20 interface.
- A value transfer to or from a blocklisted address reverts. Payments to a blocklisted recipient
  fail cleanly; nothing in the wallet assumes a transfer can't revert.
- `PREVRANDAO` is 0 on Arc; nothing uses randomness.
- USDC and EURC on Arc are FiatToken contracts whose EIP-3009 `transferWithAuthorization` and
  `receiveWithAuthorization` accept ERC-1271 signatures. Any wallet that implements ERC-1271 can
  therefore have funds pulled by a signature. This is the main new attack surface and is handled
  by the pre-approved hash model below.
- Circle Gateway validates ERC-1271 by read-only simulation against blocks up to 5 minutes old.
  Validation must be a pure storage read.
- Standard `anvil` does not emulate Arc; tests that need Arc semantics run on `arc-anvil` or
  an Arc Mainnet fork.

## Roles

| Role | Who | Can do |
| --- | --- | --- |
| Owner | EOA or Safe | Everything, subject to the owner delay when enabled |
| Guardians | up to 8 addresses, m-of-n | Freeze, veto queued owner actions, recover ownership after a delay |
| Agents | session keys | Pay within their own limits and the wallet's limits, until expiry |
| Council | per wallet, in EscalationCouncil | Vote to approve or reject payments above the escalation threshold |
| Anomaly oracle | protocol, opt-out per wallet | Freeze only |
| Protocol timelock | 48h TimelockController | Factory defaults, global fee (capped) |
| Fee manager | protocol admin | Lower the fee for a single wallet (discounts only) |

## Contracts

| Contract | Kind | Owner |
| --- | --- | --- |
| `ArcanumWallet` | one per user, immutable | user |
| `ArcanumFactory` | singleton, lists approved adapters and modules | timelock |
| `EscalationCouncil` | singleton, per-wallet namespace | none |
| `VendorRegistry` | singleton, per-wallet namespace | none |
| `AnomalyOracle` | singleton | admin |
| `FeeController` | singleton | timelock (global), fee manager (discounts) |
| `TransferAuthorizationAdapter` | stateless, EIP-3009 hashes | none |
| `GatewayBurnIntentAdapter` | stateless, Gateway burn intent hashes | none |
| `TimelockController` | OpenZeppelin | itself |

## Features

### 1. Rolling limits

Each counter keeps the exact sum of the last 24 hours (hourly buckets) and the last 30 days
(daily buckets) in a ring buffer with a cached running total. On every spend, expired buckets are
subtracted (bounded loop: at most 25 or 31 iterations), then the new amount is checked against the
cap and added. Spending at 23:59 and 00:01 is counted in the same window. The window is
conservative by at most one bucket (an hour or a day).

### 2. Per-agent limits

`Agent { validAfter, validUntil, categories }` plus per-token `{ perTx, daily, monthly }`.
A payment must pass the agent's limits and the wallet's per-token limits. Expired or removed
agents can do nothing.

### 3. Owner recovery

Guardians live in a shared `GuardianModule`, each wallet in its own namespace. The owner sets them
with `ownerCall(GuardianModule.configure)`: 2 to 8 guardians, threshold 2 or more, recovery delay
2 to 29 days (29 is the longest owner delay of 30 days minus the one day margin, so an owner delay
is always possible). Each guardian calls `voteRecovery(wallet, newOwner)`. At the threshold a recovery is
scheduled for `now + recoveryDelay`. After the delay anyone executes it: the owner changes, all
queued owner actions are cancelled, all agents and approved signatures are paused, and the owner
delay is switched off. Switching the delay off lets the new owner undo at once anything the old
key set up that only a delayed action could reverse: a 30-day delay, a 1-wei instant allowance, a
hook that denies everything, an adapter, a module, a token approval made through `ownerCall`, or a
freeze. The new owner turns the delay back on afterwards. A recovery belongs to the guardian set
that voted it: replacing the guardians retires it.
Cancelling needs the owner plus one guardian, so a thief holding only the owner key can't block a
recovery. A completed cancel also wipes the owner's queue (`cancelQueued` on the wallet, skipped
explicitly when the wallet no longer uses this guardian module; deliberately not a try/catch,
because the caller picks the gas limit and could starve the inner call), so a thief who cancels
late to slip a queued drain past a re-voted recovery loses that drain too. A gas sweep over the
cancel proves the queue is wiped whenever the cancel succeeds.

Known trade-offs of this design (accepted):

- The owner key plus one colluding or compromised guardian can cancel every recovery, again and
  again, so a recovery never lands while they collude. The thief gets only the instant allowance,
  because each cancel also wipes the queue; guardians should veto or cancel-all first and recover
  second.
- Cancel-all and recovery votes never expire. A vote cast weeks ago still counts toward the
  threshold when another guardian votes later (the vote keys are the guardian set, the queue
  epoch or the round, not a time).
- Oracle scores are only as short-lived as the deadline the signer picks: a signed score can be
  submitted by anyone until its deadline, an outsider chooses which of two same-nonce scores to
  submit, and `maxScoreAge` counts from submission. The scoring service must use 1 to 2 minute
  deadlines and sign one score per nonce.
- The freeze reason (`triggerFreeze`) is caller-chosen bytes and lands in `WalletFrozen.data`;
  anything that renders it must treat it as untrusted text. No event shows the quoted fee next to
  the paid fee; a monitor compares `PaymentExecuted.fee` with `FeeController.quote`.

**Trust assumption, stated plainly:** guardians reaching the threshold can take the wallet after
the recovery delay if the owner and every other guardian stay silent. Guardians are trusted as a
group. To keep that group hard to capture: at least 2 guardians, threshold at least 2, and
vetoes also need the threshold (a single guardian can freeze, but freezing never moves funds).
Recommended guardians: the owner's second device, a hardware wallet, a Safe, or Arcanum's
guardian service as one of several.

### 4. Owner delay

Off by default (`ownerDelay = 0`). When on (1 hour to 30 days):
- Owner withdrawals up to `instantAllowance[token]` per rolling 24h are immediate. Above that they
  are queued for `ownerDelay`.
- Changes that weaken security are queued: raising any limit, adding agents, installing adapters,
  removing hooks, removing guardians, lowering the guardian threshold, changing either delay,
  rotating modules, transferring ownership. Adapters and modules must also be on the factory's
  approved list for that role (signature adapter, escalation manager, vendor registry, oracle or
  guardian module), which only the protocol timelock changes. Neither a stolen owner key nor a
  tricked owner can install contract code the protocol has not reviewed, or put an approved
  contract into a role it was not approved for.
- Council votes: approving and rejecting are one vote per member per hold, final. A hold closes as
  REJECTED once approval can no longer reach the threshold, that is when rejections reach
  `members - threshold + 1` of the council the hold opened under (stored on the hold as `size`),
  so a minority cannot block the rest, and where the threshold equals the number of members any
  single member can still veto. A hold with too few rejections to close stays open until it
  expires or the owner cancels it; a pending hold reserves no limit budget (spend is counted only
  when it is released). A council change invalidates open holds as before.
- A due guardian recovery goes first: `execute` reverts `RecoveryMatured` while the wallet's
  current guardian module reports a recovery of the current guardian set whose delay has passed
  and that nobody has executed or cancelled (`GuardianModule.maturedRecovery`). Anyone can run
  `executeRecovery` at once (it wipes the queue), the owner plus one guardian can cancel it, and a
  new guardian set retires it, so the guard can never lock the queue for good. This closes the
  same-second tie at the end of the guardians' day of margin. Cancel-all has no committed time
  like a recovery, so a last cancel-all vote landing in the same second a queued action matures is
  still a same-block race, exactly like a veto: guardians must act before the eta.
- The anomaly oracle freezes a given wallet at most once an hour (`FREEZE_COOLDOWN`, stamped only
  when the oracle's call really froze the wallet). The first freeze is instant; a hostile signer
  cannot re-freeze after each owner unfreeze. The Safe replacing the signer is the final remedy.
- A freeze that came only from the anomaly oracle can be cleared by the owner at once even while
  the delay is on (`oracleFrozen`); a guardian, owner or policy freeze, including one set on top of
  an oracle freeze, still clears only through the delay. An oracle freeze never downgrades another.
- Changes that only tighten security are immediate: freeze, removing an agent, adding a hook,
  blocking a vendor, lowering a limit, cancelling one's own queued action.
- Guardians reaching the threshold can veto a queued action, or cancel every queued action at
  once (`GuardianModule.cancelQueued`, which moves the wallet's queue epoch; the vote is keyed by
  that epoch, so it works again after each cancel-all). Cancel-all blocks nothing: the owner can
  queue again.
- While guardians exist, the owner delay must be at least their recovery delay plus one day
  (`GuardianModule.minOwnerDelay`; `setOwnerDelay` and `GuardianModule.configure` both enforce it,
  so a queued change cannot mature before a recovery started within that day lands, and recovery
  wipes the queue). It applies only while the delay is on: a wallet creates guardians first, then
  arms the delay. Residual risk: the owner key plus one guardian can still cancel a recovery, and
  guardians must act inside the day.
- Anyone can execute a matured action, but not while the wallet is inside a payment, approval,
  withdrawal or `ownerCall`, so a hook or token callback cannot change the rules mid-payment.
- Freeze and agent validity are checked again after the hooks, so a freeze or recovery that a
  hook sets off stops that same payment.
- The USDC instant allowance may be zero while the delay is on, as an owner choice (the app's
  default stays non-zero). With zero, every withdrawal is scheduled and guardians at their
  threshold can veto it, so colluding guardians could trap the funds; that is part of the guardian
  trust assumption, as it already is for other tokens, which leave only through scheduled
  withdrawals.
- `ownerCall(target, data)` lets the owner make any other call (for example withdrawing a Gateway
  balance with `initiateWithdrawal` and `withdraw`, which only the depositor can call). It is
  always queued while the delay is on. Agents can never reach it. This keeps every future
  integration exitable without new wallet code. It is also how the owner configures guardians,
  the escalation council and vendor allowlist entries. It can't target the wallet itself or the
  fee controller (so recorded volume, which sets the fee tier, only comes from real payments).
- A queued action that guardians fail to veto runs with full owner power, like a queued
  withdrawal of the whole balance. That includes an `ownerCall` that approves a spender on a
  token: the spender can use the approval at once, and freezing the wallet does not stop it,
  because a token transfer never asks the wallet. Guardians should treat any queued `ownerCall`
  with the same care as a queued withdrawal.

### 5. More tokens

The owner enables tokens one by one (USDC, EURC, cirBTC...), each with its own limits in its own
units. Every agent transfer checks that the wallet's balance dropped by exactly what it sent, so a
token that takes more from the sender is refused. A token that charges the recipient instead passes
this check; the wallet's own accounting is still exact. Only enable tokens you know. Owner
withdrawals and rescue work for any ERC-20, enabled or not.

### 6. Safe signing (ERC-1271)

`isValidSignature(hash, sig)` returns the magic value only for a hash the wallet stored as
approved and not yet expired. It is a pure storage read, so it works with Gateway's simulation.
An agent approves a hash only through an adapter: it passes structured parameters, the adapter
returns `(hash, token, amount, recipient, expiry)`, and the wallet runs the full payment checks
for that token, amount and recipient, records the spend, and stores the hash. The wallet can't
check that the hash really encodes what the adapter reported, so it relies on the adapter for that:
only adapters on the factory's approved list (set by the protocol timelock) can be installed or
used, and withdrawing an adapter's approval invalidates its hashes in every wallet at once.
Adapters are installed by the owner (queued under the owner delay). A hash lives at most 1 hour,
so its use falls in the same window its spend was counted in. `isValidSignature` re-checks
everything the hash was approved under: invalid while the wallet is frozen, the agent is removed
or expired, the adapter is uninstalled or no longer approved, the token is disabled, the recipient
is blocked, or after `revokeAllSignatures`. Every change to the rules a hash was checked against
also counts as a revoke-all: token or agent limits, agents, flags, hooks, modules, and any
`ownerCall` (which is how vendor entries change). A hash approved under looser rules never
outlives them. Approving a hash counts its spend, adds to the fee volume (so signatures use up the
free allowance like payments do) and charges its fee, whether or not the hash is ever used.

Each adapter names the only contract that may check its hash: the token itself for EIP-3009, so a
contract with the same EIP-712 domain can't redeem it. Circle Gateway checks offchain from a caller
it doesn't specify, so Gateway hashes accept any caller; their digest pins Circle's GatewayWallet,
the source domain and USDC. Installing or uninstalling an adapter retires every approved signature,
and an adapter or module whose approval the timelock withdraws can never be approved again. Revoking never
refunds the counted spend, because the signature may already have been used. A revoked hash is
kept as a tombstone, so it can never be approved again, and the owner can revoke a hash before
it is approved.

Gateway: deposits go through EIP-3009 `receiveWithAuthorization` to `GatewayWallet` and count
against limits at deposit time. Burn intents from the Gateway balance count again at signing,
because they move funds onward to a new recipient. Withdrawing a Gateway balance back to the
wallet uses `ownerCall`. The burn intent adapter follows Circle's `BurnIntentLib` and
`TransferSpecLib`. On Arc Mainnet forks, its digest equals the one Circle's deployed
`GatewayWallet` computes (`domainSeparator` plus `getTypedDataHash`). Two limits:

- Gateway accepts ERC-1271 contract signatures when the burn intent is submitted with
  `contractSigner: true`. A Circle enclave simulates `isValidSignature` against an RPC quorum, so the
  check must stay read-only. Circle's current documentation does not describe an allowlist; confirm
  with Circle that no extra approval applies before relying on Gateway.
- The adapter pins the destination: the destination contract must be Circle's GatewayMinter and
  the destination token must be USDC on a domain listed when the adapter was deployed (Arc only at
  launch). Another chain needs a new adapter that the timelock approves.
- Gateway validates ERC-1271 against state up to 5 minutes old, so a freeze, revoke or rule change
  may take up to 5 minutes to reach Gateway. The spend was counted at approval, so this never
  lets more than the limits through.
- The recipient is checked as an address, but it receives funds on the destination domain. The
  same address on another chain can belong to someone else (for example an undeployed Safe), so
  owners should allowlist only recipients they know are controlled on that chain.

### 7. Rule hooks

Up to 8 hooks per wallet, called after the core checks with the full payment context. A hook can
return deny, escalate or freeze; it can't allow what the core denied. Hooks are stateful, so
future rules (velocity, reputation, time-of-day) ship as new hooks. A reverting hook denies the
payment (fail closed). Hooks never run on owner withdrawals or recovery, so a broken hook can't
lock funds.

### 8. Protocol fee

The fee is charged on agent outflow (payments, batches, signed authorizations), never on deposits,
owner withdrawals or recovery. It is paid in the same token to the fee recipient in the same
transaction and counts against the agent's and the wallet's limits.

- Every wallet gets a free allowance per token per rolling 30 days (`freeAllowance[token]`, set by
  the timelock). Agent payments inside it pay no fee. `FeeController` keeps each wallet's rolling
  30-day volume with the same window library the wallet uses.
- Above the allowance the rate follows that volume in up to 4 tiers (`tiers[token]`: volume
  threshold and bps, rates non-increasing as volume grows), set by the timelock.
- `fee = min(amount * tierBps / 10_000, maxFeePerPayment[token])`, with `MAX_FEE_BPS = 30` (0.3%)
  a constant in the contract.
- All fees go to one recipient address, set by the timelock.
- Global `bps`, per-token `maxFeePerPayment` and the recipient are set by the timelock (48 hours'
  public notice).
- The fee manager can set a lower rate for one wallet (enterprise plans, partners). Each new
  rate for a wallet must be lower than the last one, so the fee manager can never raise what a
  wallet pays. Only the timelock can remove a wallet's rate (`clearWalletRate`), with notice.
- `FeeController` address is immutable in each wallet; a wallet reads the current rate on every
  payment, so pricing changes apply to all wallets without new contracts, always with notice.
- Launch rate is 0. Turning it on is a timelock operation.
- The wallet enforces the 0.3% ceiling itself as well, and fails open: if the fee controller
  reverts or the fee transfer fails (for example a blocklisted recipient), the payment goes
  through without a fee rather than being blocked. A fee recipient equal to the wallet itself is
  skipped the same way. The fee is paid before the payment, so a balance that covers only the
  payment makes the payment fail rather than skip the fee.
- The fee transfer runs with a fixed 200,000 gas stipend (`FEE_GAS`): a real Arc USDC transfer to a
  cold recipient costs about 54,000, so the stipend is almost four times that. A fixed stipend
  means an agent cannot starve the fee leg by choosing its transaction gas limit, and a token
  that burns whatever gas it is given cannot take the payment with it. A token whose fee transfer
  needs more than the stipend never pays a fee. Success flag and return data are ignored; the
  balance that actually left is what counts. Less than the quote is accepted and counted; more
  than the quote reverts `UnsupportedToken`, because the limits were checked against the quote.
- Known limit: the free allowance is per wallet, and wallets are cheap to create, so volume can be
  split across wallets to stay inside it. Accepted at launch prices; revisit if it matters.
- There are no paid plans or subscriptions: the fee on agent payments is the only onchain charge.
  Paid services around the wallet (anomaly scoring, a managed guardian, hosted approvals and
  alerts) are offchain and need no contract code.

## Code size

Arc follows Osaka, so the 24,576-byte runtime limit applies. The wallet is too large for the
factory to embed it: its creation code is stored once as the code of two data contracts (it is
larger than one contract may be), and the factory deploys a full wallet from them with CREATE2.
Wallets stay complete, standalone contracts with no proxy and no `delegatecall`. Rolling-window, policy and signature
logic live in internal libraries to keep one copy of each rule.

### 9. Batch payments

`payBatch(Payment[])` runs each payment through the same checks in order; any denial reverts the
whole batch. An escalated item makes the batch revert with its index, so batches never
half-escalate. An item that gets a FREEZE verdict freezes the wallet and ends the batch without
reverting, so the freeze sticks; items before it stay paid. `approveSignature` handles a FREEZE
verdict the same way and returns a zero hash.

### 10. Factory addresses

A wallet's address depends only on the factory, the creator, the owner and the salt. The wallet
reads its fee controller and first modules from the factory while it is built, so a defaults
change between `predictWallet` and `createWallet` does not move the address, and funds sent to a
predicted address are never stranded. If the timelock withdraws the approval of a module that
is still a default, `createWallet` reverts until a replacement default is set, so no new wallet
starts with a withdrawn module.

### 11. Indexing

Every state an app shows can be rebuilt from events, with two derived rules:

- `ArcanumFactory.WalletCreated` finds every wallet. Only addresses from that event, emitted by
  the deployed factory, are Arcanum wallets: anyone can deploy the same code from a factory of
  their own that hands it other modules. The wallet's own events cover tokens, agents,
  limits, payments, escalations, signatures, hooks, adapters, modules, flags, the owner delay,
  withdrawals, `ownerCall`s, freezes and ownership. `EscalationCouncil`, `GuardianModule`,
  `VendorRegistry` and `FeeController` emit their own changes, keyed by wallet.
- `SignaturesRetired(epoch)` marks every signature approved before it as invalid. It fires on
  revoke-all and on every rule change that retires signatures.
- Derived: after `GuardianModule.RecoveryExecuted`, every agent of that wallet is paused until the
  owner sets it again. After any `OwnershipTransferred`, queued owner actions are void.
- Rolling-window spend and fee volume are read from views (`agentSpent`, `walletSpent`,
  `ownerWithdrawn`, `FeeController.volumeOf`), not rebuilt from events.

## Invariants (tested by fuzzing and invariant suites)

1. For every agent, token and window: outflow attributed to the agent, fees included, ≤ the
   agent's cap.
2. For every token and window: total agent outflow, fees included, ≤ the wallet's cap.
3. While the owner delay is on, owner outflow per 24h without a matured queued action ≤ the
   instant allowance.
4. No call sequence by agents, council, oracle, hooks or adapters moves tokens to an address other
   than a checked recipient or the fee recipient.
5. `isValidSignature` returns the magic value only for hashes stored by an approved path.
6. The owner (or, after recovery, the new owner) can always withdraw every token, subject only to
   the instant allowance and the owner delay.
7. Only the configured parties change each piece of state (access-control matrix).
8. The fee never exceeds `MAX_FEE_BPS` or the per-payment maximum, and is never charged on owner
   outflows.

## Verification plan

- Unit tests per feature, invariant tests for the list above, fuzzing of the bucket arithmetic.
- Symbolic checks (Halmos) on the rolling-window library and the access-control matrix.
- Static analysis (Slither, Aderyn) in CI.
- Arc semantics on `arc-anvil` and Arc Mainnet forks: native value, blocklist, EIP-3009 with ERC-1271.
- External audit before caps are raised; mainnet starts with small limits. Scope and reviewer
  instructions are in `audit/AUDIT-SCOPE.md` and `audit/ATTACK-PROMPT.md`.
