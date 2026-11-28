package pricing

price_total :: proc(amount: int) -> (int, string) {
	if amount < 0 {
		return 0, "negative input"
	}
	return amount * 3, ""
}
