# arcanum-sdk

Python SDK for paying from an Arcanum governed wallet on Arc Mainnet. It
signs transactions with the caller's agent account and never talks to an
Arcanum-hosted API.

The example below targets Arc Mainnet, where the hosted product runs; mainnet
wallets hold real USDC and the contracts are unaudited, so keep pilot caps
small. The deployed addresses are in `packages/contracts/deployments/`.
Never hard-code private keys, commit `.env` files, or paste wallet secrets into
issues, screenshots, or logs.

## Agent quickstart: governed wallet

`ArcanumWalletClient` pays from an Arcanum governed wallet. The agent makes its
own key where it runs and shares only the address. The owner adds that address
as an agent and gives it its own limits (an agent can spend nothing until it has
its own limits). Send the agent address about 1 USDC: the agent sends its own
transactions and on Arc the gas is USDC.

This Python client has unit tests. The steps below were run on a local fork of Arc
Mainnet: a 5 USDC payment came back `paid`, 150 USDC came back `escalated` (held for the
council), 300 USDC above the agent's cap raised `PolicyDeniedError` and a payment to a
frozen wallet raised `WalletFrozenError`; both refusals cost the agent no gas. The same
flow was also run with the TypeScript client. It has not run against live Arc Mainnet. It needs `web3` 7 (installed with it) and was tested on Python 3.12
and 3.14; 3.11 is allowed but was not run. The fork flow above ran on `web3` 6; with `web3` 7 the unit tests
pass and a refused payment on a fork returns the typed error, but the paid and held flows have not been re-run.

Wallets come from the ArcanumFactory on Arc Mainnet, `0x0034F45F07814976040Da5eeE490C9e70de951D5` (see `packages/contracts/deployments/protocol-arc-mainnet-v2.json`). The owner calls `createWallet(owner, salt)`, then `setToken` for USDC, `setAgent` and `setAgentLimits`; `apps/docs` Quickstart has the full owner code.

Step 1, run once. It writes the key to `agent.key` and prints only the address. Move the key
into your secret store as `AGENT_PRIVATE_KEY` and delete the file:

```python
import os

from eth_account import Account

account = Account.create()
fd = os.open("agent.key", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)  # never commit this file
with os.fdopen(fd, "w") as f:
    f.write(account.key.hex())
print("Give this address to the wallet owner:", account.address)
```

Step 4, every time the agent pays, once the owner has added the agent:

```python
import os

from eth_account import Account
from arcanum_sdk import ArcanumWalletClient, arc_mainnet

agent_signer = Account.from_key(os.environ["AGENT_PRIVATE_KEY"])

wallet = ArcanumWalletClient(
    wallet_address=os.environ["ARCANUM_WALLET"],
    chain=arc_mainnet,
    rpc_url=arc_mainnet["rpc_url"],
    agent_signer=agent_signer,
)

usdc = "0x3600000000000000000000000000000000000000"
vendor = os.environ["VENDOR_ADDRESS"]
verdict, _ = wallet.simulate_pay(usdc, vendor, 5_000_000)  # 5 USDC, 6-decimal units
result = wallet.pay(usdc, vendor, 5_000_000)
# result.status is "paid", "escalated" (held for the council) or "frozen".
```

A payment the rules refuse raises before any gas is spent.
