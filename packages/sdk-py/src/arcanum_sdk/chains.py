import os

# Arc Mainnet parameters as published by Circle at the public launch on
# 16 September 2026 (docs.arc.io, "Connect to Arc"). Each value except the chain
# id can be overridden from the environment, for example to use a keyed RPC
# provider. The chain id is fixed by the network: it is signed into every
# transaction, so it is not something to configure.
ARC_MAINNET_CHAIN_ID = 5042
ARC_MAINNET_RPC_URL = os.getenv("ARC_MAINNET_RPC_URL") or "https://rpc.mainnet.arc.io"
ARC_MAINNET_EXPLORER_URL = os.getenv("ARC_MAINNET_EXPLORER_URL") or "https://explorer.arc.io"
ARC_MAINNET_USDC_ADDRESS = (
    os.getenv("ARC_MAINNET_USDC_ADDRESS") or "0x3600000000000000000000000000000000000000"
)

arc_mainnet = {
    "id": ARC_MAINNET_CHAIN_ID,
    "name": "Arc",
    "rpc_url": ARC_MAINNET_RPC_URL,
    "explorer_url": ARC_MAINNET_EXPLORER_URL,
    "usdc": ARC_MAINNET_USDC_ADDRESS,
}
