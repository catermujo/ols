package nested_do_comment

f :: proc(
    a: string = "",
    b: bool = false,
    c: bool = false,
    d: int = 0,
    e: string = "",
) {  }

main :: proc() {
    x, y := true, true

    if x do if y do f()     // Both headers stay flat.

    if x {
        if y do f("a moderately long argument", true, false, 1)
    } // Outer block breaks; inner header fits.

    if x {
        if y {
            f(
                "a moderately long argument",
                true,
                false,
                1,
                "another moderately long argument",
            )
        }
    } // Both blocks break.

    if x {
        f("a moderately long argument", true, false, 1)
    }; if y do f()     // Last same-line sibling owns comment.
}
