// Minimal libxkbcommon bindings: build a keymap to send to clients, and track modifier
// state so we can send wl_keyboard.modifiers.
package xkb

import "core:c"

foreign import libxkbcommon "system:xkbcommon"

Context :: struct {}
Keymap  :: struct {}
State   :: struct {}

Rule_Names :: struct {
	rules:   cstring,
	model:   cstring,
	layout:  cstring,
	variant: cstring,
	options: cstring,
}

KEYMAP_FORMAT_TEXT_V1 :: 1

Key_Direction :: enum c.int {
	Up   = 0,
	Down = 1,
}

// xkb_state_component
STATE_MODS_DEPRESSED  :: 1 << 0
STATE_MODS_LATCHED    :: 1 << 1
STATE_MODS_LOCKED     :: 1 << 2
STATE_LAYOUT_EFFECTIVE :: 1 << 7

@(default_calling_convention = "c", link_prefix = "xkb_")
foreign libxkbcommon {
	context_new              :: proc(flags: c.int) -> ^Context ---
	context_unref            :: proc(ctx: ^Context) ---
	keymap_new_from_names    :: proc(ctx: ^Context, names: ^Rule_Names, flags: c.int) -> ^Keymap ---
	keymap_get_as_string     :: proc(keymap: ^Keymap, format: c.int) -> cstring ---
	keymap_unref             :: proc(keymap: ^Keymap) ---
	state_new                :: proc(keymap: ^Keymap) -> ^State ---
	state_unref              :: proc(state: ^State) ---
	state_update_key         :: proc(state: ^State, key: u32, direction: Key_Direction) -> c.int ---
	state_serialize_mods     :: proc(state: ^State, components: c.int) -> u32 ---
	state_serialize_layout   :: proc(state: ^State, components: c.int) -> u32 ---
	// the keysyms a key makes at a shift level (level 0: unshifted)
	keymap_key_get_syms_by_level :: proc(keymap: ^Keymap, key: u32, layout: u32, level: u32, syms_out: ^[^]u32) -> c.int ---
	keysym_to_utf32          :: proc(keysym: u32) -> u32 ---
}
