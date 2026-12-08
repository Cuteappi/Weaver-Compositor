// Bindings for the parts of libinput (and libudev, which its device discovery uses) that the
// VT backend needs: keyboards, pointers (mice, touchpads with libinput's acceleration,
// tapping and scrolling) and device hotplug.
package libinput

import "core:c"

foreign import libinput "system:input"
foreign import libudev "system:udev"

Libinput :: struct {}
Event :: struct {}
Event_Keyboard :: struct {}
Event_Pointer :: struct {}
Device :: struct {}
Udev :: struct {}
Udev_Monitor :: struct {}
Udev_Device :: struct {}

Interface :: struct {
	open_restricted:  proc "c" (path: cstring, flags: c.int, user_data: rawptr) -> c.int,
	close_restricted: proc "c" (fd: c.int, user_data: rawptr),
}

Event_Type :: enum c.int {
	None                     = 0,
	Device_Added             = 1,
	Device_Removed           = 2,
	Keyboard_Key             = 300,
	Pointer_Motion           = 400,
	Pointer_Motion_Absolute  = 401,
	Pointer_Button           = 402,
	Pointer_Axis             = 403, // deprecated: the three below replace it
	Pointer_Scroll_Wheel     = 404,
	Pointer_Scroll_Finger    = 405,
	Pointer_Scroll_Continuous = 406,
}

Pointer_Axis :: enum c.int {
	Scroll_Vertical   = 0,
	Scroll_Horizontal = 1,
}

Device_Capability :: enum c.int {
	Keyboard = 0,
	Pointer  = 1,
	Touch    = 2,
	Gesture  = 5,
	Switch   = 6,
}

CONFIG_DISABLED :: 0
CONFIG_ENABLED  :: 1

@(default_calling_convention = "c")
foreign libudev {
	udev_new   :: proc() -> ^Udev ---
	udev_unref :: proc(udev: ^Udev) -> ^Udev ---

	// a netlink monitor: the kernel's device events (the KMS backend watches "drm" for
	// monitors being plugged in and out)
	udev_monitor_new_from_netlink                   :: proc(udev: ^Udev, name: cstring) -> ^Udev_Monitor ---
	udev_monitor_filter_add_match_subsystem_devtype :: proc(m: ^Udev_Monitor, subsystem: cstring, devtype: cstring) -> c.int ---
	udev_monitor_enable_receiving                   :: proc(m: ^Udev_Monitor) -> c.int ---
	udev_monitor_get_fd                             :: proc(m: ^Udev_Monitor) -> c.int ---
	udev_monitor_receive_device                     :: proc(m: ^Udev_Monitor) -> ^Udev_Device ---
	udev_monitor_unref                              :: proc(m: ^Udev_Monitor) -> ^Udev_Monitor ---
	udev_device_get_sysname                         :: proc(d: ^Udev_Device) -> cstring ---
	udev_device_get_action                          :: proc(d: ^Udev_Device) -> cstring ---
	udev_device_unref                               :: proc(d: ^Udev_Device) -> ^Udev_Device ---
}

@(default_calling_convention = "c", link_prefix = "libinput_")
foreign libinput {
	udev_create_context :: proc(iface: ^Interface, user_data: rawptr, udev: ^Udev) -> ^Libinput ---
	udev_assign_seat    :: proc(li: ^Libinput, seat_id: cstring) -> c.int ---
	get_fd              :: proc(li: ^Libinput) -> c.int ---
	dispatch            :: proc(li: ^Libinput) -> c.int ---
	get_event           :: proc(li: ^Libinput) -> ^Event ---
	suspend             :: proc(li: ^Libinput) ---
	resume              :: proc(li: ^Libinput) -> c.int ---
	unref               :: proc(li: ^Libinput) -> ^Libinput ---

	event_get_type           :: proc(e: ^Event) -> Event_Type ---
	event_destroy            :: proc(e: ^Event) ---
	event_get_device         :: proc(e: ^Event) -> ^Device ---
	event_get_keyboard_event :: proc(e: ^Event) -> ^Event_Keyboard ---
	event_get_pointer_event  :: proc(e: ^Event) -> ^Event_Pointer ---

	event_keyboard_get_key       :: proc(e: ^Event_Keyboard) -> u32 ---
	event_keyboard_get_key_state :: proc(e: ^Event_Keyboard) -> c.int --- // 1 pressed

	event_pointer_get_dx                   :: proc(e: ^Event_Pointer) -> f64 ---
	event_pointer_get_dy                   :: proc(e: ^Event_Pointer) -> f64 ---
	event_pointer_get_absolute_x_transformed :: proc(e: ^Event_Pointer, width: u32) -> f64 ---
	event_pointer_get_absolute_y_transformed :: proc(e: ^Event_Pointer, height: u32) -> f64 ---
	event_pointer_get_button               :: proc(e: ^Event_Pointer) -> u32 ---
	event_pointer_get_button_state         :: proc(e: ^Event_Pointer) -> c.int --- // 1 pressed
	event_pointer_has_axis                 :: proc(e: ^Event_Pointer, axis: Pointer_Axis) -> c.int ---
	event_pointer_get_scroll_value         :: proc(e: ^Event_Pointer, axis: Pointer_Axis) -> f64 ---
	event_pointer_get_scroll_value_v120    :: proc(e: ^Event_Pointer, axis: Pointer_Axis) -> f64 ---

	device_get_name       :: proc(d: ^Device) -> cstring ---
	device_has_capability :: proc(d: ^Device, cap: Device_Capability) -> c.int ---

	device_config_tap_get_finger_count :: proc(d: ^Device) -> c.int ---
	device_config_tap_set_enabled      :: proc(d: ^Device, enable: c.int) -> c.int ---
	device_config_scroll_has_natural_scroll :: proc(d: ^Device) -> c.int ---
	device_config_scroll_set_natural_scroll_enabled :: proc(d: ^Device, enable: c.int) -> c.int ---
	device_config_accel_is_available   :: proc(d: ^Device) -> c.int ---
	device_config_accel_set_speed      :: proc(d: ^Device, speed: f64) -> c.int ---
	device_config_dwt_is_available     :: proc(d: ^Device) -> c.int ---
	device_config_dwt_set_enabled      :: proc(d: ^Device, enable: c.int) -> c.int ---
}
