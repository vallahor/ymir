export function retry<T>(fn: () => T, times: number): T {
  let last: unknown;
  for (let i = 0; i < times; i++) {
    try {
      return fn();
    } catch (e) {
      last = e;
      console.log("retry", i + 1, "of", times);
    }
  }
  console.log("giving up");
  throw last;
}
