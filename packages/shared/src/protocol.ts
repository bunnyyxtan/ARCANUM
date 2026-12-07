import protocol from "../../contracts/deployments/protocol-arc-mainnet-v2.json";

const ADDRESS = /^0x[0-9a-fA-F]{40}$/;

function contract(name: string): `0x${string}` {
  const value = (protocol.contracts as Record<string, string>)[name];
  if (!value || !ADDRESS.test(value)) {
    throw new Error(`The v2 deployment record has no valid address for ${name}.`);
  }
  return value as `0x${string}`;
}

/** The v2 ArcanumFactory. A wallet belongs to Arcanum when this factory created it. */
export function protocolFactoryAddress(): `0x${string}` {
  return contract("ArcanumFactory");
}
