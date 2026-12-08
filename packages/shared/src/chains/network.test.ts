import { afterEach, describe, expect, it, vi } from "vitest";
import metadata from "./network-metadata.test.json";

// The values are read once at module load, so every case imports a fresh copy.
const loadNetwork = () => import("./network");

afterEach(() => {
  vi.unstubAllEnvs();
  vi.resetModules();
});

describe("Arc network", () => {
  it("is Arc Mainnet", async () => {
    const network = await loadNetwork();
    expect(network.ARC_CHAIN_ID).toBe(5042);
    expect(network.arcChain.id).toBe(5042);
    expect(network.ARC_NETWORK_NAME).toBe("Arc Mainnet");
  });

  it("refuses to start when an override blanks a mainnet value", async () => {
    vi.stubEnv("NEXT_PUBLIC_ARC_MAINNET_RPC_URL", "");
    await expect(loadNetwork()).rejects.toThrow(/blank/);
  });
});

describe("published cross-language network metadata", () => {
  it("matches the shared authoritative defaults", async () => {
    for (const name of [
      "NEXT_PUBLIC_ARC_MAINNET_RPC_URL",
      "ARC_MAINNET_RPC_URL",
      "NEXT_PUBLIC_ARC_MAINNET_EXPLORER_URL",
      "ARC_MAINNET_EXPLORER_URL",
      "NEXT_PUBLIC_ARC_MAINNET_USDC_ADDRESS",
      "ARC_MAINNET_USDC_ADDRESS",
    ]) {
      vi.stubEnv(name, undefined);
    }
    const mainnet = await import("./arc-mainnet");

    expect({
      chainId: mainnet.ARC_MAINNET_CHAIN_ID,
      name: mainnet.arcMainnet.name,
      rpcUrl: mainnet.ARC_MAINNET_RPC_URL,
      explorerUrl: mainnet.ARC_MAINNET_EXPLORER_URL,
      usdcAddress: mainnet.ARC_MAINNET_USDC_ADDRESS,
    }).toEqual(metadata.mainnet);
  });
});
