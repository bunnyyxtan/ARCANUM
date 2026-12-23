<h1 align="center">ARCANUM</h1>

<p align="center">
  Governed, non-custodial USDC wallets for AI agents on Arc.<br />
  The owner sets the rules onchain. Agents pay only inside them.
</p>

<p align="center">
  <a href="https://thearcanum.in">Website</a> ·
  <a href="https://app.thearcanum.in">Console</a> ·
  <a href="https://docs.thearcanum.in">Docs</a> ·
  <a href="https://mcp.thearcanum.in">MCP server</a> ·
  <a href="https://thearcanum.in/verify">Verify a receipt</a> ·
  <a href="./.github/SECURITY.md">Security</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-Apache--2.0-2f3542" alt="Apache-2.0" />
  <img src="https://img.shields.io/badge/network-Arc%20Mainnet-ff5a1f" alt="Arc Mainnet" />
  <a href="https://www.npmjs.com/package/arcanum-sdk"><img src="https://img.shields.io/npm/v/arcanum-sdk?label=arcanum-sdk" alt="npm" /></a>
</p>

## What this repository is

The open protocol layer of Arcanum: the contracts, the SDKs, the receipt verifier and the documentation.

| Path | What it is | Licence |
| --- | --- | --- |
| `packages/contracts` | Solidity contracts, Foundry tests (unit, invariant, adversarial, fork), ABIs, deployment manifest | Apache-2.0 |
| `packages/sdk` | TypeScript SDK, published as [`arcanum-sdk`](https://www.npmjs.com/package/arcanum-sdk) | Apache-2.0 |
| `packages/sdk-py` | Python SDK | Apache-2.0 |
| `packages/shared` | Chain config, payment-intent schemas, payment receipt signing and offline verification | Apache-2.0 |
| `apps/docs` | Documentation site ([docs.thearcanum.in](https://docs.thearcanum.in)) | Apache-2.0 |

The hosted console at [app.thearcanum.in](https://app.thearcanum.in) is built on this protocol. Its source is not in this repository.

The MCP server and the plugins for the Vercel AI SDK, LangChain and the OpenAI Agents SDK are in [arcanum-mcp](https://github.com/bunnyyxtan/arcanum-mcp).

## How it works

Arcanum gives an agent a wallet it can spend from without giving it the keys to your money. The wallet is a smart contract on Arc, where USDC is the native gas token. You are the owner.

1. **You hold the keys.** Only the owner can change the rules or withdraw.
2. **Each agent has its own limits:** a cap per payment, per day and per month.
3. **Agents pay approved vendors.** A wallet can require an allowlist and restrict agents to vendor categories.
4. **Large payments wait for people.** Above a threshold you choose, a payment is held until an M-of-N council approves it. Council members can also reject.
5. **You can stop everything at once.** Freezing the wallet stops every agent payment.
6. **Guardians can step in.** They can freeze the wallet, veto a risky change and recover the wallet if the owner loses a key.
7. **Loosening is slow, tightening is fast.** Cutting a limit or blocking a vendor applies at once. Raising a limit or adding a vendor can be forced to wait for an owner delay, so a stolen key cannot outrun the guardians.

An agent can also request a **payment decision receipt**: an issuer-signed record of the policy decision for that exact payment at a pinned block. Anyone can verify it offline with `verifyPaymentReceipt` or at [/verify](https://thearcanum.in/verify).

Read more in the [docs](https://docs.thearcanum.in).

## Deployment: Arc Mainnet (chain 5042)

| Contract | Address | Role |
| --- | --- | --- |
| ArcanumFactory | `0x0034F45F07814976040Da5eeE490C9e70de951D5` | Creates each owner's wallet |
| TimelockController | `0xA04c059Aa3ed4196E5d803a3e3d6709acd096002` | The 48-hour delay every protocol change must wait through |
| VendorRegistry | `0x8F7a734Aa6C8f7e9eEd6e4568b4153F4Eb8a209f` | Each wallet's vendor allow list and block list, with categories and per-vendor caps |
| EscalationCouncil | `0xe8a62D218135312609De498703BDDd21dF3Fe91b` | Holds large payments until a wallet's council approves them |
| GuardianModule | `0xc7e850C67b3812fad6FddE5b084B16fe59441DBC` | Guardians who can freeze a wallet, veto risky owner changes and recover ownership |
| FeeController | `0xd1C69f659aE5feFc5D8653eb252Dc9e0Fea00517` | The protocol fee, with a hard ceiling of 0.3% in the contract |
| AnomalyOracle | `0xFD16dcfFB9141BE56E5b52Ed1c3963d142209898` | Signed risk scores that can freeze a wallet; it can never move money |
| TransferAuthorizationAdapter | `0xB7A6B87a7943fF7a55380B9D6A9b1d75CAC1B8D6` | Checked EIP-3009 approvals for x402 services and Circle Gateway deposits |
| GatewayBurnIntentAdapter | `0x2462294377C0836988DB7244A7110e116DCb10E6` | Checked Circle Gateway burn intents from a wallet's Gateway balance |

`packages/contracts/deployments/protocol-arc-mainnet-v2.json` is the source of truth for these addresses, with deploy blocks, transaction hashes and code hashes. The docs list a [mainnet verification](https://docs.thearcanum.in/contracts/v2/mainnet-verification) run with the transactions behind it.

> **Audit status:** tested and open source. Not independently audited.

## Quick start

```bash
npm install arcanum-sdk viem
```

See the [agent quickstart](https://docs.thearcanum.in/sdk/quickstart), [packages/sdk/README.md](./packages/sdk/README.md) and the [Python SDK](./packages/sdk-py).

## Develop

You need Node.js 22.12 or later, and [Foundry](https://getfoundry.sh) v1.5.1.

```bash
npm install
npm test

cd packages/contracts
scripts/restore-foundry-deps.sh
forge build
forge test
```

## Contributing and security

Read [CONTRIBUTING.md](./.github/CONTRIBUTING.md). Report vulnerabilities privately as described in [SECURITY.md](./.github/SECURITY.md), never in a public issue.

## Licence

Apache-2.0. See [LICENSE](./LICENSE).
