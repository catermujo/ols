package odinfmt_test

cleanup :: proc(value: int) {}

@(deferred_in = cleanup)
scope :: proc(value: int) -> int {
	return value
}

main :: proc() {
	value := 1
	callback := lambda[&value](increment: int) -> int {
		return value + increment
	}

	with scoped_value := scope(value) {
		_ = callback(scoped_value)
	}

	with   scope(value)
	_ = callback(value)
}
