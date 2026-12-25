package odinfmt_test

main :: proc() {
	#no_bounds_check for i := 0; i < 100; i += 1 {
	}

	#no_bounds_check buf = buf[8:]
}

procedure_no_bounds_check :: proc() where 1 == 1 #no_bounds_check {}
procedure_multiple_tags_line_wrap :: proc(
	a, b, c: int,
) -> (
	int,
	bool,
) where really_long_const_name_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa >
	really_long_const_name_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
#no_bounds_check \
#optional_ok {}
procedure_type_assert :: proc() #type_assert {}
procedure_no_type_assert :: proc() #no_type_assert {}
procedure_downcast_assert :: proc() #downcast_assert {}
procedure_no_downcast_assert :: proc() #no_downcast_assert {}

// odinfmt: disable
@(require_results)
foo :: proc() -> int {
    return 0
}
// odinfmt: enable
