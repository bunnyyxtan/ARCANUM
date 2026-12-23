# Security

Arcanum runs on Arc Mainnet with real USDC. The contracts have not had an
independent audit.

Project website: [https://thearcanum.in](https://thearcanum.in)

## Reporting

Report security issues privately. Email [security@thearcanum.in](mailto:security@thearcanum.in),
or use GitHub private vulnerability reporting for this repository when available. Do not
share exploit details in public issues.

Do not include real private keys, seed phrases, service-role keys, API tokens,
or live user secrets in reports.

## In Scope

- Solidity contracts in `packages/contracts`
- TypeScript and Python SDK signing logic
- SIWE auth and session handling
- tRPC/API tenant and wallet isolation
- Supabase service-role boundaries and env handling
- Ponder indexer correctness
- Public explorer, badge, and approver routes
- Deployment and CI configuration that could leak secrets

## Out of Scope

- Spam, phishing, or social engineering reports
- Third-party wallet bugs
- Arc network outages or RPC problems
- Issues that require leaked private keys or compromised user devices
- Denial-of-service reports without a practical security impact

## Bounty Status

No paid bug bounty is funded yet. Scope is documented at `/security/bug-bounty`
in the docs app so researchers know which areas matter.
