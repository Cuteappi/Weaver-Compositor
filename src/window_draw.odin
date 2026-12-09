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
OPEN_TIME     :: 0.26
CLOSE_TIME    :: 0.22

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
		for t in ws.screen.tiles do delete(t.last_items)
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

// How a window (or its ghost) is placed this frame: its rect scaled about its centre.
@(private = "file")
Placement :: struct {
	origin:  Vec2,  // window origin in output pixels
	scale:   f32,
	opacity: f32,
	exact:   bool,  // settled: pixel-exact, nearest sampling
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
draw_frame :: proc(p: ^Window_Pass, pl: Placement, size: [2]i32, focus: f32) {
	m := f32(FRAME_MARGIN)
	w, h := f32(size.x) * pl.scale, f32(size.y) * pl.scale
	cx := pl.origin.x + f32(size.x) * 0.5
	cy := pl.origin.y + f32(size.y) * 0.5
	x, y := cx - w * 0.5, cy - h * 0.5
	accent := srgb(UI_ACCENT)
	append(p.out, Draw {
		mesh = &scene.quad, model = place_rect(p, x - m, y - m, w + 2 * m, h + 2 * m), clip_space = true,
		color = {accent.r, accent.g, accent.b, 1}, uv_rect = {w, h, m, WINDOW_RADIUS * pl.scale},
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

@(private = "file")
draw_items :: proc(p: ^Window_Pass, pl: Placement, items: []Surface_Item, size: [2]i32) {
	for it in items {
		if it.surface == nil do continue
		s := (^Surface)(it.surface)
		s.on_screen_seq = scene.build_seq
		if !p.s.tube_skip do s.shown_seq = scene.build_seq
	}
	cx := pl.origin.x + f32(size.x) * 0.5
	cy := pl.origin.y + f32(size.y) * 0.5
	// the screen mesh is the tube: a CRT workspace's windows go in flat
	effect := Effect.Screen
	for it in items {
		x := cx + (pl.origin.x + it.rect.x - cx) * pl.scale
		y := cy + (pl.origin.y + it.rect.y - cy) * pl.scale
		round := it.layer == 0 // popups keep their own shape
		append(p.out, Draw {
			mesh = &scene.quad, model = place_rect(p, x, y, it.rect.z * pl.scale, it.rect.w * pl.scale), clip_space = true,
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
			k := 1 - ease_out_cubic(g.t)
			pl := Placement{origin = {g.rect[0], g.rect[1]}, scale = 0.9 + 0.1 * k, opacity = k}
			if g.slide != {} {
				// sliding off the screen's edge, speeding up as it goes
				e := g.t * g.t * g.t
				pl = Placement{origin = {g.rect[0] + g.slide.x * e, g.rect[1] + g.slide.y * e}, scale = 1, opacity = 1 - max(g.t - 0.7, 0) / 0.3}
			}
			draw_frame(&p, pl, g.size, g.focus)
			draw_items(&p, pl, g.items[:], g.size)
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
			e := ease_out_cubic(tile.appear)
			settled_tile := tile.appear >= 1 && abs(tile.anim[0] - tile.rect[0]) < 0.5 && abs(tile.anim[1] - tile.rect[1]) < 0.5
			pl := Placement {
				origin  = tile_origin(tile) if settled_tile else Vec2{tile.anim[0], tile.anim[1]},
				scale   = 0.9 + 0.1 * e,
				opacity = e,
				exact   = settled_tile,
			}
			if pl.exact do pl.scale = 1
			placements[ti], sizes[ti] = pl, size
		}
		for layer in 0 ..< 4 {
			for ti in order {
				tile := &s.tiles[ti]
				if sizes[ti] == {} || tile_layer(s, tile) != layer || tile.fullscreen do continue
				draw_frame(&p, placements[ti], sizes[ti], tile.focus)
			}
			for ti in order {
				tile := &s.tiles[ti]
				if sizes[ti] == {} || tile_layer(s, tile) != layer do continue
				items := make([dynamic]Surface_Item, context.temp_allocator)
				window_items(tile.window, &items)
				clear(&tile.last_items)
				append(&tile.last_items, ..items[:])
				tile.last_size = sizes[ti]
				draw_items(&p, placements[ti], items[:], sizes[ti])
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
