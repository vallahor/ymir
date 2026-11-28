package billing_tests

import "core:testing"
import "../src/pricing"

@(test)
price_test :: proc(t: ^testing.T) {
	value, err := pricing.price_total(2)
	testing.expect(t, value == 6 && err == "")
}
