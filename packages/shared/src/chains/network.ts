import {
  ARC_MAINNET_CHAIN_ID,
  ARC_MAINNET_EXPLORER_URL,
  ARC_MAINNET_RPC_URL,
  ARC_MAINNET_USDC_ADDRESS,
  ARC_MAINNET_WS_URL,
  arcMainnet,
} from "./arc-mainnet";

/**
 * The Arc network the whole system talks to: Arc Mainnet.
 *
 * The values default to the parameters Circle published at launch; an operator
 * override that blanks one of them fails loudly at startup instead of silently
 * reading the wrong endpoint.
 */
const missing = [
  ["NEXT_PUBLIC_ARC_MAINNET_RPC_URL", ARC_MAINNET_RPC_URL],
  ["NEXT_PUBLIC_ARC_MAINNET_EXPLORER_URL", ARC_MAINNET_EXPLORER_URL],
  ["NEXT_PUBLIC_ARC_MAINNET_USDC_ADDRESS", ARC_MAINNET_USDC_ADDRESS],
]
  .filter(([, value]) => !value)
  .map(([name]) => name);

if (missing.length > 0) {
  throw new Error(
    `These Arc Mainnet values are blank: ${missing.join(
      ", ",
    )}. Unset the override to use the published Arc Mainnet value, or set a valid one.`,
  );
}

export const arcChain = arcMainnet;
export const ARC_CHAIN_ID = ARC_MAINNET_CHAIN_ID;
export const ARC_RPC_URL = ARC_MAINNET_RPC_URL;
export const ARC_WS_URL = ARC_MAINNET_WS_URL;
export const ARC_EXPLORER_URL = ARC_MAINNET_EXPLORER_URL;
export const ARC_USDC_ADDRESS = ARC_MAINNET_USDC_ADDRESS;
export const ARC_NETWORK_NAME = "Arc Mainnet";
export const ARC_NETWORK_BADGE = "ARC MAINNET";
