import { checkout } from "./b";

export interface Order {
  id: string;
  prices: number[];
  coupon: string;
}

export function place(order: Order): number {
  const due = checkout(order.prices, order.coupon);
  console.log(
    "order",
    order.id,
    "due",
    due,
  );
  return due;
}

export function cancel(order: Order): void {
  console.log("cancel", order.id);
}
