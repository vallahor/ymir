package pricing

first_caller :: proc() {
	_, _ = price_total(1)
}

second_caller :: proc() {
	_, _ = price_total(2)
}

// price_total is a comment occurrence, not a semantic reference.
