// Drawing a workspace's windows into its screen texture: their frames and surfaces, the
// open and close animations.
package wc

// ---------------------------------------------------------------------------- drawing

// Unit quad -> output pixel rect, in clip space.
pixel_quad :: proc(x, y, w, h: f32) -> Mat4 {
	return target_quad({f32(scene.output.x), f32(scene.output.y)}, x, y, w, h)
}

// Unit quad -> pixel rect of a target `size` pixels big (the output, or the docked tube
// image, whose pixels are desktop pixels), in clip space.
target_quad :: proc(size: Vec2, x, y, w, h: f32) -> Mat4 {
	W, H := size.x, size.y
	return Mat4 {
		w / W * 2, 0, 0, (x + w * 0.5) / W * 2 - 1,
		0, -h / H * 2, 0, (y + h * 0.5) / H * 2 - 1,
		0, 0, 1, 0,
		0, 0, 0, 1,
	}
}

// ---------------------------------------------------------------------------- open / close

WINDOW_RADIUS :: 18 // rounded window corners (px); must match window_mask in mesh.frag
FRAME_MARGIN  :: 26 // room around a window for its border glow and shadow (px)
OPEN_TIME     :: 0.34 // a new window pops in: grows from POP_FROM with a soft overshoot, fading in
CLOSE_TIME    :: 0.24 // a closed one shrinks back towards POP_FROM, fading out
POP_FROM      :: 0.82 // ... of its size

SEND_SLIDE_TIME :: 0.32 // a window sent to another workspace sliding off its screen (s)

// Called by the compositor just before a window's surface or toplevel is destroyed (while
// its textures still exist): keep its picture so it can shrink and fade away.
scene_window_closing :: proc(w: Window) {
	ws, i := workspace_of(w)
	if ws == nil do return
	s := &ws.screen
	for g in s.ghosts do if g.window == w do return
	tile := &s.tiles[i]
	// Clients often unmap (attach no buffer) before destroying, so use what was on screen
	// last frame rather than asking the surface tree, which may already be empty.
	g := Ghost{window = w, rect = tile.anim, size = tile.last_size, focus = tile.focus}
	g.items = make([dynamic]Surface_Item)
	for it in tile.last_items {
		if texture_get(it.texture) == nil do continue
		texture_retain(it.texture)
		append(&g.items, it)
	}
	clear(&tile.last_items)
	if len(g.items) == 0 {
		delete(g.items)
		return
	}
	append(&s.ghosts, g)
}

@(private)
ghosts_update :: proc(s: ^Screen, dt: f32) {
	for i := len(s.ghosts) - 1; i >= 0; i -= 1 {
		g := &s.ghosts[i]
		g.t += dt / (g.time if g.time > 0 else CLOSE_TIME)
		if g.t >= 1 {
			for it in g.items do texture_release(it.texture)
			delete(g.items)
			ordered_remove(&s.ghosts, i)
		}
	}
}

tiling_shutdown :: proc() {
	for &ws in scene.workspaces {
		for g in ws.screen.ghosts {
			for it in g.items do texture_release(it.texture)
			delete(g.items)
		}
		delete(ws.screen.ghosts)
		for t in ws.screen.tiles {
			delete(t.last_items)
			texture_release(t.snap)
			texture_release(t.mix)
		}
		delete(ws.screen.tiles)
		delete(ws.screen.dwindle)
		delete(ws.screen.draws)
		texture_release(ws.screen.tube)
		mesh_destroy(&ws.screen.surface)
	}
}

ease_out_cubic :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1) - 1
	return t * t * t + 1
}

// ---------------------------------------------------------------------------- drawing

// How a window (or its ghost) is placed this frame: the desktop rect its picture fills.
// Moving or resizing, that is the tile's animated rect, and the picture the client last
// drew is stretched to it until the client draws one at the new size (Hyprland does the
// same); settled, the picture sits at its own size, pixel for pixel.
@(private = "file")
Placement :: struct {
	rect:    [4]f32, // x, y, w, h in desktop pixels
	pop:     f32,    // the open/close scale (1: none): corners and glow scale with it
	opacity: f32,
	exact:   bool,   // settled: pixel-exact, nearest sampling
}

// `r` scaled by `k` about its centre.
@(private = "file")
scale_rect :: proc(r: [4]f32, k: f32) -> [4]f32 {
	w, h := r[2] * k, r[3] * k
	return {r[0] + (r[2] - w) * 0.5, r[1] + (r[3] - h) * 0.5, w, h}
}

// Overshoots a little past 1 and settles back: the pop of a window opening.
@(private = "file")
ease_out_back :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1) - 1
	C :: 1.4
	return 1 + (C + 1) * t * t * t + C * t * t
}

@(private = "file")
Window_Pass :: struct {
	out: ^[dynamic]Draw, // the screen texture's draw list
	s:   ^Screen,
}

// Desktop-pixel rect -> the screen texture's clip space.
@(private = "file")
place_rect :: proc(p: ^Window_Pass, x, y, w, h: f32) -> Mat4 {
	return target_quad(desk_size(p.s), x, y, w, h)
}

// The rounded neon frame behind a window: gradient border, glow when focused, shadow.
@(private = "file")
draw_frame :: proc(p: ^Window_Pass, pl: Placement, focus: f32) {
	m := f32(FRAME_MARGIN)
	x, y, w, h := pl.rect[0], pl.rect[1], pl.rect[2], pl.rect[3]
	accent := srgb(UI_ACCENT)
	append(p.out, Draw {
		mesh = &scene.quad, model = place_rect(p, x - m, y - m, w + 2 * m, h + 2 * m), clip_space = true,
		color = {accent.r, accent.g, accent.b, 1}, uv_rect = {w, h, m, WINDOW_RADIUS * pl.pop},
		effect = .Window_Frame, opacity = pl.opacity, extra = {0.55, focus, 2},
	})
}

// Does workspace `wi`'s screen texture have to be redrawn this frame? Not if the screen is
// out of view (docked, eight of the nine). The one docked on or flown to, every frame; the
// others, small in the overview, at 30 frames a second, which is plenty at that size. And
// always at least once, so a screen has a picture when it comes into view.
@(private = "file")
tube_needed :: proc(ws: ^Workspace, wi: int, planes: ^[6]Vec4, now: u64) -> bool {
	s := &ws.screen
	if s.tube_ns == 0 || texture_get(s.tube) == nil do return true
	if s.surface_dims.x > 0 {
		d := screen_surface_draw(ws, wi)
		if !draw_visible(&d, planes) do return false
	}
	if wi == scene.current do return true
	return now - s.tube_ns >= 33_000_000
}

// The window's surfaces are on screen this frame (their clients get frame callbacks).
@(private = "file")
mark_shown :: proc(p: ^Window_Pass, items: []Surface_Item) {
	for it in items {
		if it.surface == nil do continue
		s := (^Surface)(it.surface)
		s.on_screen_seq = scene.build_seq
		if !p.s.tube_skip do s.shown_seq = scene.build_seq
	}
}

@(private = "file")
draw_items :: proc(p: ^Window_Pass, pl: Placement, items: []Surface_Item, size: [2]i32) {
	mark_shown(p, items)
	// window pixels -> desktop pixels: the picture stretched over the placement's rect
	sx := pl.rect[2] / max(f32(size.x), 1)
	sy := pl.rect[3] / max(f32(size.y), 1)
	// the screen mesh is the tube: a CRT workspace's windows go in flat
	effect := Effect.Screen
	for it in items {
		x := pl.rect[0] + it.rect.x * sx
		y := pl.rect[1] + it.rect.y * sy
		round := it.layer == 0 // popups keep their own shape
		append(p.out, Draw {
			mesh = &scene.quad, model = place_rect(p, x, y, it.rect.z * sx, it.rect.w * sy), clip_space = true,
			uv_rect = it.uv, texture = it.texture, effect = effect,
			color = {it.rect.x, it.rect.y, it.rect.z, it.rect.w},
			sampler = .Nearest if pl.exact && effect == .Screen else .Linear,
			opacity = pl.opacity, extra = {1, f32(size.x) if round else 0, f32(size.y)},
		})
	}
}

// Every workspace's desktop, drawn into its screen texture (Screen.draws), one texel per
// desktop pixel: its wallpaper (booth), the layer-shell backgrounds (on the docked one),
// its windows, and the docked TV's on-screen display. The scene shows each texture on its
// workspace's screen mesh. New windows grow and fade in; closed ones leave a ghost that
// shrinks and fades out.
scene_build_windows :: proc() {
	docked := docked_workspace()
	scene.build_seq += 1
	view, proj := camera_view_proj()
	planes := frustum_planes(proj * view)
	now := time_ns()
	for &ws, wi in scene.workspaces {
		s := &ws.screen
		s.tube_skip = !tube_needed(&ws, wi, &planes, now)
		if !s.tube_skip do s.tube_ns = now
		clear(&s.draws)
		booth_paint_screen(&ws, wi, &s.draws)
		if wi == docked do draw_layers(&s.draws, .Background, .Bottom, s) // wallpapers, docks behind windows
		defer if wi == docked do osd_draw(&s.draws, s)
		if (len(s.tiles) == 0 && len(s.ghosts) == 0) || s.power < 0.02 do continue
		p := Window_Pass{out = &s.draws, s = s}
		for g in s.ghosts {
			// shrinking back the way it popped in, slowly at first, fading as it goes
			e := g.t * g.t * (3 - 2 * g.t)
			k := 1 - (1 - POP_FROM) * e
			base := [4]f32{g.rect[0], g.rect[1], f32(g.size.x), f32(g.size.y)} // its last picture, at its own size
			pl := Placement{rect = scale_rect(base, k), pop = k, opacity = 1 - e}
			if g.slide != {} {
				// sliding off the screen's edge, speeding up as it goes
				c := g.t * g.t * g.t
				pl = Placement{rect = {g.rect[0] + g.slide.x * c, g.rect[1] + g.slide.y * c, base[2], base[3]}, pop = 1, opacity = 1 - max(g.t - 0.7, 0) / 0.3}
			}
			draw_frame(&p, pl, g.focus)
			draw_items(&p, pl, g.items[:], g.size)
			tiles_moving = true
		}
		// Per layer, all frames first, then all windows: a border's glow and shadow may only
		// show in the gaps, never on top of a neighbouring window of the same layer.
		order := draw_order(s)
		placements := make([]Placement, len(s.tiles), context.temp_allocator)
		sizes := make([][2]i32, len(s.tiles), context.temp_allocator)
		for ti in order {
			tile := &s.tiles[ti]
			if !window_is_mapped(tile.window) do continue
			size := window_size(tile.window)
			if size.x <= 0 || size.y <= 0 do continue
			settled_tile := tile.appear >= 1 && tile.anim == tile.rect && tile.vel == {}
			// the picture fills the animated rect while the tile moves or resizes, and for
			// a moment after a new size was asked for (until the client has drawn at it);
			// otherwise it sits at its own size
			fsize := [2]f32{f32(size.x), f32(size.y)}
			catching_up := size != tile.configured && tile.configured != {} && time_ns() - tile.configure_ns < 600_000_000
			r := tile.anim
			if tile.floating || tile_floats(s, tile) || (!catching_up && abs(tile.anim[2] - fsize.x) < 1 && abs(tile.anim[3] - fsize.y) < 1) || (settled_tile && !catching_up) {
				r = {tile.anim[0], tile.anim[1], fsize.x, fsize.y}
			}
			if settled_tile && !catching_up {
				o := tile_origin(tile)
				r = {o.x, o.y, fsize.x, fsize.y}
			}
			// opening: pops in from POP_FROM of its size with a soft overshoot, fading in
			k := POP_FROM + (1 - POP_FROM) * ease_out_back(tile.appear)
			pl := Placement {
				rect    = scale_rect(r, k),
				pop     = k,
				opacity = ease_out_cubic(min(tile.appear * 1.6, 1)),
				exact   = settled_tile && !catching_up,
			}
			if tile.appear < 1 do tiles_moving = true
			placements[ti], sizes[ti] = pl, size
		}
		for layer in 0 ..< 4 {
			for ti in order {
				tile := &s.tiles[ti]
				if sizes[ti] == {} || tile_layer(s, tile) != layer || tile.fullscreen do continue
				draw_frame(&p, placements[ti], tile.focus)
			}
			for ti in order {
				tile := &s.tiles[ti]
				if sizes[ti] == {} || tile_layer(s, tile) != layer do continue
				items := make([dynamic]Surface_Item, context.temp_allocator)
				window_items(tile.window, &items)
				clear(&tile.last_items)
				append(&tile.last_items, ..items[:])
				tile.last_size = sizes[ti]
				if resize_crossfade(&p, tile, placements[ti], items[:], sizes[ti]) {
					mark_shown(&p, items[:])
				} else {
					draw_items(&p, placements[ti], items[:], sizes[ti])
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------- capture

// Windows a recorder captures on their own (OBS, a browser sharing one window: wayland/
// comp_image_copy.odin). The booth only ever shows a window bent onto a lit CRT, so each
// is drawn again, alone and flat, one texel per pixel, into a picture of its own that is
// copied out at the end of the frame. Its surfaces count as shown, so the client keeps
// drawing at full rate even while its screen is out of view.
capture_tube_passes :: proc(out: ^[dynamic]Tube_Pass) {
	for t in capture_window_targets() {
		items := make([dynamic]Surface_Item, context.temp_allocator)
		window_items(t.window, &items)
		draws := make([dynamic]Draw, 0, len(items), context.temp_allocator)
		size := Vec2{f32(t.size.x), f32(t.size.y)}
		for it in items {
			if it.surface != nil {
				s := (^Surface)(it.surface)
				s.on_screen_seq, s.shown_seq = scene.build_seq, scene.build_seq
			}
			append(&draws, Draw {
				mesh = &scene.quad, model = target_quad(size, it.rect.x, it.rect.y, it.rect.z, it.rect.w), clip_space = true,
				uv_rect = it.uv, texture = it.texture, effect = .Screen, sampler = .Nearest,
				color = {it.rect.x, it.rect.y, it.rect.z, it.rect.w},
				opacity = 1, extra = {1, 0, 0}, // fully shown, square corners, no CRT look
			})
		}
		append(out, Tube_Pass{texture = t.texture, draws = draws[:]})
	}
}

// ---------------------------------------------------------------------------- resizing

// Passes to run first this frame: resizing windows' snapshots and cross-fades.
snapshot_passes: [dynamic]Tube_Pass

@(private = "file")
release_resize :: proc(tile: ^Tile) {
	texture_release(tile.snap)
	texture_release(tile.mix)
	tile.snap, tile.mix = {}, {}
}

// A window's items drawn flat into a picture `full` pixels big (its own size `size`,
// stretched), each with `opacity` and `blend`.
@(private = "file")
flat_draws :: proc(out: ^[dynamic]Draw, items: []Surface_Item, size: [2]i32, full: Vec2, opacity: f32, blend: Blend) {
	sx, sy := full.x / max(f32(size.x), 1), full.y / max(f32(size.y), 1)
	for it in items {
		append(out, Draw {
			mesh = &scene.quad, model = target_quad(full, it.rect.x * sx, it.rect.y * sy, it.rect.z * sx, it.rect.w * sy), clip_space = true,
			uv_rect = it.uv, texture = it.texture, effect = .Screen, sampler = .Linear if full != {f32(size.x), f32(size.y)} else .Nearest,
			color = {it.rect.x, it.rect.y, it.rect.z, it.rect.w},
			opacity = opacity, blend = blend, extra = {1, f32(size.x) if it.layer == 0 else 0, f32(size.y)},
		})
	}
}

// A window resizing is a cross-fade: its picture from before the resize (taken when the
// new size was sent) into the client's live one, both stretched over the rect as it
// springs from the old size to the new. At the start the old picture shows at its own
// size, at the end the new one does, so neither is stretched much while it shows.
// (Stretching the live picture alone looks wrong: a fast client already draws at the new
// size, and would be zoomed for most of the move.) The two are mixed exactly, in a
// picture of their own (Blend.Sum), so a translucent window does not darken half way.
// Returns true if it drew the window (the caller then does not).
@(private = "file")
resize_crossfade :: proc(p: ^Window_Pass, tile: ^Tile, pl: Placement, items: []Surface_Item, size: [2]i32) -> bool {
	if tile.snap_want {
		tile.snap_want = false
		release_resize(tile)
		tile.snap = tube_texture_create(u32(max(size.x, 1)), u32(max(size.y, 1)))
		tile.snap_from = tile.anim
		if texture_get(tile.snap) == nil do return false
		draws := make([dynamic]Draw, 0, len(items), context.temp_allocator)
		flat_draws(&draws, items, size, {f32(size.x), f32(size.y)}, 1, .Premultiplied)
		append(&snapshot_passes, Tube_Pass{texture = tile.snap, draws = draws[:]})
		return false // shown from the next frame
	}
	if texture_get(tile.snap) == nil do return false
	if tile.anim == tile.rect && tile.vel == {} {
		release_resize(tile)
		return false
	}
	// how much of the old picture is left: how far the size still has to go
	from, to, now := tile.snap_from, tile.rect, tile.anim
	span := max(abs(to[2] - from[2]), abs(to[3] - from[3]), 1)
	k := clamp(max(abs(to[2] - now[2]), abs(to[3] - now[3])) / span, 0, 1)
	k = k * k * (3 - 2 * k)
	// the mix, at the larger of the two sizes (made once per resize)
	sw, sh := texture_size(tile.snap)
	full := Vec2{max(f32(sw), to[2]), max(f32(sh), to[3])}
	if mw, mh := texture_size(tile.mix); texture_get(tile.mix) == nil || f32(mw) != full.x || f32(mh) != full.y {
		texture_release(tile.mix)
		tile.mix = tube_texture_create(u32(full.x), u32(full.y))
		if texture_get(tile.mix) == nil do return false
	}
	draws := make([dynamic]Draw, 0, len(items) + 1, context.temp_allocator)
	append(&draws, Draw {
		mesh = &scene.quad, model = target_quad(full, 0, 0, full.x, full.y), clip_space = true,
		uv_rect = {0, 0, 1, 1}, texture = tile.snap, effect = .Screen, sampler = .Linear,
		color = {0, 0, full.x, full.y}, opacity = k, blend = .Sum, extra = {1, 0, 0},
	})
	flat_draws(&draws, items, size, full, 1 - k, .Sum)
	append(&snapshot_passes, Tube_Pass{texture = tile.mix, draws = draws[:]})
	r := pl.rect
	append(p.out, Draw {
		mesh = &scene.quad, model = place_rect(p, r[0], r[1], r[2], r[3]), clip_space = true,
		uv_rect = {0, 0, 1, 1}, texture = tile.mix, effect = .Screen, sampler = .Linear,
		color = {0, 0, r[2], r[3]}, opacity = pl.opacity, extra = {1, 0, 0},
	})
	return true
}
