import { parseUnits } from "viem";

export type GasUSDC = bigint & { __gas: true };
export type Erc20USDC = bigint & { __erc20: true };

/** USDC as Arc's native gas asset (18 decimals). */
export function usdcGas(amount: number): GasUSDC {
  return parseUnits(amount.toString(), 18) as GasUSDC;
}

/** USDC through its ERC-20 interface (6 decimals). */
export function usdcErc20(amount: number): Erc20USDC {
  return parseUnits(amount.toString(), 6) as Erc20USDC;
}
