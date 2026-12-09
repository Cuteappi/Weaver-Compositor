// The drawers as a launcher: clicks, dragging tiles out, and the keyboard (search, arrows).
package booth

import "core:fmt"
import sdl "vendor:sdl3"
import b3 "packages:bindings/box3d"

// ---------------------------------------------------------------------------- input

// A click on drawer i (booth_activate): look into it, switch to it from another, or, when
// already looking into it, close it and go back to the overview.
drawers_click :: proc(i: int) {
	if drawers.view == i {
		drawers_leave()
		return
	}
	open_view(i)
}

// Opens drawer i (closing the one open before) and flies the camera above it. Entering
// the drawer view starts a fresh search and remembers where to go back to.
@(private = "file")
open_view :: proc(i: int, duration: f32 = -1) {
	d := &drawers
	if d.view == i do return
	if d.view >= 0 {
		booth.drawer_open[d.view] = false
	} else {
		d.return_to = scene.current
		clear(&d.query)
		search()
	}
	booth.drawer_open[i] = true
	d.view, d.last_view = i, i
	load_textures(i)
	if len(d.query) == 0 || d.selected < 0 || d.tiles[d.selected].drawer != i do d.selected = first_tile(i)
	eye, target := view_pose(i)
	scene_look_at(eye, target, duration)
}

// Closes the drawer being looked into and flies back to where the view was opened from
// (the overview, or the workspace MOD+D was pressed on). False if there is no drawer view.
drawers_leave :: proc() -> bool {
	d := &drawers
	if d.view < 0 do return false
	booth.drawer_open[d.view] = false
	d.view = -1
	scene_go_to(d.return_to)
	return true
}

// A right press in a drawer view: on a tile it does nothing (it is not a click), anywhere
// else it leaves. False outside drawer views.
drawers_right_click :: proc() -> bool {
	if drawers.view < 0 do return false
	if hovered_tile() < 0 do drawers_leave()
	return true
}

// Releasing the left button on a tile that was pressed without dragging launches it (any
// other release throws or knocks, physics_grab_end). True if it launched.
drawers_grab_release :: proc() -> bool {
	g := &physics.grab
	if !g.active || g.moved || g.object < 0 || g.object >= len(physics.objects) do return false
	t := physics.objects[g.object].kind - TILE_KIND
	if t < 0 do return false
	physics_grab_end()
	launch(t)
	return true
}

// A click on the tile under the pointer (scripted clicks, the middle button). True if
// there was one.
drawers_click_tile :: proc() -> bool {
	t := hovered_tile()
	if t < 0 do return false
	launch(t)
	return true
}

@(private = "file")
hovered_tile :: proc() -> int {
	if physics.hover < 0 || physics.hover >= len(physics.objects) do return -1
	t := physics.objects[physics.hover].kind - TILE_KIND
	return t if t >= 0 else -1
}

// The tile pops up and glows; the app starts a moment later (drawers_update) as the camera
// flies to the workspace it will open on.
@(private = "file")
launch :: proc(t: int) {
	d := &drawers
	if d.launch >= 0 do return
	d.launch, d.launch_at = t, scene.time + LAUNCH_DELAY
	d.tiles[t].pop = 1
	if o := tile_object(t); o >= 0 {
		body := physics.objects[o].body
		m := b3.Body_GetMass(body)
		b3.Body_ApplyLinearImpulseToCenter(body, {0, m * 1.7, 0}, true)
		b3.Body_SetAngularVelocity(body, {rng_range(&d.rng, -4, 4), rng_range(&d.rng, -2, 2), rng_range(&d.rng, -4, 4)})
	}
}

// What the tooltip says over a tile, or over a drawer front.
drawers_tooltip :: proc() -> (name, action: string, ok: bool) {
	d := &drawers
	if t := hovered_tile(); t >= 0 {
		return d.apps[d.tiles[t].app].name, "click to launch · drag to throw", true
	}
	if booth.hover >= 0 && booth.hover < len(booth.props) {
		p := &booth.props[booth.hover]
		if p.kind == .Drawer {
			g := &d.groups[p.index]
			if d.view == p.index do return p.name, "close", true
			if g.count > 0 do return p.name, fmt.tprintf("look inside  (%d apps)", g.count), true
			return p.name, "look inside", true
		}
	}
	return "", "", false
}

// ---------------------------------------------------------------------------- keyboard

// MOD+D: opens the drawer view on the last drawer used (Favourites at first), from
// anywhere, or closes it.
drawers_launcher_toggle :: proc() {
	if drawers_leave() do return
	open_view(drawers.last_view)
}

// A key while a drawer is open: WC keeps every key press (releases still go to the seat,
// which drops those it never saw pressed, so no modifier sticks in a client). MOD
// combinations stay compositor keybinds; MOD+D closes. False if no drawer is open.
drawers_key :: proc(sc: sdl.Scancode, key: sdl.Keycode, mod: sdl.Keymod, down: bool) -> bool {
	d := &drawers
	if d.view < 0 || !down do return false
	// MOD+D, Super+Space or MOD+Space closes it; other MOD keys go to the compositor
	if mod & input_mod() != {} || mod & sdl.KMOD_GUI != {} {
		if sc != .D && !(sc == .SPACE && mod & (sdl.KMOD_GUI | input_mod()) != {}) do return false
		drawers_leave()
		return true
	}
	ctrl := mod & sdl.KMOD_CTRL != {}
	shift := mod & sdl.KMOD_SHIFT != {}
	#partial switch sc {
	case .ESCAPE:
		drawers_leave()
	case .LEFT:
		step_drawer(-1)
	case .RIGHT:
		step_drawer(1)
	case .UP:
		step_tile(-1)
	case .DOWN:
		step_tile(1)
	case .TAB:
		step_tile(-1 if shift else 1)
	case .RETURN, .KP_ENTER:
		if d.selected >= 0 do launch(d.selected)
	case .BACKSPACE:
		// drop the last character (and the rest of a multi-byte one)
		for len(d.query) > 0 {
			c := pop(&d.query)
			if c & 0xC0 != 0x80 do break
		}
		search()
	case:
		if ctrl {
			if sc == .U {
				clear(&d.query)
				search()
			}
		} else if key >= 0x20 && key < 0x7f && len(d.query) < 40 {
			c := u8(key)
			append(&d.query, c + 32 if c >= 'A' && c <= 'Z' else c)
			search()
		}
	}
	return true
}

// Text for the search from a scripted test (`type:`, while a drawer is open): \n is Enter,
// \t Tab, \e Escape. False if no drawer is open.
drawers_type :: proc(text: string) -> bool {
	if drawers.view < 0 do return false
	for c in transmute([]u8)text {
		switch c {
		case '\n': drawers_key(.RETURN, 0, {}, true)
		case '\t': drawers_key(.TAB, 0, {}, true)
		case 0x1b: drawers_key(.ESCAPE, 0, {}, true)
		case: drawers_key(.UNKNOWN, sdl.Keycode(c), {}, true)
		}
	}
	return true
}

// Scores every tile against the query; the best match anywhere is selected and its drawer
// opened. An empty query matches everything.
@(private = "file")
search :: proc() {
	d := &drawers
	q := string(d.query[:])
	best, best_score := -1, 0
	d.matches = 0
	for &t, i in d.tiles {
		t.score = 1 if q == "" else app_match(&d.apps[t.app], q)
		if t.score > 0 do d.matches += 1
		if t.score > best_score do best, best_score = i, t.score
	}
	if q == "" || d.view < 0 do return
	d.selected = best
	if best >= 0 && d.tiles[best].drawer != d.view do open_view(d.tiles[best].drawer, SLIDE_TIME)
}

// The first tile (by name) of drawer i that matches the search, or -1.
@(private = "file")
first_tile :: proc(i: int) -> int {
	g := &drawers.groups[i]
	for t in g.first ..< g.first + g.count do if drawers.tiles[t].score > 0 do return t
	return -1
}

@(private = "file")
step_drawer :: proc(dir: int) {
	d := &drawers
	at := 0
	for di, k in NAV_ORDER do if di == d.view do at = k
	for _ in 0 ..< DRAWER_COUNT {
		at = (at + dir + DRAWER_COUNT) % DRAWER_COUNT
		if d.groups[NAV_ORDER[at]].count > 0 {
			next := NAV_ORDER[at]
			best, best_score := -1, 0
			g := &d.groups[next]
			for t in g.first ..< g.first + g.count do if d.tiles[t].score > best_score do best, best_score = t, d.tiles[t].score
			open_view(next, SLIDE_TIME)
			d.selected = best
			return
		}
	}
}

// Up/Down: the previous/next tile (by name) in the open drawer, among those that match.
@(private = "file")
step_tile :: proc(dir: int) {
	d := &drawers
	g := &d.groups[d.view]
	if g.count == 0 do return
	k := d.selected - g.first if d.selected >= g.first && d.selected < g.first + g.count else (-1 if dir > 0 else 0)
	for _ in 0 ..< g.count {
		k = (k + dir + g.count) % g.count
		if d.tiles[g.first + k].score > 0 {
			d.selected = g.first + k
			return
		}
	}
}
