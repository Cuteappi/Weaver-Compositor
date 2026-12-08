// The seat session, through libseat (seatd's library, which talks to systemd-logind or
// seatd, whichever the system runs).
//
// Run from a text console (a VT), WC has to drive the hardware itself: be the DRM master
// of the GPU to set modes and flip buffers, and read the keyboard and mouse from
// /dev/input. A normal user may not open those devices, and only one program per VT may
// own them. The seat manager arbitrates: it opens the devices for us
// (libseat_open_device), makes us DRM master, and switches VTs. When the user switches
// away (Ctrl+Alt+F2), our seat is *disabled*: we stop touching the GPU and input
// (kms_pause, libinput_suspend) and acknowledge with libseat_disable_seat, so the next
// session can take them. Switching back *enables* it again. While we own the VT it stays in
// graphics mode with its keyboard off, so typed keys do not reach the shell underneath.
package platform

import "wc:base"

import "core:c"
import "core:log"
import "core:strings"
import "core:sys/linux"
import "packages:bindings/libseat"

Session :: struct {
	seat:    ^libseat.Seat,
	active:  bool,
	ok:      bool,
	devices: map[linux.Fd]c.int, // our fd -> libseat's device id (for closing)
}

session: Session

@(private = "file")
listener := libseat.Seat_Listener {
	enable_seat = proc "c" (seat: ^libseat.Seat, userdata: rawptr) {
		context = base.g_context
		was := session.active
		session.active = true
		if !was && session.ok {
			log.info("seat enabled: our VT is in the foreground")
			hooks.display_resume()
			input_drm_resume()
		}
	},
	disable_seat = proc "c" (seat: ^libseat.Seat, userdata: rawptr) {
		context = base.g_context
		session.active = false
		log.info("seat disabled: another VT is in the foreground")
		hooks.display_pause()
		input_drm_suspend()
		libseat.disable_seat(seat) // "done, the devices are yours"
	},
}

// Opens our seat and waits (up to 5 s) until it is enabled.
session_init :: proc() -> bool {
	libseat.set_log_level(.Error)
	session.seat = libseat.open_seat(&listener, nil)
	if session.seat == nil {
		log.error("libseat could not open a seat (run WC from a text console login; logind or seatd must be running)")
		return false
	}
	for i := 0; !session.active && i < 50; i += 1 {
		if libseat.dispatch(session.seat, 100) < 0 do break
	}
	if !session.active {
		log.error("the seat was not enabled (is another compositor running on this VT?)")
		libseat.close_seat(session.seat)
		session.seat = nil
		return false
	}
	session.ok = true
	log.infof("libseat: seat %s is ours", libseat.seat_name(session.seat))
	return true
}

session_shutdown :: proc() {
	if session.seat == nil do return
	for _, id in session.devices do libseat.close_device(session.seat, id)
	delete(session.devices)
	libseat.close_seat(session.seat)
	session = {}
}

// Opens a device node through the seat. Without a seat (root, or the video and input
// groups), plainly.
session_open_device :: proc(path: string, flags: linux.Open_Flags = {.RDWR, .CLOEXEC}) -> (linux.Fd, bool) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if !session.ok {
		fd, err := linux.open(cpath, flags)
		return fd, err == .NONE
	}
	fd: c.int = -1
	id := libseat.open_device(session.seat, cpath, &fd)
	if id < 0 || fd < 0 do return -1, false
	session.devices[linux.Fd(fd)] = id
	return linux.Fd(fd), true
}

session_close_device :: proc(fd: linux.Fd) {
	if id, ok := session.devices[fd]; ok {
		libseat.close_device(session.seat, id)
		delete_key(&session.devices, fd)
	}
	linux.close(fd)
}

// Ctrl+Alt+F<n>
session_switch_vt :: proc(vt: u32) {
	if !session.ok do return
	log.infof("switching to VT %d", vt)
	libseat.switch_session(session.seat, c.int(vt))
}

session_fd :: proc() -> linux.Fd {
	return linux.Fd(libseat.get_fd(session.seat)) if session.ok else -1
}

// Runs libseat's callbacks (enable/disable) for whatever it has received.
session_dispatch :: proc() {
	if session.ok do libseat.dispatch(session.seat, 0)
}
