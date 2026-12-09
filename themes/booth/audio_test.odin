// Renders the music offline and checks it by numbers (no device needed). Set
// WC_AUDIO_WAV=DIR to also write each render as a WAV file there to listen to, and
// WC_AUDIO_SECONDS to change how much of each is rendered.
package booth

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:testing"
import "core:sys/posix"
import "core:time"

@(private = "file")
write_wav :: proc(path: string, frames: [][2]f32) {
	data := make([]u8, 44 + len(frames) * 4)
	defer delete(data)
	put32 :: proc(b: []u8, at: int, v: u32) {
		b[at], b[at + 1], b[at + 2], b[at + 3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)
	}
	put16 :: proc(b: []u8, at: int, v: u16) {
		b[at], b[at + 1] = u8(v), u8(v >> 8)
	}
	copy(data[0:], "RIFF")
	put32(data, 4, u32(36 + len(frames) * 4))
	copy(data[8:], "WAVEfmt ")
	put32(data, 16, 16)
	put16(data, 20, 1) // PCM
	put16(data, 22, 2)
	put32(data, 24, AUDIO_RATE)
	put32(data, 28, AUDIO_RATE * 4)
	put16(data, 32, 4)
	put16(data, 34, 16)
	copy(data[36:], "data")
	put32(data, 40, u32(len(frames) * 4))
	for f, i in frames {
		for c in 0 ..< 2 {
			v := i16(clamp(f[c], -1, 1) * 32767)
			put16(data, 44 + i * 4 + c * 2, u16(v))
		}
	}
	_ = os.write_entire_file(path, data)
}

@(test)
test_music_renders_clean :: proc(t: ^testing.T) {
	test_host()
	seconds := 20
	if v, ok := strconv.parse_int(os.get_env("WC_AUDIO_SECONDS", context.temp_allocator)); ok do seconds = v
	wav_dir := os.get_env("WC_AUDIO_WAV", context.temp_allocator)
	os.set_env("WC_MUSIC", "/nonexistent")
	booth.volume = 2
	sound_setup()
	defer sound_teardown()
	sound_push({.Volume, 0, 1})

	Case :: struct {
		name:   string,
		source: Audio_Source,
		style:  Music_Style,
	}
	cases := []Case {
		{"synthwave", .Radio, .Synthwave},
		{"lofi", .Radio, .Lofi},
		{"chiptune", .Radio, .Chiptune},
		{"ambient", .Radio, .Ambient},
		{"citypop", .Radio, .Citypop},
		{"static", .Radio, .Static},
		{"tape-a", .Deck_A, .Static},
		{"tape-b", .Deck_B, .Static},
	}
	frames := make([][2]f32, seconds * AUDIO_RATE)
	defer delete(frames)
	for cs in cases {
		if cs.source == .Radio {
			// a station of this style; its stream counts as offline, so what plays is the
			// synthesized music this test is about
			idx := 0
			for st, k in STATIONS do if st.style == cs.style { idx = k; break }
			sound.radio_feed.state = RADIO_OFFLINE
			sound_push({.Station, i32(idx), 0})
		}
		sound_push({.Source, i32(cs.source), 0})
		start := time.tick_now()
		for i := 0; i < len(frames); i += 512 do sound_render(frames[i:min(i + 512, len(frames))])
		took := time.duration_seconds(time.tick_since(start))

		// skip the first half second (the source fading over)
		body := frames[AUDIO_RATE / 2:]
		peak, sum, sq: f64
		finite := true
		for f in body {
			for c in 0 ..< 2 {
				x := f64(f[c])
				if math.is_nan(x) || math.is_inf(x) do finite = false
				peak = max(peak, abs(x))
				sum += x
				sq += x * x
			}
		}
		n := f64(len(body) * 2)
		dc := sum / n
		rms_db := 10 * math.log10(sq / n + 1e-20)
		// loudness over time: the song form should show (quiet intro, louder choruses)
		windows: [16]f64
		wlen := len(body) / len(windows)
		for &w, k in windows {
			acc: f64
			for f in body[k * wlen:(k + 1) * wlen] do acc += f64(f[0] * f[0] + f[1] * f[1])
			w = 10 * math.log10(acc / f64(wlen * 2) + 1e-20)
		}
		fmt.printfln("%-9s peak %.3f  rms %6.1f dBFS  dc %+.5f  %.0fx realtime  windows %.0f", cs.name, peak, rms_db, dc, f64(seconds) / took, windows)
		testing.expectf(t, finite, "%s: NaN or infinity in the output", cs.name)
		testing.expectf(t, peak < 0.999, "%s: clipping (peak %.4f)", cs.name, peak)
		testing.expectf(t, abs(dc) < 0.002, "%s: DC offset %.5f", cs.name, dc)
		testing.expectf(t, rms_db > -30 && rms_db < -8, "%s: level %.1f dBFS outside -30..-8", cs.name, rms_db)
		testing.expectf(t, f64(seconds) / took > 1.5, "%s: renders only %.2fx realtime", cs.name, f64(seconds) / took)
		if wav_dir != "" do write_wav(fmt.tprintf("%s/%s.wav", wav_dir, cs.name), frames)
	}
	check_gunshot(t)
	check_impacts(t)
}

@(test)
test_songs_have_form :: proc(t: ^testing.T) {
	test_host()
	// Every style's song is a few minutes long, its sections line up with whole bars, and
	// its melodies stay in a singable range.
	for style in Music_Style {
		if style == .Static do continue
		for seed in 1 ..< 30 {
			s: Song
			song_make(&s, style, u32(seed) * 7919)
			total := s.starts[s.n_sections]
			minutes := f32(total) / 4 / s.bpm
			testing.expectf(t, minutes > 1.5 && minutes < 6, "%v seed %d: %.1f minutes", style, seed, minutes)
			for i in 0 ..< s.n_sections do testing.expect(t, s.starts[i] % 16 == 0, "section off the bar grid")
			for pair in s.melody {
				for ph in pair {
					for m in ph.notes do if m.pitch != 0 {
						testing.expectf(t, int(m.pitch) > s.lead_center - 14 && int(m.pitch) < s.lead_center + 14, "%v: melody note %d far from %d", style, m.pitch, s.lead_center)
					}
				}
			}
		}
	}
}

// The pistol: loud and sharp at once, no clipping, the room's tail dying away, and the
// room going quiet (the reverb stops working) a little after. Run from the music test: they
// share the one audio engine, so they must not run at the same time.
@(private = "file")
check_gunshot :: proc(t: ^testing.T) {
	sound_push({.Source, i32(Audio_Source.None), 0})
	silence := make([][2]f32, AUDIO_RATE) // the music fades out first
	defer delete(silence)
	for i := 0; i < len(silence); i += 512 do sound_render(silence[i:min(i + 512, len(silence))])
	sound_push({.Shot, 0, 0})
	frames := make([][2]f32, 3 * AUDIO_RATE)
	defer delete(frames)
	for i := 0; i < len(frames); i += 512 do sound_render(frames[i:min(i + 512, len(frames))])
	level :: proc(f: [][2]f32) -> f64 {
		acc: f64
		for x in f do acc += f64(x[0] * x[0] + x[1] * x[1])
		return 10 * math.log10(acc / f64(max(len(f), 1) * 2) + 1e-20)
	}
	peak: f32
	finite := true
	for f in frames do for c in 0 ..< 2 {
		if math.is_nan(f[c]) || math.is_inf(f[c]) do finite = false
		peak = max(peak, abs(f[c]))
	}
	ms :: AUDIO_RATE / 1000
	hit := level(frames[:20 * ms])
	tail := level(frames[400 * ms:800 * ms])
	late := level(frames[2500 * ms:])
	fmt.printfln("gunshot   peak %.3f  first 20 ms %.1f dBFS  0.4-0.8 s %.1f dBFS  after 2.5 s %.1f dBFS  room %.6f", peak, hit, tail, late, sound.verb.energy)
	testing.expect(t, finite, "gunshot: NaN or infinity")
	testing.expectf(t, peak < 0.999, "gunshot: clipping (peak %.4f)", peak)
	testing.expectf(t, hit > -12, "gunshot: the hit is only %.1f dBFS", hit)
	testing.expectf(t, tail < hit - 12 && tail > -60, "gunshot: tail %.1f dBFS (hit %.1f)", tail, hit)
	testing.expectf(t, late < -60, "gunshot: still %.1f dBFS after 2.5 s", late)
	if dir := os.get_env("WC_AUDIO_WAV", context.temp_allocator); dir != "" do write_wav(fmt.tprintf("%s/gunshot.wav", dir), frames)
}

// The loose objects striking things: each material soft, medium and hard, panned left to
// right. Loud enough to hear on a hard hit, never clipping, silent soon after.
@(private = "file")
check_impacts :: proc(t: ^testing.T) {
	frames := make([][2]f32, 16 * AUDIO_RATE)
	defer delete(frames)
	at := 0
	peak: [Impact_Material]f32
	for m in Impact_Material {
		for s, k in ([]f32{0.25, 0.6, 1}) {
			sound_push({.Impact, i32(m) | (i32(k * 100 - 100) + 128) << 8, s})
			n := AUDIO_RATE * 3 / 5
			for i := at; i < at + n; i += 512 do sound_render(frames[i:min(i + 512, at + n)])
			for f in frames[at:at + n] do peak[m] = max(peak[m], abs(f[0]), abs(f[1]))
			at += n
		}
	}
	for i := at; i < len(frames); i += 512 do sound_render(frames[i:min(i + 512, len(frames))])
	quiet: f32
	for f in frames[len(frames) - AUDIO_RATE / 2:] do quiet = max(quiet, abs(f[0]), abs(f[1]))
	fmt.printfln("impacts   peaks %v  last 0.5 s %.6f", peak, quiet)
	for m in Impact_Material {
		testing.expectf(t, peak[m] > 0.05 && peak[m] < 0.999, "impact %v: peak %.3f", m, peak[m])
	}
	testing.expectf(t, quiet < 1e-3, "impacts: still ringing (%.4f)", quiet)
	if dir := os.get_env("WC_AUDIO_WAV", context.temp_allocator); dir != "" do write_wav(fmt.tprintf("%s/impacts.wav", dir), frames)
}

// The theme tested on its own: the few WC services the audio code calls, standing in for
// the Host_API WC would hand it (host.odin).
@(private = "file")
test_scene: Scene

@(private = "file")
test_host :: proc() {
	scene = &test_scene
	time_ns = proc() -> u64 { return u64(time.tick_now()._nsec) }
	child_track = proc(pid: posix.pid_t) {}
}
