// Deck B: playing your own music files (decoded by ffmpeg).
package booth

import "core:log"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sync"
import "core:sys/posix"
import "core:slice"
import "core:time"
import "core:c"
import "core:thread"

// ---------------------------------------------------------------------------- Deck B: your files

music_dir :: proc() -> string {
	if d := os.get_env("WC_MUSIC", context.temp_allocator); d != "" do return d
	return strings.concatenate({os.get_env("HOME", context.temp_allocator), "/Music"}, context.temp_allocator)
}

@(private)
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
@(private)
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
@(private)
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
