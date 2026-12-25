package odinfmt_test

count_down :: proc(n: int) -> int {
	if n <= 0 do return 0
	return #must_tail   count_down(n - 1)
}
