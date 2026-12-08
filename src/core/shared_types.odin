// Plain data WC and its theme both handle: the installed apps (the launcher), Bluetooth
// devices (the BT LINK unit), text alignment, and the UI's fonts.
package core

import "core:time"

App_Group :: enum {
	Favourites,
	Development,
	Internet,
	Graphics,
	Audio_Video,
	Games,
	Office,
	System,
	Settings,
	Utilities,
	Science,
	Other,
}

APP_GROUP_NAMES := [App_Group]string {
	.Favourites  = "FAVOURITES",
	.Development = "DEVELOPMENT",
	.Internet    = "INTERNET",
	.Graphics    = "GRAPHICS",
	.Audio_Video = "AUDIO & VIDEO",
	.Games       = "GAMES",
	.Office      = "OFFICE",
	.System      = "SYSTEM",
	.Settings    = "SETTINGS",
	.Utilities   = "UTILITIES",
	.Science     = "SCIENCE",
	.Other       = "OTHER",
}

App :: struct {
	id:       string, // desktop file id, e.g. "org.xfce.thunar.desktop"
	name:     string,
	exec:     string, // command line, field codes removed (we never pass files or URLs)
	icon:     string, // Icon= (a theme icon name or an absolute path)
	terminal: bool,   // run inside a terminal emulator
	group:    App_Group,
	cats:     string, // Categories=, for picking favourites
	keywords: string, // Keywords=, lower case, for the launcher's search
	program:  string, // the command's program name, lower case ("firefox"), for search
	wm_class: string, // StartupWMClass=, lower case: the app_id its windows report
}

APP_ICON_PX :: 128 // icon textures are this square size

Bt_Device :: struct {
	mac, name, icon:             string,
	paired, trusted, connected: bool,
}

Bt_Status :: enum {
	Starting,
	No_Tool,    // bluetoothctl is not installed
	No_Adapter, // no Bluetooth controller (or the service is not running)
	Off,        // the controller is powered off
	Ready,
}

Bt_Command_Kind :: enum {
	Link, // connect (pairing and trusting first when needed), or disconnect when connected
	Scan,
}

Bt_Snapshot :: struct {
	status:  Bt_Status,
	devices: []Bt_Device, // audio devices first, then connected, then paired
	busy:    string,      // "CONNECTING", "SCANNING", ... while the worker is at it
	failed:  string,      // the last command's failure, shown for a few seconds
	fail_at: time.Tick,
	gen:     int,         // bumps on every publish
}

Align :: enum {
	Left,
	Center,
	Right,
}

TV_FACE_Z :: 0.03 // the bezel's face and the bulbs standing out of it, in front of the screen's plane (m)

// The fonts WC loads at startup (ui.odin ui_init), lent to the theme.
Fonts :: struct {
	font_regular, font_medium, font_bold: Font,
	font_mono, font_mono_bold, font_cjk:  Font,
	font_panel: Font, // the legends printed on a TV's case (Michroma, assets/fonts)
	font_vfd:   Font, // the TVs' title strips: a dot-matrix vacuum fluorescent display (Doto)
}

// The parts of the theme's state WC reads and writes (the theme owns them).
Theme_Shared :: struct {
	hover:      int, // the prop under the pointer (-1: none)
	gun_recoil: f32, // the crosshair kicks with it
}

Physics_Shared :: struct {
	hover: int, // the loose object under the pointer (-1: none)
}
