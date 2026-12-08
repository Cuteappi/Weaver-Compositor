// Screenshots, with the same keys as the Hyprland/Caelestia setup:
//
//   Print                 the whole output
//   MOD+Shift+S           freeze the screen, then drag a region (Caelestia's screenshotFreeze)
//   MOD+Shift+Alt+S       drag a region of the live screen (also Shift+Print)
//
// While choosing a region: drag to select, a click without dragging takes the whole
// output, Escape or a right click cancels.
//
// Every shot is saved as a PNG in ~/Pictures/Screenshots (WC_SCREENSHOT_DIR, or
// CAELESTIA_SCREENSHOTS_DIR like Caelestia, override it) and put on the clipboard as
// image/png, so it pastes straight into a chat or an image editor.
//
// How: WC draws every pixel itself, so it does not need a screen-capture protocol (that
// is what grim uses on Hyprland). The renderer copies the next presented frame into a
// buffer (render.odin screenshot_capture) and hands the pixels to shot_captured. The
// selection overlay and the cursor are left out of that frame. PNG encoding takes a
// moment, so it runs on a worker thread; the finished file comes back to the main thread,
// which owns the clipboard (comp_data.odin data_set_compositor_selection).
package wc

import "wc:base"

import "core:c"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:thread"
import stbi "vendor:stb/image"
import sdl "vendor:sdl3"

Shot_State :: enum {
	Idle,
	Freezing,  // waiting for the frame to freeze
	Selecting, // dragging a region
	Capturing, // waiting for the frame to save
}

Shot_Result :: struct {
	path: string,
	png:  []u8, // nil when it failed
}

Shot :: struct {
	state:     Shot_State,
	frozen:    []u8, // the frozen frame (BGRA), when selecting on a frozen screen
	frozen_tx: Texture_Handle,
	frozen_sz: [2]u32,
	upload:    bool, // the frozen frame still has to go into frozen_tx (with the next frame)
	dragging:  bool,
	moved:     bool,
	a, b:      Vec2, // drag corners (output pixels)
	rect:      [4]i32, // what to keep of the captured frame: x, y, w, h (w = 0: all of it)

	lock:      sync.Mutex,
	done:      [dynamic]Shot_Result, // finished by workers, collected by shot_update
	threads:   [dynamic]^thread.Thread,
}

shot: Shot

shot_selecting :: proc() -> bool {
	return shot.state == .Selecting
}

// Key presses, before anything else sees them. True = handled.
shot_key :: proc(sc: sdl.Scancode, mods: sdl.Keymod) -> bool {
	shift := mods & sdl.KMOD_SHIFT != {}
	alt := mods & sdl.KMOD_ALT != {}
	if shot.state == .Selecting {
		if sc == .ESCAPE do shot_cancel()
		return true // the keyboard belongs to the selection until it ends
	}
	if shot.state != .Idle do return sc == .PRINTSCREEN
	#partial switch sc {
	case .PRINTSCREEN:
		if shift do shot_begin(freeze = false)
		else do shot_full()
		return true
	case .S:
		if !mod_held() || !shift do return false
		// MOD+Shift+Alt+S: live; MOD+Shift+S: frozen. (With MOD = Alt both are the same
		// keys, so that one freezes; Shift+Print is the live region there.)
		live := alt && input.mod != sdl.KMOD_ALT
		shot_begin(freeze = !live)
		return true
	}
	return false
}

// The whole output, right now.
shot_full :: proc() {
	shot.rect = {}
	shot.state = .Capturing
	screenshot_capture()
}

shot_begin :: proc(freeze: bool) {
	shot.dragging, shot.moved = false, false
	if freeze {
		shot.state = .Freezing
		screenshot_capture() // shot_captured keeps the frame and shows it while selecting
	} else {
		shot.state = .Selecting
	}
	seat_pointer_motion({}, {}) // clients lose the pointer while selecting
}

shot_cancel :: proc() {
	shot.state = .Idle
	shot.dragging = false
	shot_unfreeze()
}

@(private = "file")
shot_unfreeze :: proc() {
	delete(shot.frozen)
	shot.frozen = nil
	if shot.frozen_tx != {} do texture_release(shot.frozen_tx)
	shot.frozen_tx = {}
}

// Mouse buttons while selecting. True = handled (nothing else gets them).
shot_mouse_button :: proc(button: u8, down: bool, pos: Vec2) -> bool {
	if shot.state != .Selecting do return false
	switch {
	case button == sdl.BUTTON_RIGHT && down:
		shot_cancel()
	case button == sdl.BUTTON_LEFT && down:
		shot.dragging, shot.moved = true, false
		shot.a, shot.b = pos, pos
	case button == sdl.BUTTON_LEFT && !down && shot.dragging:
		shot.dragging = false
		shot.b = pos
		shot_select_done()
	}
	return true
}

shot_mouse_motion :: proc(pos: Vec2) -> bool {
	if shot.state != .Selecting do return false
	if shot.dragging {
		shot.b = pos
		if abs(shot.b.x - shot.a.x) > 3 || abs(shot.b.y - shot.a.y) > 3 do shot.moved = true
	}
	return true
}

// The selection in output pixels: x, y, w, h.
@(private = "file")
shot_selection :: proc() -> [4]f32 {
	x0, y0 := min(shot.a.x, shot.b.x), min(shot.a.y, shot.b.y)
	x1, y1 := max(shot.a.x, shot.b.x), max(shot.a.y, shot.b.y)
	return {x0, y0, x1 - x0, y1 - y0}
}

@(private = "file")
shot_select_done :: proc() {
	rect := [4]i32{}
	if shot.moved {
		s := shot_selection()
		rect = {i32(s.x), i32(s.y), max(i32(s.z), 1), max(i32(s.w), 1)}
	}
	shot.rect = rect
	if shot.frozen != nil {
		// the picture is already here: cut it out of the frozen frame
		shot.state = .Idle
		frozen := shot.frozen
		shot.frozen = nil
		shot_save(frozen, shot.frozen_sz.x, shot.frozen_sz.y)
		shot_unfreeze()
	} else {
		shot.state = .Capturing // the next frame, without the selection drawn on it
		screenshot_capture()
	}
}

// The renderer's copy of a presented frame (BGRA, top row first); takes ownership.
shot_captured :: proc(bgra: []u8, w, h: u32) {
	#partial switch shot.state {
	case .Freezing:
		shot.frozen = bgra
		shot.frozen_sz = {w, h}
		// (this frame's uploads have already gone to the GPU: the next frame takes it)
		shot.frozen_tx = texture_create(w, h, opaque = true)
		shot.upload = shot.frozen_tx != {}
		shot.state = .Selecting
	case .Capturing:
		shot.state = .Idle
		shot_save(bgra, w, h)
	case:
		delete(bgra)
	}
}

// Crops, converts to RGBA and encodes on a worker thread; takes ownership of `bgra`.
@(private = "file")
shot_save :: proc(bgra: []u8, w, h: u32) {
	// output pixels (what the mouse uses) -> frame pixels (they differ on a scaled output)
	sx := f32(w) / max(f32(scene.output.x), 1)
	sy := f32(h) / max(f32(scene.output.y), 1)
	x0, y0, cw, ch := i32(0), i32(0), i32(w), i32(h)
	if shot.rect.z > 0 {
		x0 = clamp(i32(f32(shot.rect.x) * sx), 0, i32(w) - 1)
		y0 = clamp(i32(f32(shot.rect.y) * sy), 0, i32(h) - 1)
		cw = clamp(i32(f32(shot.rect.z) * sx), 1, i32(w) - x0)
		ch = clamp(i32(f32(shot.rect.w) * sy), 1, i32(h) - y0)
	}
	rgba := make([]u8, cw * ch * 4)
	for y in 0 ..< ch {
		src := bgra[((y0 + y) * i32(w) + x0) * 4:]
		dst := rgba[y * cw * 4:]
		for x in 0 ..< cw * 4 / 4 {
			i := x * 4
			dst[i], dst[i + 1], dst[i + 2], dst[i + 3] = src[i + 2], src[i + 1], src[i], 255
		}
	}
	delete(bgra)

	dir := shot_dir()
	os.make_directory_all(dir)
	path, _ := filepath.join({dir, fmt.tprintf("%s.png", local_time_string("%Y%m%d%H%M%S"))}, context.allocator)

	Job :: struct {
		rgba: []u8,
		w, h: i32,
		path: string,
	}
	job := new(Job)
	job^ = {rgba, cw, ch, path}
	t := thread.create_and_start_with_poly_data(job, proc(job: ^Job) {
		png: [dynamic]u8
		write :: proc "c" (ctx: rawptr, data: rawptr, size: c.int) {
			context = base.g_context
			out := (^[dynamic]u8)(ctx)
			append(out, ..(cast([^]u8)data)[:size])
		}
		ok := stbi.write_png_to_func(write, &png, job.w, job.h, 4, raw_data(job.rgba), job.w * 4) != 0
		ok = ok && os.write_entire_file(job.path, png[:]) == nil
		if !ok {
			delete(png)
			png = nil
		}
		sync.guard(&shot.lock)
		append(&shot.done, Shot_Result{job.path, png[:] if ok else nil})
		delete(job.rgba)
		free(job)
	}, init_context = context)
	append(&shot.threads, t)
}

// Where shots go: WC_SCREENSHOT_DIR, CAELESTIA_SCREENSHOTS_DIR, or ~/Pictures/Screenshots.
@(private = "file")
shot_dir :: proc() -> string {
	if d := os.get_env("WC_SCREENSHOT_DIR", context.temp_allocator); d != "" do return d
	if d := os.get_env("CAELESTIA_SCREENSHOTS_DIR", context.temp_allocator); d != "" do return d
	pictures := os.get_env("XDG_PICTURES_DIR", context.temp_allocator)
	if pictures == "" do pictures = fmt.tprintf("%s/Pictures", os.get_env("HOME", context.temp_allocator))
	return fmt.tprintf("%s/Screenshots", pictures)
}

// Every frame: finished shots go on the clipboard, with a note on the TV.
shot_update :: proc() {
	if shot.upload && shot.frozen != nil {
		texture_upload(shot.frozen_tx, raw_data(shot.frozen), int(shot.frozen_sz.x) * 4, shot.frozen_sz.x, shot.frozen_sz.y)
	}
	shot.upload = false
	results: [dynamic]Shot_Result
	{
		sync.guard(&shot.lock)
		results = shot.done
		shot.done = {}
	}
	defer delete(results)
	for res in results {
		if res.png == nil {
			log.errorf("screenshot: could not write %s", res.path)
			script_toast(fmt.tprintf("Screenshot failed: %s", res.path), true)
		} else {
			log.infof("screenshot saved to %s and copied", res.path)
			data_set_compositor_selection("image/png", res.png) // the clipboard owns the bytes now
			script_toast(fmt.tprintf("Screenshot saved to %s and copied", filepath.base(res.path)), false)
		}
		delete(res.path)
	}
	for i := len(shot.threads) - 1; i >= 0; i -= 1 {
		if thread.is_done(shot.threads[i]) {
			thread.destroy(shot.threads[i])
			unordered_remove(&shot.threads, i)
		}
	}
}

// Lets running encodes finish (on quit).
shot_shutdown :: proc() {
	for t in shot.threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(shot.threads)
	shot_unfreeze()
}

// The selection overlay: the frozen frame (if any), the rest dimmed, the region outlined
// with its size. Nothing is drawn on the frame that is being captured.
shot_ui :: proc(W, H, s: f32) {
	if shot.state != .Selecting || screenshot_capturing() do return
	if shot.frozen_tx != {} {
		append(ui.out, Draw {
			mesh = &scene.quad, model = quad_model(0, 0, W, H), texture = shot.frozen_tx, effect = .UI_Image, opacity = 1,
		})
	}
	DIM :: [4]f32{0, 0, 0, 0.45}
	if !shot.dragging || !shot.moved {
		ui_rect(0, 0, W, H, DIM, 0)
		hint := "Drag to capture a region     click: whole screen     Esc: cancel"
		size := ui_measure("shot.hint", &ui.font_bold, hint, 15 * s)
		x, y := (W - size.x) * 0.5, 40 * s
		ui_glass(x - 18 * s, y - 10 * s, size.x + 36 * s, size.y + 20 * s, 10 * s)
		ui_text("shot.hint", &ui.font_bold, hint, 15 * s, x, y, UI_TEXT)
		return
	}
	r := shot_selection()
	ui_rect(0, 0, W, r.y, DIM, 0)                             // above
	ui_rect(0, r.y + r.w, W, H - r.y - r.w, DIM, 0)           // below
	ui_rect(0, r.y, r.x, r.w, DIM, 0)                         // left
	ui_rect(r.x + r.z, r.y, W - r.x - r.z, r.w, DIM, 0)       // right
	ui_rect(r.x, r.y, r.z, r.w, {0, 0, 0, 0}, 0, border = UI_ACCENT, border_w = 2)
	label := fmt.tprintf("%d × %d", int(r.z), int(r.w))
	size := ui_measure("shot.size", &ui.font_bold, label, 13 * s)
	lx := r.x
	ly := r.y - size.y - 10 * s if r.y > size.y + 14 * s else r.y + r.w + 8 * s
	ui_glass(lx, ly, size.x + 16 * s, size.y + 6 * s, 6 * s)
	ui_text("shot.size", &ui.font_bold, label, 13 * s, lx + 8 * s, ly + 3 * s, UI_ACCENT)
}
