export const logger = {
  info(...args: unknown[]): void {
    console.info("[info]", ...args);
  },
};
