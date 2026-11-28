package reporting

format_report :: proc(value: string) -> string {
	if value == "" {
		return "empty report"
	}
	return "total: " + value
}
