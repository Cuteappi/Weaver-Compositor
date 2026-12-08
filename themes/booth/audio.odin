// The booth's sound system: an SDL3 audio stream whose callback renders music on SDL's
// audio thread (music.odin), the radio's stations and static, two tape decks, a master
// soft limiter, and meters that the main thread reads to move the VU needles, the tape
// decks' level displays and the speaker cones.
//
// Threads: the main thread never touches the audio state. It sends small commands through
// a lock-free single-producer queue (`sound_push`); the audio thread drains it at the start
// of each callback and publishes its meters as atomics. Deck B can play the user's own
// files: a decoder thread runs `ffmpeg` and feeds raw PCM into a lock-free ring buffer that
// the audio thread mixes, so levels and volume stay ours.
//
// WC_AUDIO=0 disables sound. Scripted runs (--scripted-input, --exit-after) are silent
// unless WC_AUDIO=1, and then start with the radio off. WC_MUSIC names Deck B's folder
// (default ~/Music).
package booth

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "core:simd/x86"
import sdl "vendor:sdl3"


Audio_Source :: enum u8 {
	None,
	Radio,
	Deck_A,
	Deck_B,
}

// The volume knob's three positions (linear gain after the limiter).
VOLUMES := [3]f32{0.2, 0.45, 0.8}

Tape_Track :: struct {
	title: string,
	style: Music_Style,
	seed:  u32,
}

// The built-in tapes. Deck A: a night-drive mixtape; Deck B (when ~/Music is empty):
// arcade chiptune and deep ambient.
TAPE_A := [?]Tape_Track {
	{"NIGHT DRIVE", .Synthwave, 0x2D1F_0A11},
	{"RAIN ON GLASS", .Lofi, 0x51A7_0003},
	{"CHROME HORIZON", .Synthwave, 0x7C3E_9104},
	{"3AM NOODLE BAR", .Lofi, 0x0E55_A1D2},
	{"TOKYO MIDNIGHT", .Citypop, 0x4B1D_77C5},
	{"PALM SHADOWS", .Synthwave, 0x6611_2F06},
	{"SLEEPY TERMINAL", .Lofi, 0x3A90_C407},
}

TAPE_B := [?]Tape_Track {
	{"PIXEL RUNNER", .Chiptune, 0x8B17_0E01},
	{"DEEP NODE", .Ambient, 0x1D0E_6502},
	{"BOSS RUSH", .Chiptune, 0x90A1_C003},
	{"COOLANT LEAK", .Ambient, 0x0C0F_FEE4},
	{"HIGH SCORE", .Chiptune, 0x5C0E_B105},
}

Sound_Cmd_Kind :: enum u8 {
	Source,  // a = Audio_Source
	Station, // a = index into STATIONS, f > 0: tuned by hand (a burst of static)
	Volume,  // f = gain
	Next,    // a = deck
	Thump,   // a speaker was hit
	Click,   // a tape deck key
	Shot,    // the pistol
	Degauss, // a TV's MODE or DOT changed: the degaussing coil's thunk and hum
}

Sound_Cmd :: struct {
	kind: Sound_Cmd_Kind,
	a:    i32,
	f:    f32,
}

SOUND_CMDS :: 64
FEED_FRAMES :: 96000 // two seconds of the user's music buffered ahead

// Deck B's feed from ffmpeg: one producer (the decoder thread), one consumer (audio).
Music_Feed :: struct {
	files:  [dynamic]string,
	ring:   []f32,
	w, r:   u64, // frames written / read (atomic)
	want:   i32, // bumped by the main thread to skip a track (atomic)
	cur:    i32, // the file being decoded (atomic)
	flush:  u32, // bumped when a skip makes the buffered audio stale (atomic)
	quit:   bool,
	thread: ^thread.Thread,
	seen_flush: u32, // audio thread
	// the radio's feed: the station to stream (-1: none) and how it is going
	station: i32, // set by the main thread (atomic)
	state:   i32, // RADIO_* (atomic, from the feed thread)
}

RADIO_CONNECTING :: 0
RADIO_PLAYING    :: 1
RADIO_OFFLINE    :: 2

Sound_Meters :: struct {
	ms, low_ms, high_ms:  f32,
	lp1, lp2, hp_lp:      f32,
	band:                 [8]Svf,
	band_c:               [8]Svf_Coef,
	band_ms:              [8]f32,
	fast, slow:           f32,
	since_kick:           int,
	kicks:                u32,
}

Sound :: struct {
	enabled:     bool,
	stream:      ^sdl.AudioStream,
	cmds:        [SOUND_CMDS]Sound_Cmd,
	cmd_w, cmd_r: u32,

	// published by the audio thread (f32 bits)
	pub_level, pub_low, pub_high: u32,
	pub_bands:   [8]u32,
	pub_kicks:   u32,
	pub_track:   [2]i32,

	// audio thread state
	players:     [3]^Player, // the radio, tape A, tape B
	source:      Audio_Source,
	want:        Audio_Source,
	src_gain:    f32,
	radio_style: Music_Style,
	radio_seed:  u32,
	radio_gain:  f32,
	retune:      i32, // samples of static before the new station comes in
	restart:     bool,
	radio_live:  bool, // the radio player holds a song of the current station
	burst:       f32,
	static_f:    Svf,
	static_c:    Svf_Coef,
	whistle:     f32,
	volume, volume_target: f32,
	tape_track:  [2]int,
	tape_gap:    [2]i32,
	thump_t, click_t: f32,
	thump_ph:    f32,
	shot_t:      f32, // seconds into a gunshot (0 = none)
	shot_lp, shot_lp2: f32,
	shot_send_lp: f32, // the room send's low end (taken out: the thump must not ring on)
	shot_ph:     f32,
	shot_seed:   f32,            // this shot's variation (pitch of the casing, the slide)
	shot_mech:   [3]Svf,         // the slide's and the casing's metal resonances
	shot_mech_c: [3]Svf_Coef,
	verb:        Shot_Room,
	degauss_t:   f32, // seconds into a degauss (0 = none)
	lim_env, lim_gain: f32,
	dc:          [2][2]f32,
	meters:      Sound_Meters,
	rng:         Au_Rng,
	feed:        Music_Feed,
	radio_feed:  Music_Feed, // the radio's internet stream
	radio_index: int,        // audio thread: the station tuned
	mix:         [AU_BLOCK][2]f32,
}

sound: Sound

// What the main thread sees, smoothed for drawing.
Sound_View :: struct {
	level:     f32, // VU-style level of the music (before the volume knob, like a deck's meter)
	low, high: f32, // bass and treble meters
	bands:     [8]f32,
	punch:     f32, // 1 on a kick, decaying
	out:       f32, // how loud the speakers really are (after the volume knob)
	kicks:     u32,
}

sound_view: Sound_View

// ---------------------------------------------------------------------------- main thread

audio_init :: proc() {
	b := &booth
	mode := os.get_env("WC_AUDIO", context.temp_allocator)
	scripted := input_scripted() || slice.contains(os.args, "--exit-after")
	if mode == "0" || (scripted && mode != "1") {
		log.infof("audio: off (%s)", "WC_AUDIO=0" if mode == "0" else "scripted run; WC_AUDIO=1 enables it")
		return
	}
	if scripted do b.radio_on = false // a scripted check turns things on itself

	audio_retry = true
	audio_open()
}

// Logged in from the console, WC can start before the user's sound server (PipeWire) is
// ready to take a connection. Then it keeps trying, every few seconds, until it can.
@(private = "file")
audio_retry: bool
@(private = "file")
audio_retry_at: f32
@(private = "file")
audio_tries: int

@(private = "file")
audio_open :: proc() -> bool {
	audio_tries += 1
	if !sdl.InitSubSystem({.AUDIO}) {
		if audio_tries == 1 do log.errorf("audio: SDL audio unavailable: %s (retrying)", sdl.GetError())
		return false
	}
	sound_setup()
	sdl.SetHint(sdl.HINT_AUDIO_DEVICE_SAMPLE_FRAMES, "512")
	spec := sdl.AudioSpec{format = .F32, channels = 2, freq = AUDIO_RATE}
	sound.stream = sdl.OpenAudioDeviceStream(sdl.AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, sound_callback, nil)
	if sound.stream == nil {
		if audio_tries == 1 do log.errorf("audio: no playback device yet: %s (retrying every 3 s)", sdl.GetError())
		sound_teardown()
		sdl.QuitSubSystem({.AUDIO})
		return false
	}
	audio_retry = false
	music_apply()
	sdl.ResumeAudioStreamDevice(sound.stream)
	log.infof("audio: %s, deck B: %s%s", sdl.GetCurrentAudioDriver(), fmt_deck_b(), fmt.tprintf(" (after %d tries)", audio_tries) if audio_tries > 1 else "")
	return true
}

@(private = "file")
fmt_deck_b :: proc() -> string {
	if len(sound.feed.files) > 0 do return strings.concatenate({"your music (", music_dir(), ")"}, context.temp_allocator)
	return "built-in tape"
}

// Everything but the device: players, tapes, Deck B's files. (Tests render offline.)
sound_setup :: proc() {
	sound.rng = au_rng(u32(time_ns()))
	for &p in sound.players {
		p = new(Player)
		player_create(p)
	}
	player_start(sound.players[1], TAPE_A[0].style, TAPE_A[0].seed)
	player_start(sound.players[2], TAPE_B[0].style, TAPE_B[0].seed)
	sound.players[1].tape_on = true
	sound.players[2].tape_on = true
	sound.static_c = svf_coef(2200, 0.1)
	for f, i in ([8]f32{60, 150, 330, 700, 1500, 3200, 6500, 12000}) do sound.meters.band_c[i] = svf_coef(f, 0.55)
	sound.lim_gain = 1
	sound.volume = VOLUMES[booth.volume]
	sound.volume_target = sound.volume
	sound.cmd_w, sound.cmd_r = 0, 0
	sound.enabled = true
	music_scan()
	if len(sound.feed.files) > 0 {
		sound.feed.ring = make([]f32, FEED_FRAMES * 2)
		sound.feed.thread = thread.create(feed_thread)
		sound.feed.thread.init_context = context
		thread.start(sound.feed.thread)
	}
	sound.radio_feed.ring = make([]f32, FEED_FRAMES * 2)
	sound.radio_feed.station = -1
	sound.radio_feed.thread = thread.create(radio_feed_thread)
	sound.radio_feed.thread.init_context = context
	thread.start(sound.radio_feed.thread)
	sound_push({.Station, i32(booth.station), 0})
}

sound_teardown :: proc() {
	if sound.feed.thread != nil {
		sync.atomic_store_explicit(&sound.feed.quit, true, .Release)
		thread.join(sound.feed.thread)
		thread.destroy(sound.feed.thread)
	}
	if sound.radio_feed.thread != nil {
		sync.atomic_store_explicit(&sound.radio_feed.quit, true, .Release)
		thread.join(sound.radio_feed.thread)
		thread.destroy(sound.radio_feed.thread)
	}
	delete(sound.radio_feed.ring)
	delete(sound.feed.ring)
	for f in sound.feed.files do delete(f)
	delete(sound.feed.files)
	for &p in sound.players {
		if p == nil do continue
		player_destroy(p)
		free(p)
	}
	sound = {}
}

audio_shutdown :: proc() {
	if !sound.enabled do return
	if sound.stream != nil do sdl.DestroyAudioStream(sound.stream) // stops and joins the audio thread
	sound_teardown()
	sdl.QuitSubSystem({.AUDIO})
}

// Queues a command for the audio thread (dropped if the queue is full).
sound_push :: proc(cmd: Sound_Cmd) {
	if !sound.enabled do return
	w := sync.atomic_load_explicit(&sound.cmd_w, .Relaxed)
	r := sync.atomic_load_explicit(&sound.cmd_r, .Acquire)
	if w - r >= SOUND_CMDS do return
	sound.cmds[w % SOUND_CMDS] = cmd
	sync.atomic_store_explicit(&sound.cmd_w, w + 1, .Release)
}

// Tells the audio thread what the booth's controls now say: which source plays (one at a
// time, like a hi-fi selector), the station and the volume.
music_apply :: proc(tuned := false) {
	b := &booth
	src := Audio_Source.None
	if b.deck_playing[0] do src = .Deck_A
	else if b.deck_playing[1] do src = .Deck_B
	else if b.radio_on do src = .Radio
	if tuned do sound_push({.Station, i32(b.station), 1})
	// stream only while the radio is what plays
	sync.atomic_store_explicit(&sound.radio_feed.station, i32(b.station) if src == .Radio else -1, .Release)
	sound_push({.Volume, 0, VOLUMES[b.volume]})
	sound_push({.Source, i32(src), 0})
}

music_next :: proc(deck: int) {
	sound_push({.Click, 0, 0})
	if deck == 1 && len(sound.feed.files) > 0 {
		sync.atomic_add_explicit(&sound.feed.want, 1, .Release)
		return
	}
	sound_push({.Next, i32(deck), 0})
}

music_click :: proc() { sound_push({.Click, 0, 0}) }
music_thump :: proc() { sound_push({.Thump, 0, 0}) }
sound_shot :: proc() { sound_push({.Shot, 0, 0}) }
sound_degauss :: proc() { sound_push({.Degauss, 0, 0}) }

// The title on a deck's cassette label.
music_tape_label :: proc(deck: int) -> string {
	if deck == 1 && len(sound.feed.files) > 0 {
		i := int(sync.atomic_load_explicit(&sound.feed.cur, .Acquire)) %% len(sound.feed.files)
		name := sound.feed.files[i]
		if k := strings.last_index_byte(name, '/'); k >= 0 do name = name[k + 1:]
		if k := strings.last_index_byte(name, '.'); k > 0 do name = name[:k]
		if len(name) > 26 do name = name[:26]
		return strings.to_upper(name, context.temp_allocator)
	}
	tape := TAPE_A[:] if deck == 0 else TAPE_B[:]
	i := int(sync.atomic_load_explicit(&sound.pub_track[deck], .Acquire)) %% len(tape)
	return fmt.tprintf("%c%d  %s", 'A' + rune(deck), i + 1, tape[i].title)
}

@(private = "file")
load_f32 :: proc(p: ^u32) -> f32 { return transmute(f32)sync.atomic_load_explicit(p, .Relaxed) }

@(private = "file")
meter_db :: proc(rms, floor_db: f32) -> f32 {
	db := 20 * math.log10(max(rms, 1e-6))
	return clamp((db - floor_db) / -floor_db, 0, 1.08)
}

// Reads the audio thread's meters once a frame and smooths them like real needles.
audio_update :: proc(dt: f32) {
	v := &sound_view
	if audio_retry && !sound.enabled && scene.time >= audio_retry_at {
		audio_retry_at = scene.time + 3
		audio_open()
	}
	if !sound.enabled {
		v^ = {}
		return
	}
	rise := proc(cur, target, dt: f32) -> f32 {
		return damp(cur, target, 26 if target > cur else 7, dt)
	}
	v.level = rise(v.level, meter_db(load_f32(&sound.pub_level), -32), dt)
	v.low = rise(v.low, meter_db(load_f32(&sound.pub_low), -34), dt)
	v.high = rise(v.high, meter_db(load_f32(&sound.pub_high), -46), dt)
	for i in 0 ..< 8 do v.bands[i] = rise(v.bands[i], meter_db(load_f32(&sound.pub_bands[i]), -42), dt)
	kicks := sync.atomic_load_explicit(&sound.pub_kicks, .Relaxed)
	if kicks != v.kicks {
		v.kicks = kicks
		v.punch = 1
	}
	v.punch = max(v.punch - dt * 7, 0)
	v.out = v.level * (0.35 + 0.65 * f32(booth.volume) / 2)
}

// Eight analyzer bands for the tape decks' level displays, two per float.
audio_eq_data :: proc() -> [4]f32 {
	pack :: proc(a, b: f32) -> f32 { return math.floor(clamp(a, 0, 1) * 1023) * 1024 + math.floor(clamp(b, 0, 1) * 1023) }
	v := &sound_view
	return {pack(v.bands[0], v.bands[1]), pack(v.bands[2], v.bands[3]), pack(v.bands[4], v.bands[5]), pack(v.bands[6], v.bands[7])}
}

// ---------------------------------------------------------------------------- Deck B: your files

music_dir :: proc() -> string {
	if d := os.get_env("WC_MUSIC", context.temp_allocator); d != "" do return d
	return strings.concatenate({os.get_env("HOME", context.temp_allocator), "/Music"}, context.temp_allocator)
}

@(private = "file")
music_scan :: proc() {
	exts := []string{".mp3", ".flac", ".ogg", ".opus", ".wav", ".m4a", ".aac", ".wma", ".aiff"}
	walk :: proc(dir: string, depth: int, exts: []string) {
		if depth > 3 || len(sound.feed.files) >= 4000 do return
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do return
		for fi in infos {
			if strings.has_prefix(fi.name, ".") do continue
			if fi.type == .Directory {
				walk(fi.fullpath, depth + 1, exts)
				continue
			}
			lower := strings.to_lower(fi.name, context.temp_allocator)
			for e in exts {
				if strings.has_suffix(lower, e) {
					append(&sound.feed.files, strings.clone(fi.fullpath))
					break
				}
			}
		}
	}
	walk(music_dir(), 0, exts)
	slice.sort(sound.feed.files[:])
}

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	posix_spawn_file_actions_init    :: proc(fa: rawptr) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(fa: rawptr) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(fa: rawptr, fd, newfd: c.int) -> c.int ---
	posix_spawn_file_actions_addopen :: proc(fa: rawptr, fd: c.int, path: cstring, oflag: c.int, mode: c.uint) -> c.int ---
}

// Starts `ffmpeg` decoding a file to 48 kHz stereo float on a pipe; returns its read end.
@(private = "file")
ffmpeg_open :: proc(path: string) -> (fd: linux.Fd, pid: posix.pid_t) {
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC}) != .NONE do return -1, 0
	cpath: [4096]u8
	copy(cpath[:len(cpath) - 1], path)
	argv := []cstring{"ffmpeg", "-nostdin", "-v", "quiet", "-i", cstring(&cpath[0]), "-vn", "-f", "f32le", "-ac", "2", "-ar", "48000", "-", nil}
	if strings.has_prefix(path, "http") {
		// a stream: give up on a dead server quickly (the radio falls back to synthesis)
		argv = []cstring{"ffmpeg", "-nostdin", "-v", "quiet", "-rw_timeout", "8000000", "-i", cstring(&cpath[0]), "-vn", "-f", "f32le", "-ac", "2", "-ar", "48000", "-", nil}
	}
	fa: [256]u8 // posix_spawn_file_actions_t (80 bytes in glibc), with room to spare
	posix_spawn_file_actions_init(&fa)
	posix_spawn_file_actions_adddup2(&fa, c.int(fds[1]), 1)
	posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", 0, 0)
	posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", 1, 0)
	err := posix.posix_spawnp(&pid, "ffmpeg", &fa, nil, raw_data(argv), posix.environ)
	posix_spawn_file_actions_destroy(&fa)
	linux.close(fds[1])
	if err != .NONE {
		linux.close(fds[0])
		return -1, 0
	}
	child_track(pid) // the main loop collects it when it exits
	return fds[0], pid
}

// The decoder thread: keeps the ring full with the current file, moves to the next file
// at its end, and restarts on a skip. (Exited ffmpegs are reaped by the main loop.)
@(private = "file")
feed_thread :: proc(_: ^thread.Thread) {
	f := &sound.feed
	n := len(f.files)
	track := 0
	seen_want := sync.atomic_load_explicit(&f.want, .Acquire)
	fd: linux.Fd = -1
	pid: posix.pid_t
	bytes: [32768]u8
	have, file_frames := 0, 0
	stop :: proc(fd: ^linux.Fd, pid: ^posix.pid_t) {
		if pid^ > 0 do posix.kill(pid^, .SIGTERM)
		if fd^ >= 0 do linux.close(fd^)
		fd^, pid^ = -1, 0
	}
	cap_frames := u64(len(f.ring) / 2)
	failures := 0
	for !sync.atomic_load_explicit(&f.quit, .Acquire) {
		want := sync.atomic_load_explicit(&f.want, .Acquire)
		if want != seen_want {
			track += int(want - seen_want)
			seen_want = want
			stop(&fd, &pid)
			sync.atomic_add_explicit(&f.flush, 1, .Release)
		}
		if fd < 0 {
			if failures >= n {
				time.sleep(500 * time.Millisecond)
				failures = 0
			}
			fd, pid = ffmpeg_open(f.files[track %% n])
			have, file_frames = 0, 0
			sync.atomic_store_explicit(&f.cur, i32(track %% n), .Release)
			if fd < 0 {
				failures += 1
				track += 1
				continue
			}
		}
		w := sync.atomic_load_explicit(&f.w, .Relaxed)
		r := sync.atomic_load_explicit(&f.r, .Acquire)
		if cap_frames - (w - r) < 4096 {
			time.sleep(10 * time.Millisecond)
			continue
		}
		pfd := []linux.Poll_Fd{{fd = fd, events = {.IN}}}
		ready, _ := linux.poll(pfd, 50)
		if ready <= 0 do continue
		got, rerr := linux.read(fd, bytes[have:])
		if rerr == .EINTR do continue
		if rerr != .NONE || got <= 0 {
			// end of the file (or a broken one): on to the next
			if file_frames == 0 do failures += 1
			else do failures = 0
			stop(&fd, &pid)
			track += 1
			continue
		}
		have += got
		frames := have / 8
		samples := ([^]f32)(&bytes[0])
		for i in 0 ..< frames {
			slot := int((w + u64(i)) % cap_frames) * 2
			f.ring[slot] = samples[i * 2]
			f.ring[slot + 1] = samples[i * 2 + 1]
		}
		sync.atomic_store_explicit(&f.w, w + u64(frames), .Release)
		file_frames += frames
		rest := have - frames * 8
		copy(bytes[:rest], bytes[frames * 8:have])
		have = rest
	}
	stop(&fd, &pid)
}

// The radio's stream: decodes the tuned station (sound.radio_feed.station, -1 = off) with
// ffmpeg into its ring, reconnects when the stream drops, and reports RADIO_OFFLINE after
// a failed connection so the radio synthesizes instead (it retries every 20 s).
@(private = "file")
radio_feed_thread :: proc(_: ^thread.Thread) {
	f := &sound.radio_feed
	fd: linux.Fd = -1
	pid: posix.pid_t
	bytes: [32768]u8
	have := 0
	playing := -1   // the station being decoded
	retry_at: time.Tick
	opened_at: time.Tick
	got_audio := false
	stop :: proc(fd: ^linux.Fd, pid: ^posix.pid_t) {
		if pid^ > 0 do posix.kill(pid^, .SIGTERM)
		if fd^ >= 0 do linux.close(fd^)
		fd^, pid^ = -1, 0
	}
	cap_frames := u64(len(f.ring) / 2)
	for !sync.atomic_load_explicit(&f.quit, .Acquire) {
		want := int(sync.atomic_load_explicit(&f.station, .Acquire))
		if want != playing {
			stop(&fd, &pid)
			playing = want
			have = 0
			retry_at = {}
			sync.atomic_add_explicit(&f.flush, 1, .Release)
			sync.atomic_store_explicit(&f.state, RADIO_CONNECTING, .Release)
		}
		url := STATIONS[playing].url if playing >= 0 && playing < len(STATIONS) else ""
		if url == "" {
			time.sleep(100 * time.Millisecond)
			continue
		}
		if fd < 0 {
			if retry_at != {} && time.tick_since(retry_at) < 0 {
				time.sleep(200 * time.Millisecond)
				continue
			}
			fd, pid = ffmpeg_open(url)
			opened_at = time.tick_now()
			got_audio = false
			if fd < 0 {
				sync.atomic_store_explicit(&f.state, RADIO_OFFLINE, .Release)
				retry_at = time.tick_add(time.tick_now(), 20 * time.Second)
				continue
			}
		}
		w := sync.atomic_load_explicit(&f.w, .Relaxed)
		r := sync.atomic_load_explicit(&f.r, .Acquire)
		if cap_frames - (w - r) < 4096 {
			// a live stream runs at its own pace: keep about a second buffered, drop the rest
			sync.atomic_store_explicit(&f.r, w - cap_frames / 2, .Release)
		}
		pfd := []linux.Poll_Fd{{fd = fd, events = {.IN}}}
		ready, _ := linux.poll(pfd, 100)
		if ready <= 0 {
			if !got_audio && time.duration_seconds(time.tick_since(opened_at)) > 10 {
				stop(&fd, &pid) // no audio in 10 s: give up for now
				sync.atomic_store_explicit(&f.state, RADIO_OFFLINE, .Release)
				log.warnf("radio: %s did not answer; playing its own music instead", STATIONS[playing].name)
				retry_at = time.tick_add(time.tick_now(), 20 * time.Second)
			}
			continue
		}
		got, rerr := linux.read(fd, bytes[have:])
		if rerr == .EINTR do continue
		if rerr != .NONE || got <= 0 {
			// the stream ended or dropped: reconnect (soon if it had been playing)
			stop(&fd, &pid)
			sync.atomic_store_explicit(&f.state, RADIO_CONNECTING if got_audio else RADIO_OFFLINE, .Release)
			retry_at = time.tick_add(time.tick_now(), 2 * time.Second if got_audio else 20 * time.Second)
			continue
		}
		have += got
		frames := have / 8
		samples := ([^]f32)(&bytes[0])
		for i in 0 ..< frames {
			slot := int((w + u64(i)) % cap_frames) * 2
			f.ring[slot] = samples[i * 2]
			f.ring[slot + 1] = samples[i * 2 + 1]
		}
		sync.atomic_store_explicit(&f.w, w + u64(frames), .Release)
		if frames > 0 && !got_audio && w + u64(frames) - sync.atomic_load_explicit(&f.r, .Acquire) > 9600 {
			got_audio = true // a fifth of a second buffered: on air
			sync.atomic_store_explicit(&f.state, RADIO_PLAYING, .Release)
			log.infof("radio: %s is on air (%s)", STATIONS[playing].name, url)
		}
		rest := have - frames * 8
		copy(bytes[:rest], bytes[frames * 8:have])
		have = rest
	}
	stop(&fd, &pid)
}

// ---------------------------------------------------------------------------- audio thread

@(private = "file")
sound_callback :: proc "c" (userdata: rawptr, stream: ^sdl.AudioStream, additional_amount, total_amount: c.int) {
	context = runtime.default_context()
	frames := int(additional_amount) / 8
	buf: [16 * AU_BLOCK][2]f32
	for frames > 0 {
		n := min((frames + AU_BLOCK - 1) / AU_BLOCK * AU_BLOCK, len(buf))
		sound_render(buf[:n])
		sdl.PutAudioStreamData(stream, &buf, c.int(n * 8))
		frames -= n
	}
}

// Renders output (a multiple of AU_BLOCK frames). Runs on the audio thread, or in tests.
sound_render :: proc(out: [][2]f32) #no_bounds_check {
	// Flush denormals to zero: decaying filters and reverbs otherwise crawl through tiny
	// numbers the CPU handles a hundred times slower.
	csr := denormals_off()
	defer denormals_restore(csr)
	sound_commands()
	for b := 0; b + AU_BLOCK <= len(out); b += AU_BLOCK {
		block := out[b:b + AU_BLOCK]
		render_source(block)
		finish_block(block)
	}
	m := &sound.meters
	sync.atomic_store_explicit(&sound.pub_level, transmute(u32)math.sqrt(m.ms), .Relaxed)
	sync.atomic_store_explicit(&sound.pub_low, transmute(u32)math.sqrt(m.low_ms), .Relaxed)
	sync.atomic_store_explicit(&sound.pub_high, transmute(u32)math.sqrt(m.high_ms), .Relaxed)
	for i in 0 ..< 8 do sync.atomic_store_explicit(&sound.pub_bands[i], transmute(u32)math.sqrt(m.band_ms[i]), .Relaxed)
	sync.atomic_store_explicit(&sound.pub_kicks, m.kicks, .Relaxed)
}

@(enable_target_feature = "sse")
denormals_off :: proc() -> u32 {
	when ODIN_ARCH == .amd64 {
		csr := x86._mm_getcsr()
		x86._mm_setcsr(csr | 0x8040) // flush-to-zero and denormals-are-zero
		return csr
	} else {
		return 0
	}
}

@(enable_target_feature = "sse")
denormals_restore :: proc(csr: u32) {
	when ODIN_ARCH == .amd64 do x86._mm_setcsr(csr)
}

@(private = "file")
sound_commands :: proc() {
	r := sync.atomic_load_explicit(&sound.cmd_r, .Relaxed)
	w := sync.atomic_load_explicit(&sound.cmd_w, .Acquire)
	for ; r != w; r += 1 {
		cmd := sound.cmds[r % SOUND_CMDS]
		switch cmd.kind {
		case .Source:
			sound.want = Audio_Source(cmd.a)
		case .Station:
			sound.radio_index = clamp(int(cmd.a), 0, len(STATIONS) - 1)
			sound.radio_style = STATIONS[sound.radio_index].style
			sound.restart = true
			if cmd.f > 0 {
				sound.burst = 1
				sound.whistle = 0
				sound.retune = i32(AU_SR * 0.35)
			} else {
				sound.retune = 0
			}
		case .Volume:
			sound.volume_target = cmd.f
		case .Next:
			tape_next(int(cmd.a))
		case .Thump:
			sound.thump_t = 0.0001
			sound.thump_ph = 0
		case .Click:
			sound.click_t = 0.0001
		case .Shot:
			sound.shot_t = 0.0001
			sound.shot_lp, sound.shot_lp2, sound.shot_ph = 0, 0, 0
			sound.shot_seed = au_f(&sound.rng)
			sound.shot_mech_c = {svf_coef(2400 + 500 * sound.shot_seed, 0.93), svf_coef(4300 + 300 * sound.shot_seed, 0.95), svf_coef(6100 - 700 * sound.shot_seed, 0.96)}
		case .Degauss:
			sound.degauss_t = 0.0001
		}
	}
	sync.atomic_store_explicit(&sound.cmd_r, r, .Release)
}

@(private = "file")
tape_next :: proc(deck: int) {
	tape := TAPE_A[:] if deck == 0 else TAPE_B[:]
	sound.tape_track[deck] = (sound.tape_track[deck] + 1) % len(tape)
	t := tape[sound.tape_track[deck]]
	player_start(sound.players[1 + deck], t.style, t.seed)
	sound.tape_gap[deck] = 0
	sync.atomic_store_explicit(&sound.pub_track[deck], i32(sound.tape_track[deck]), .Release)
}

// A tape plays its track; at the end, a second of leader hiss, then the next track.
@(private = "file")
render_tape :: proc(deck: int, out: [][2]f32) {
	p := sound.players[1 + deck]
	if sound.tape_gap[deck] > 0 {
		for &o in out {
			h := au_bi(&sound.rng) * 0.002
			o = {h, h}
		}
		sound.tape_gap[deck] -= i32(len(out))
		if sound.tape_gap[deck] <= 0 do tape_next(deck)
		return
	}
	player_render(p, out)
	if p.finished do sound.tape_gap[deck] = i32(AUDIO_RATE * 6 / 5)
}

// Deck B with your files: the decoder's ring, or silence while it catches up.
@(private = "file")
render_feed :: proc(out: [][2]f32, f: ^Music_Feed, gain: f32 = 0.6) #no_bounds_check {
	flush := sync.atomic_load_explicit(&f.flush, .Acquire)
	w := sync.atomic_load_explicit(&f.w, .Acquire)
	r := sync.atomic_load_explicit(&f.r, .Relaxed)
	if flush != f.seen_flush {
		f.seen_flush = flush
		r = w
	}
	cap_frames := u64(len(f.ring) / 2)
	// (gain: mastered records are louder than our mixes)
	for &o in out {
		if r < w {
			slot := int(r % cap_frames) * 2
			o = {f.ring[slot] * gain, f.ring[slot + 1] * gain}
			r += 1
		} else {
			o = {}
		}
	}
	sync.atomic_store_explicit(&f.r, r, .Release)
}

// Radio static: band-passed noise with crackle; tuning adds a heterodyne whistle sweeping
// down as the dial passes the carrier.
@(private = "file")
static_sample :: proc(level: f32) -> f32 {
	n := au_bi(&sound.rng)
	_, bp, _ := svf(&sound.static_f, &sound.static_c, n)
	x := bp * 0.8 + n * 0.12
	if au_next(&sound.rng) % 3000 == 0 do x += au_bi(&sound.rng) * 0.8
	if sound.burst > 0 {
		f := 300 + 2600 * sound.burst * sound.burst
		sound.whistle = au_frac(sound.whistle + f / AU_SR)
		x += math.sin(AU_TAU * sound.whistle) * 0.12 * sound.burst
	}
	return x * level
}

@(private = "file")
render_source :: proc(out: [][2]f32) #no_bounds_check {
	for &o in sound.mix do o = {}
	mix := sound.mix[:len(out)]
	switch sound.source {
	case .None:
	case .Radio:
		if sound.retune > 0 do sound.retune -= i32(len(out))
		if sound.restart && sound.retune <= 0 && sound.radio_gain <= 0.001 {
			// the old station has faded out: the new one starts a fresh song
			sound.restart = false
			sound.radio_live = sound.radio_style != .Static
			if sound.radio_live {
				sound.radio_seed = au_next(&sound.rng)
				player_start(sound.players[0], sound.radio_style, sound.radio_seed)
			}
		}
		p := sound.players[0]
		// a station with a stream plays it; while it connects there is static; offline
		// (or a dead stream) it synthesizes its style instead
		streamed := STATIONS[sound.radio_index].url != ""
		state := sync.atomic_load_explicit(&sound.radio_feed.state, .Acquire)
		live_stream := streamed && state == RADIO_PLAYING
		connecting := streamed && state == RADIO_CONNECTING
		if live_stream {
			render_feed(mix, &sound.radio_feed, 0.55)
		} else if sound.radio_live && !connecting {
			player_render(p, mix)
			// the station plays on: a new song when one ends
			if p.finished do player_start(p, sound.radio_style, au_next(&sound.rng))
		}
		target := f32(1) if (sound.radio_live || live_stream) && !sound.restart else 0
		for &o in mix {
			sound.radio_gain += clamp(target - sound.radio_gain, -1 / (AU_SR * 0.01), 1 / (AU_SR * 0.08))
			level: f32 = 0.32 if (sound.radio_style == .Static || connecting) && !sound.restart else 0
			if connecting do level = 0.12 // faint hiss while the stream comes in
			if sound.burst > 0 {
				level = max(level, 0.45 * sound.burst)
				sound.burst = max(sound.burst - 1 / (AU_SR * 0.45), 0)
			}
			st := static_sample(level) if level > 0 else 0
			o = {o[0] * sound.radio_gain + st, o[1] * sound.radio_gain + st}
		}
	case .Deck_A:
		render_tape(0, mix)
	case .Deck_B:
		if len(sound.feed.files) > 0 do render_feed(mix, &sound.feed)
		else do render_tape(1, mix)
	}
	copy(out, mix)
}

// Source crossfade, speaker thump, limiter, meters, volume, deck clicks, DC blocking.
@(private = "file")
finish_block :: proc(out: [][2]f32) #no_bounds_check {
	m := &sound.meters
	lim_rel := f32(0.99985) // ~140 ms
	dc_k := f32(0.9987)     // ~10 Hz
	k_rms := 1 - au_pole(0.06)
	k_band := 1 - au_pole(0.05)
	lp_k := au_pole_hz(140)
	hi_k := au_pole_hz(3500)
	for &o in out {
		// one source at a time: fade the old one out before the new one comes in
		if sound.source != sound.want {
			sound.src_gain -= 1 / (AU_SR * 0.012)
			if sound.src_gain <= 0 {
				sound.src_gain = 0
				sound.source = sound.want
			}
		} else {
			sound.src_gain = min(sound.src_gain + 1 / (AU_SR * 0.02), 1)
		}
		l, r := o[0] * sound.src_gain, o[1] * sound.src_gain

		// a gunshot: a sharp crack of noise, a low body thump under it, and a short tail
		// bouncing off the alley walls
		if sound.shot_t > 0 || sound.verb.energy > 1e-5 {
			// the dry shot (mono) and what of it goes to the room
			x, wet_in := shot_sample(sound.shot_t)
			if sound.shot_t > 0 {
				sound.shot_t += 1 / AU_SR
				if sound.shot_t > 1.2 do sound.shot_t = 0
			}
			wl, wr := shot_room(wet_in)
			l += x + wl
			r += x + wr
		}
		if sound.degauss_t > 0 {
			// the relay's clack, then the coil's mains hum (100 Hz and its overtones, buzzy)
			// swelling and dying away as the thermistor heats up
			t := sound.degauss_t
			clack := au_bi(&sound.rng) * math.exp(-t / 0.006) * 0.16
			hum := math.sin(AU_TAU * 100 * t) + 0.5 * math.sin(AU_TAU * 200 * t) + 0.3 * math.sin(AU_TAU * 300 * t) + 0.15 * math.sin(AU_TAU * 500 * t)
			env := min(t / 0.03, 1) * math.exp(-t / 0.22) * 0.09
			x := clack + hum * env
			l += x
			r += x
			sound.degauss_t += 1 / AU_SR
			if t > 1.2 do sound.degauss_t = 0
		}
		if sound.thump_t > 0 {
			t := sound.thump_t
			f := 42 + 90 * math.exp(-t / 0.03)
			sound.thump_ph = au_frac(sound.thump_ph + f / AU_SR)
			x := math.sin(AU_TAU * sound.thump_ph) * math.exp(-t / 0.18) * min(t / 0.002, 1) * 0.7
			l += x
			r += x
			sound.thump_t += 1 / AU_SR
			if t > 1.2 do sound.thump_t = 0
		}

		// soft limiter: instant attack on the peak envelope, slow release, then a soft
		// clip that can approach but never reach full scale
		peak := max(abs(l), abs(r))
		sound.lim_env = peak if peak > sound.lim_env else sound.lim_env * lim_rel
		target := f32(1) if sound.lim_env < 0.7 else 0.7 / sound.lim_env
		sound.lim_gain = target if target < sound.lim_gain else sound.lim_gain + (target - sound.lim_gain) * 0.0005
		l = soft_clip(l * sound.lim_gain)
		r = soft_clip(r * sound.lim_gain)

		// meters (before the volume knob)
		mono := (l + r) * 0.5
		m.ms += (mono * mono - m.ms) * k_rms
		m.lp1 = mono + (m.lp1 - mono) * lp_k
		m.lp2 = m.lp1 + (m.lp2 - m.lp1) * lp_k
		m.low_ms += (m.lp2 * m.lp2 - m.low_ms) * k_rms
		m.hp_lp = mono + (m.hp_lp - mono) * hi_k
		hi := mono - m.hp_lp
		m.high_ms += (hi * hi - m.high_ms) * k_rms
		for i in 0 ..< 8 {
			_, bp, _ := svf(&m.band[i], &m.band_c[i], mono)
			m.band_ms[i] += (bp * bp - m.band_ms[i]) * k_band
		}
		// kick detector: the bass envelope jumping well above its recent average
		al := abs(m.lp2)
		m.fast = al if al > m.fast else m.fast * 0.9995
		m.slow += (m.fast - m.slow) * 0.00008
		m.since_kick += 1
		if m.fast > m.slow * 1.6 && m.fast > 0.04 && m.since_kick > AUDIO_RATE * 3 / 20 {
			m.kicks += 1
			m.since_kick = 0
		}

		sound.volume += (sound.volume_target - sound.volume) * 0.0005
		l *= sound.volume
		r *= sound.volume

		if sound.click_t > 0 {
			t := sound.click_t
			x := (au_bi(&sound.rng) * math.exp(-t / 0.004) * 0.1 + math.sin(AU_TAU * 1150 * t) * math.exp(-t / 0.01) * 0.05) * (0.3 + sound.volume)
			l += x
			r += x
			sound.click_t += 1 / AU_SR
			if t > 0.08 do sound.click_t = 0
		}

		// DC blocker
		for ch in 0 ..< 2 {
			x := l if ch == 0 else r
			y := x - sound.dc[ch][0] + dc_k * sound.dc[ch][1]
			sound.dc[ch] = {x, y}
			if ch == 0 do l = y
			else do r = y
		}
		o = {clamp(l, -1, 1), clamp(r, -1, 1)}
	}
}

// Linear up to 0.9, then a tanh shoulder up to 0.98.
@(private = "file")
soft_clip :: #force_inline proc(x: f32) -> f32 {
	a := abs(x)
	if a <= 0.9 do return x
	y := 0.9 + 0.08 * au_soft((a - 0.9) / 0.08)
	return y if x > 0 else -y
}

// ---------------------------------------------------------------------------- the pistol

// The booth's acoustics for the gunshot: a Schroeder reverb (four damped comb filters
// into two allpasses, per side, the right's delays a little longer so the tail is wide),
// and the slap of the street's far wall a sixth of a second later.
Shot_Room :: struct {
	comb:    [2][4][2400]f32,
	comb_i:  [2][4]int,
	comb_lp: [2][4]f32,
	ap:      [2][2][800]f32,
	ap_i:    [2][2]int,
	slap:    [8192]f32,
	slap_i:  int,
	slap_lp: f32,
	energy:  f32, // a running level of the tail, to stop working when it has died away
}

@(private = "file")
COMB_LEN := [4]int{1617, 1760, 1902, 2038} // 34-42 ms at 48 kHz
@(private = "file")
AP_LEN := [2]int{556, 222}
@(private = "file")
SLAP_LEN :: 7700 // 160 ms

// One sample of the gunshot, `t` seconds in (0: none; the room still rings): the dry
// sound, and what of it is sent to the room.
@(private = "file")
shot_sample :: proc(t: f32) -> (dry, send: f32) {
	if t <= 0 do return 0, 0
	n := au_bi(&sound.rng)
	// the crack: the muzzle blast's leading edge, a hard click and a few ms of hiss
	crack := n * math.exp(-t / 0.0022) * 1.3 + (1.0 if t < 0.00035 else 0)
	// the blast: noise through a two-pole lowpass that closes from bright to dull
	k := 0.9 * math.exp(-t / 0.018) + 0.035
	sound.shot_lp += (n - sound.shot_lp) * k
	sound.shot_lp2 += (sound.shot_lp - sound.shot_lp2) * k
	blast := sound.shot_lp2 * math.exp(-t / 0.05) * 2.2
	// the thump in the chest: a sine dropping from 170 to 52 Hz
	f := 52 + 118 * math.exp(-t / 0.011)
	sound.shot_ph = au_frac(sound.shot_ph + f / AU_SR)
	thump := math.sin(AU_TAU * sound.shot_ph) * math.exp(-t / 0.035) * 1.1 // a punch, not a note
	body := (crack + blast + thump) * min(t / 0.0002, 1)
	body = math.tanh(body * 1.6) * 0.95 // driven hard, the way a mic clips on a gunshot
	// the slide: back and home again, two short metal clacks ringing at the slide's pitch
	mech := f32(0)
	ex := f32(0)
	for hit, i in ([2]f32{0.055, 0.092}) {
		if t > hit {
			ht := t - hit
			ex += n * math.exp(-ht / 0.0025) * (1.0 if i == 0 else 0.75)
		}
	}
	_, bp0, _ := svf(&sound.shot_mech[0], &sound.shot_mech_c[0], ex)
	_, bp1, _ := svf(&sound.shot_mech[1], &sound.shot_mech_c[1], ex)
	mech += (bp0 * 0.5 + bp1 * 0.35) * 1.4
	// the spent casing: bounces on the counter, each sooner and softer than the last
	cx := f32(0)
	bounce := f32(0.36 + 0.06 * sound.shot_seed)
	gap := f32(0.11)
	amp := f32(1)
	for _ in 0 ..< 5 {
		if t > bounce && t < bounce + 0.003 do cx += n * amp
		bounce += gap
		gap *= 0.62
		amp *= 0.55
	}
	_, bp2, _ := svf(&sound.shot_mech[2], &sound.shot_mech_c[2], cx)
	casing := bp2 * 0.55
	dry = body * 0.95 + mech + casing
	// to the room: the blast's crack and body, not its thump (a small room does not hold
	// a 50 Hz note; with it the tail would boom on)
	s := (crack + blast) * 0.5 + mech * 0.25 + casing * 0.15
	sound.shot_send_lp += (s - sound.shot_send_lp) * 0.035 // ~270 Hz
	send = s - sound.shot_send_lp
	return
}

// The room: the reverb's two sides and the street's slap.
@(private = "file")
shot_room :: proc(x: f32) -> (l, r: f32) {
	v := &sound.verb
	// the slap off the far wall, dulled
	si := v.slap_i
	slap := v.slap[(si - SLAP_LEN + len(v.slap)) % len(v.slap)]
	v.slap[si] = x
	v.slap_i = (si + 1) % len(v.slap)
	v.slap_lp += (slap - v.slap_lp) * 0.18
	out: [2]f32
	for side in 0 ..< 2 {
		in_ := x * 0.22 + v.slap_lp * 0.08
		acc := f32(0)
		for c in 0 ..< 4 {
			n := COMB_LEN[c] + side * 23
			i := v.comb_i[side][c]
			y := v.comb[side][c][i]
			v.comb_lp[side][c] = y + (v.comb_lp[side][c] - y) * 0.32 // the room soaks up the highs
			v.comb[side][c][i] = in_ + v.comb_lp[side][c] * 0.80
			v.comb_i[side][c] = (i + 1) % n
			acc += y
		}
		y := acc * 0.25
		for a in 0 ..< 2 {
			n := AP_LEN[a] + side * 13
			i := v.ap_i[side][a]
			bufd := v.ap[side][a][i]
			o := -y * 0.5 + bufd
			v.ap[side][a][i] = y + bufd * 0.5
			v.ap_i[side][a] = (i + 1) % n
			y = o
		}
		out[side] = y * 0.9 + v.slap_lp * (0.22 if side == 0 else 0.16)
	}
	v.energy = v.energy * 0.9995 + (out[0] * out[0] + abs(x)) * 0.0005
	return out[0], out[1]
}
