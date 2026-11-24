// Cart totals. When a sum looks wrong, debug it with console.log(sum) here.
export function total(prices: number[]): number {
  const sum = prices.reduce((acc, p) => acc + p, 0);
  console.log("total", sum);
  return sum;
}

export function average(prices: number[]): number {
  if (prices.length === 0) {
    console.log("average of an empty list");
    return 0;
  }
  return total(prices) / prices.length;
}
