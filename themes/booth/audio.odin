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

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import sdl "vendor:sdl3"
import "core:math"
import "core:slice"
import "core:thread"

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
	Impact,  // a loose object struck something: a = material | (pan + 128) << 8, f = strength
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

