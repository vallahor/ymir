import { total } from "./a";

export const HELP = "Call console.log(cart) to print the cart";

export function checkout(prices: number[], coupon: string): number {
  console.log("checkout", prices.length, "items");
  const sum = total(prices);
  const off = coupon === "TEN" ? 0.1 : 0;
  console.log(`coupon ${coupon}: ${off * 100}% off`);
  return sum * (1 - off);
}
