// The scene as WC and its theme share it: the workspaces and their screens, the camera,
// the hotspots. WC owns the one Scene (scene.odin) and runs it; a theme reads it, places
// the screens and draws around them (through a pointer it is handed: core/theme.odin).
package core

import "core:math"

Window :: struct {
	index: u32,
	gen:   u32,
}

// One drawable piece of a window. Coordinates are in "window pixels": the origin is
// the toplevel's window-geometry origin.
Surface_Item :: struct {
	surface: rawptr, // the compositor's ^Surface (comp_xdg.odin item_surface)     // compositor-internal; used for hit testing
	origin:  [2]i32,       // surface origin in window pixels (unclipped)
	rect:    [4]f32,       // visible rect after clipping: x, y, w, h
	uv:      [4]f32,       // texture offset.xy, scale.zw
	texture: Texture_Handle,
	layer:   int,          // 0 = window, 1+ = popup depth
}

// The dwindle layout is a binary tree, as in Hyprland: each leaf is a window, each inner
// node splits its rect in two (side by side when it is wider than tall, else stacked). A
// new window splits the window that had focus (the one under the pointer), on the side of
// it the pointer is on.
Dwindle_Node :: struct {
	window:  Window, // a leaf's window ({} for a split)
	parent:  int,    // -1: the root
	child:   [2]int, // a split's two halves (-1 for a leaf)
	rect:    [4]f32, // where it was laid out last
	used:    bool,
}

Layout_Kind :: enum {
	Dwindle, // a split tree: each new window splits the focused one (Dwindle_Node)
	Master,  // one big window on the left, the rest stacked on the right
	Floating, // nothing is tiled: every window floats where you put it (MOD+drag)
}

LAYOUT_NAMES := [Layout_Kind]string{.Dwindle = "dwindle", .Master = "master", .Floating = "floating"}

Tile :: struct {
	window:     Window,
	rect:       [4]f32, // target rect in output pixels (x, y, w, h)
	anim:       [4]f32, // where it is drawn (springs towards rect: position and size)
	vel:        [4]f32, // ... and how fast that is moving (px/s)
	configure_ns: u64,  // when its size was last sent: its picture is stretched to `anim` until the client catches up
	snap:       Texture_Handle, // resizing: its picture from before, cross-faded into the new one (window_draw.odin)
	snap_from:  [4]f32,         // ... the rect it had then
	snap_want:  bool,           // take that picture this frame
	mix:        Texture_Handle, // ... and the cross-fade of the two, drawn each frame of it
	configured: [2]i32, // last size sent to the client
	fresh:      bool,   // just added: snap instead of sliding
	appear:     f32,    // 0..1 through the open animation
	focus:      f32,    // animated focus (border glow)
	last_items: [dynamic]Surface_Item, // what was drawn last frame (the close animation's picture)
	last_size:  [2]i32,
	// window states
	floating:   bool,
	maximized:  bool,  // covers the tiling area, above the tiles
	fullscreen: bool,  // covers the whole output, bar included
	float_rect: [4]f32,
	drag_offset: Vec2, // follows the pointer while being dragged onto another tile
	sent_state: [2]bool, // fullscreen, floating as last told to the client
	raised:     u64,     // when it was last focused: floating windows stack by it
	hold:       f32,     // seconds still to wait before it slides in (sent from another workspace)
	enter:      Vec2,    // where it slides in from: an offset off the screen's edge (px)
	natural:    bool,    // floating at the size the client picks: placed once it maps
	mapped:     bool,    // has shown a picture (its hints are re-read then: window_wants_float)
	prompt:     bool,    // a password / authentication prompt: keeps the keyboard while open
}

// A closed window's last picture, kept (textures retained) while it animates out.
Ghost :: struct {
	window: Window,
	items:  [dynamic]Surface_Item,
	rect:   [4]f32, // its tile when it closed
	size:   [2]i32,
	focus:  f32,
	t:      f32, // 0..1 through the close animation
	slide:  Vec2, // sent to another workspace: it slides this far (px) instead of shrinking
	time:   f32,  // the animation's length (0: CLOSE_TIME)
}

TUBE_BULGE    :: 0.12   // how far a TV's glass and phosphor bow out at the centre, per metre of screen height

// The phosphor runs on under the bezel (phosphor_scale, about 1.14), so the opening's edge
// crosses the dome inside its rim: at (1 / phosphor_scale)^2 of the way out, squared. The
// depths are measured there, where the picture meets the bezel.
DOME_OPEN_K2 :: 0.77

MAX_WORKSPACES :: 9

FOV_Y          :: 50.0 * math.RAD_PER_DEG

NEAR_PLANE     :: 0.05

MAX_DOT :: 8 // the biggest CRT pixel: 8 x 8 output pixels

// Something in the scene the pointer can hover and click: a workspace's TV, the radio
// clock. Its bounding sphere is what picking tests.
Hotspot :: struct {
	home:   Vec3, // where it sits (the editor moves it)
	pos:    Vec3, // where it is this frame
	radius: f32,  // world-space bounding radius
	veins:  f32,  // a TV's screen brightness (scriptable, wc.veins)
	pulse:  f32,  // 1 right after a click, decays to 0
	hover:  f32,
}

Screen :: struct {
	pos:         Vec3,
	rot:         Quat,
	normal:      Vec3, // faces the viewer
	up, right:   Vec3,
	tiles:       [dynamic]Tile, // windows on this workspace, tiled
	ghosts:      [dynamic]Ghost, // closed windows animating out
	focused:     int,
	layout:      Layout_Kind,
	ratio:       f32, // master width / first split
	dwindle:     [dynamic]Dwindle_Node, // the dwindle layout's split tree (screen_geometry.odin)
	dw_root:     int,    // its root, + 1 (0: empty)
	split_target: Window, // the window a new one splits (focused when it opened)
	appear:      f32,
	effect:      Effect,
	focus:       f32, // animated focus glow (0..1)
	height:      f32,     // world height (m) of the screen
	aspect:      f32,     // width / height of the screen
	style:       int,     // idle animation
	tint:        Vec3,    // idle light colour
	power:       f32,     // 1 = on; a CRT switched off collapses its picture to a dot
	dot:         int,     // CRT workspaces: output pixels per desktop pixel (1..MAX_DOT)
	glare:       f32,     // how much the glass reflects, 0..1 (the GLARE knob)
	plain:       f32,     // animated MODE: 0 = CRT, 1 = plain (eases after a switch)
	degauss:     f32,     // 1 just after a MODE or DOT change, fading to 0 (the tube's degauss)
	// the screen: a texture the desktop is drawn into, and the mesh that shows it
	tube:         Texture_Handle,
	tube_size:    [2]i32,
	draws:        [dynamic]Draw, // this frame's desktop, in the texture's clip space
	surface:      Mesh,
	surface_dims: Vec3, // width, height, bulge (m) the mesh was built with
	// Redrawing a texture costs a full desktop's worth of pixels, nine times over: only the
	// ones in view are redrawn, and the small far ones less often (tube_needed)
	tube_skip:    bool, // not redrawn this frame: it keeps the last picture
	tube_ns:      u64,  // when it was last redrawn
}

Workspace :: struct {
	name:   string,
	hotspot:   int,
	screen: Screen,
	offset: Vec3, // moved by the editor away from its procedural spot
}

Camera :: struct {
	eye, target, up: Vec3,
	flying:          bool,
	t, duration:     f32,
	from_eye, from_target, from_up: Vec3,
	to_eye, to_target, to_up: Vec3,
	p1, p2:          Vec3, // the eye's path: a cubic Bezier from_eye, p1, p2, to_eye
	q1:              Vec3, // the look-at point's: from_target, q1, to_target, to_target
	vel, tvel:       Vec3, // eye and look-at velocity (m/s), carried into a new flight
	carry:           bool, // this flight started moving (a retarget): no ease-in
	roll:            f32,
	orbit:           Vec2, // user yaw/pitch offset around the target (MOD + right drag)
	zoom:            f32,  // user distance multiplier (1 = default)
	free:            bool, // placed by a test action (--at T cam:...); left alone
}

// With WC_SWITCH=channel, going from one docked TV to another is a channel change on the
// same set instead of a flight: the picture collapses into a bright line, static, then the
// new channel rolls into place. The camera jumps to the new screen while the static
// covers it.
Channel_Flip :: struct {
	active:  bool,
	t:       f32, // seconds since it started
	to:      int,
	swapped: bool, // the camera is on the new screen
}

FLIP_COLLAPSE :: 0.13 // picture squeezes into a line

FLIP_STATIC   :: 0.11 // snow, the new channel's number on the OSD

FLIP_ROLL     :: 0.36 // the new picture rolls in and settles

FLIP_TIME     :: FLIP_COLLAPSE + FLIP_STATIC + FLIP_ROLL

Scene :: struct {
	build_seq:       u64, // counts scene_build_windows calls (comp_frame_done: which apps were shown)
	parallax:        Vec2, // overview: smoothed pointer position (-1..1)
	time:            f32,
	hotspots:           [dynamic]Hotspot,
	workspaces:      [dynamic]Workspace,
	current:         int, // -1 = overview
	camera:          Camera,

	quad, sky:       Mesh,

	clock_hotspot:      int,
	font:            Font,

	window_px:       [2]i32, // size windows are configured to
	output:          [2]i32,

	draws:           [dynamic]Draw,
	refl_draws:      [dynamic]Draw, // the mirrored scene for the planar reflection pass
	hover_hotspot:   int,
	next_lightning:  f32, // scene time of the next lightning strike (booth.odin; wc.lightning)
	clock_format:    string, // strftime format for the radio clock (scriptable)
	clock_offset:    Vec3,
	saved_offsets:   [][3]f32, // editor layout for workspaces created later
	mod_name:        string,
	flip:            Channel_Flip,
	osd_time:        f32, // when the on-screen display last appeared (channel, mode, pixel size)
	osd_text:        string,
}
