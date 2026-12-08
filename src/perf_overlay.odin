// MOD+Shift+P: a small frame-rate readout in the top-right corner. Frames per second and the
// time between frames (what you feel), the GPU's own time for a frame (what it costs: under
// 6.9 ms there is room for 144 Hz, under 16.7 ms for 60), and the last couple of seconds of
// frame times as bars, green / amber / red against those two budgets.
package wc

import "core:fmt"

PERF_SAMPLES :: 120

@(private = "file")
Perf :: struct {
	on:      bool,
	ms:      [PERF_SAMPLES]f32, // frame intervals, newest at head - 1
	head:    int,
	count:   int,
	last_ns: u64,
	text_ns: u64, // the numbers change 4 times a second (each change re-renders the text)
	fps:     string,
	cpu_ms:  f32, // the CPU's work per frame, smoothed (perf_cpu)
	detail:  string,
}

@(private = "file")
perf: Perf

perf_toggle :: proc() {
	perf.on = !perf.on
	perf.count, perf.last_ns, perf.text_ns = 0, 0, 0
	gpu_profile_enable(perf.on)
}

perf_visible :: proc() -> bool { return perf.on }

// The CPU time a frame took (ns), its waits for the GPU and the display left out.
perf_cpu :: proc(ns: u64) {
	if !perf.on do return
	ms := f32(ns) / 1e6
	perf.cpu_ms = ms if perf.cpu_ms == 0 else perf.cpu_ms * 0.9 + ms * 0.1
}

// Called once per frame shown.
perf_frame :: proc() {
	if !perf.on do return
	now := time_ns()
	if perf.last_ns != 0 {
		perf.ms[perf.head] = f32(now - perf.last_ns) / 1e6
		perf.head = (perf.head + 1) % PERF_SAMPLES
		perf.count = min(perf.count + 1, PERF_SAMPLES)
	}
	perf.last_ns = now
}

@(private = "file")
budget_color :: proc(ms: f32) -> [4]f32 {
	switch {
	case ms <= 1000.0 / 144 + 0.3: return {0.35, 0.95, 0.55, 1}
	case ms <= 1000.0 / 60 + 0.3:  return {1.0, 0.75, 0.25, 1}
	}
	return {1.0, 0.35, 0.35, 1}
}

perf_draw :: proc(W, H, s: f32) {
	if !perf.on do return
	now := time_ns()
	// the average over the last half second of frames
	sum, n: f32
	for k in 0 ..< perf.count {
		v := perf.ms[(perf.head - 1 - k + PERF_SAMPLES) % PERF_SAMPLES]
		sum += v
		n += 1
		if sum >= 500 do break
	}
	avg := sum / max(n, 1)
	if now - perf.text_ns > 250_000_000 || perf.fps == "" {
		perf.text_ns = now
		delete(perf.fps)
		delete(perf.detail)
		gpu := gpu_frame_ms()
		perf.fps = fmt.aprintf("%d FPS", int(1000 / avg + 0.5)) if n > 0 else fmt.aprint("-- FPS")
		perf.detail = fmt.aprintf("%.1f ms  ·  CPU %.1f  ·  GPU %.1f", avg, perf.cpu_ms, gpu) if gpu > 0 else fmt.aprintf("%.1f ms  ·  CPU %.1f", avg, perf.cpu_ms)
	}

	pw, ph := 190 * s, 92 * s
	x, y := W - pw - 16 * s, 16 * s
	ui_glass(x, y, pw, ph, 10 * s)
	pad := 12 * s
	ui_text("perf.fps", &ui.font_mono_bold, perf.fps, 20 * s, x + pad, y + pad * 0.7, budget_color(avg))
	ui_text("perf.detail", &ui.font_mono, perf.detail, 11 * s, x + pad, y + pad * 0.7 + 25 * s, UI_TEXT_DIM)

	// the bars: one per frame, newest on the right, 33 ms full height
	gx, gy, gw, gh := x + pad, y + 52 * s, pw - 2 * pad, 28 * s
	ui_rect(gx, gy, gw, gh, {0, 0, 0, 0.25}, 3 * s)
	bars := min(perf.count, 60)
	bw := gw / 60
	for k in 0 ..< bars {
		v := perf.ms[(perf.head - 1 - k + PERF_SAMPLES) % PERF_SAMPLES]
		bh := min(v / 33.3, 1) * gh
		ui_rect(gx + gw - f32(k + 1) * bw, gy + gh - bh, max(bw - 1, 1), bh, budget_color(v), 0)
	}
	// the two budgets as hairlines: 144 Hz and 60 Hz
	for ms in ([]f32{1000.0 / 144, 1000.0 / 60}) {
		ly := gy + gh - ms / 33.3 * gh
		ui_rect(gx, ly, gw, max(1, s), {1, 1, 1, 0.18}, 0)
	}
}
