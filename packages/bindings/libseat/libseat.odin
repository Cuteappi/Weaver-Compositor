// Bindings for libseat (seatd's client library): a seat session through logind, seatd
// or the builtin backend. It opens devices for us and tells us when our VT is switched
// away from (disable) or back to (enable).
package libseat

import "core:c"

foreign import libseat "system:seat"

Seat :: struct {}

Seat_Listener :: struct {
	enable_seat:  proc "c" (seat: ^Seat, userdata: rawptr),
	disable_seat: proc "c" (seat: ^Seat, userdata: rawptr),
}

Log_Level :: enum c.int {
	Silent = 0,
	Error  = 1,
	Info   = 2,
	Debug  = 3,
}

@(default_calling_convention = "c", link_prefix = "libseat_")
foreign libseat {
	open_seat      :: proc(listener: ^Seat_Listener, userdata: rawptr) -> ^Seat ---
	disable_seat   :: proc(seat: ^Seat) -> c.int ---
	close_seat     :: proc(seat: ^Seat) -> c.int ---
	open_device    :: proc(seat: ^Seat, path: cstring, fd: ^c.int) -> c.int ---
	close_device   :: proc(seat: ^Seat, device_id: c.int) -> c.int ---
	seat_name      :: proc(seat: ^Seat) -> cstring ---
	switch_session :: proc(seat: ^Seat, session: c.int) -> c.int ---
	get_fd         :: proc(seat: ^Seat) -> c.int ---
	dispatch       :: proc(seat: ^Seat, timeout: c.int) -> c.int ---
	set_log_level  :: proc(level: Log_Level) ---
}
