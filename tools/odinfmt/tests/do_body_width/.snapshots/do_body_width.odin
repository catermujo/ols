package do_body_width

Placement :: struct {
    at:    [2]f32,
    width: f32,
}

card :: proc(at: [2]f32, width: f32, clip: bool, detail := 0, contour: []f32 = nil, rect := [4]f32{}) -> bool {
    return true
}

ready :: proc(first: string, second: string, third: string, fourth: string) -> bool {
    return true
}

main :: proc() {
    pulled, hovered := false, true
    position, size := [2]f32{}, [2]f32{}
    contour: [8]f32
    placement: Placement

    // A converted body that is too long for one line moves onto its own lines.
    if hovered {
        pulled = true
    } else if !pulled {
        card(
            position + size * [2]f32{0.18, 0.20},
            size.x * 0.64,
            true,
            detail = 2,
            contour = contour[:],
            rect = [4]f32{position.x, position.y, size.x, size.y},
        )
    }

    if !pulled {
        card(position + size * [2]f32{0.18, 0.20}, size.x * 0.64, true, detail = 2, contour = contour[:], rect = {})
    }

    for !pulled {
        card(position + size * [2]f32{0.18, 0.20}, size.x * 0.64, true, detail = 2, contour = contour[:], rect = {})
    }

    when ODIN_DEBUG {
        card(position + size * [2]f32{0.18, 0.20}, size.x * 0.64, true, detail = 2, contour = contour[:], rect = {})
    }

    // A nested `do` body, a trailing comment and an `else` keep the same layout on a second run.
    if hovered {
        if !pulled do card(position + size * [2]f32{0.18, 0.20}, size.x * 0.64, true, detail = 2, contour = contour[:])
    }

    if !pulled {
        card(position + size * [2]f32{0.18, 0.20}, size.x * 0.64, true, detail = 2, contour = contour[:], rect = {})
    } else do pulled = true

    if !pulled {
        card(position + size * [2]f32{0.18, 0.20}, size.x * 0.64, true, detail = 2, contour = contour[:], rect = {})
    } // card

    // The same holds after a broken header.
    if ready(
        "first value is deliberately long",
        "second value is deliberately long",
        "third value is deliberately long",
        "fourth",
    ) {
        card(
            position + size * [2]f32{0.18, 0.20},
            size.x * 0.64,
            true,
            detail = 2,
            contour = contour[:],
            rect = {position.x, position.y, size.x, size.y},
        )
    }

    if ready(
        "first value is deliberately long",
        "second value is deliberately long",
        "third value is deliberately long",
        "fourth",
    ) { placement = {
            at    = position,
            width = size.x,
        } }

    if ready(
        "first value is deliberately long",
        "second value is deliberately long",
        "third value",
        "fourth",
    ) { return }
}
