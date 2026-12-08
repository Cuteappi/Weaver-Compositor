// The neon terminal booth (default theme): a rusted, curved console of CRT monitors in a
// rainy alley. Every monitor is a workspace; flying to one frames its screen at exactly
// 1:1 so the window on it is pixel-perfect. Materials live in themes/booth/booth.slang and the
// modelling kit in model.odin.
//
// Layout coordinates are "arc" coordinates: x runs along the console's curve (m), y is
// height above the street, depth is distance in front of the back wall. `arc` turns them
// into a world position and orientation (+z local = towards the viewer).
//
// Static geometry is merged per material into a few big meshes with ambient occlusion
// baked into the vertices. Everything you can touch (knobs, buttons, drawers, the fan,
// lamps, tape decks...) is a separate part that moves; see the interaction section.
package booth

import "wc:core"

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import sdl "vendor:sdl3"
import stbi "vendor:stb/image"

BOOTH_R    :: 7.5  // radius of the console's curve; the centre of the curve is in front
BOOTH_FILL :: 0.86 // fraction of the output a monitor's window covers at 1:1
BOOTH_FOG  :: 0.042
RAIN_COUNT :: 420

Booth_Slot :: struct {
	name:      string,
	x, y:      f32, // screen centre (arc x, height)
	h, aspect: f32, // screen height (m), width / height
	depth:     f32, // screen plane, in front of the back wall
	style:     int, // idle animation, see monitor_fx in booth.slang
	tint:      Vec3, // the light the idle screen throws on the booth
	rest:      f32, // height of the surface the monitor stands on
}

// Workspace 1 is the big screen in the middle; the rest fill the wall around it.
BOOTH_SLOTS := [MAX_WORKSPACES]Booth_Slot {
	// Every TV's housing is a little wider on the left (tv_bar) for its thin control bar. The screens fill the wall:
	// MAIN is wider than 16:9 so docked (with its bar and top strip in view) it fills a
	// 16:9 output, and FEED and AUX run out to the speaker.
	{"MAIN",   0.38, 1.80, 0.58, 1.864, 0.42, 0, {1.00, 0.30, 0.65}, 1.35},
	{"TERM",  -1.25, 1.86, 0.40, 1.873, 0.40, 1, {0.30, 1.00, 0.85}, 1.35},
	{"FEED",   1.37, 1.99, 0.30, 1.878, 0.40, 2, {1.00, 0.35, 0.70}, 1.72},
	{"AUX",    1.37, 1.545, 0.18, 1.89, 0.40, 3, {0.40, 0.60, 1.00}, 1.35},
	{"CCTV",  -1.29, 2.62, 0.32, 1.876, 0.38, 4, {0.50, 1.00, 0.60}, 2.31},
	{"RADAR", -0.42, 2.63, 0.36, 1.874, 0.38, 5, {0.30, 1.00, 0.50}, 2.31},
	{"SIGNAL", 0.45, 2.62, 0.32, 1.876, 0.38, 6, {0.80, 0.70, 1.00}, 2.31},
	{"SYS",   -0.53, 2.03, 0.20, 1.885, 0.40, 7, {0.30, 0.80, 1.00}, 1.77},
	{"SCOPE",  1.26, 2.62, 0.30, 1.878, 0.38, 8, {0.30, 1.00, 0.50}, 2.31},
}

DECK_DOOR_X :: -0.07 // the cassette door's centre on a tape deck's face

BEZEL :: 0.05
CHIN  :: 0.045

PAINT_WALL    :: Vec3{0.060, 0.050, 0.064}
PAINT_CABINET :: Vec3{0.075, 0.064, 0.064}
PAINT_HOUSING :: Vec3{0.070, 0.064, 0.062}
PAINT_DEVICE  :: Vec3{0.085, 0.080, 0.088}
PAINT_RADIO   :: Vec3{0.20, 0.07, 0.05}
PAINT_DECK    :: Vec3{0.10, 0.10, 0.11}

WARM :: Vec3{1.0, 0.55, 0.22}

// Neon colour schemes, switched with the LIGHTS selector: (tube A, tube B).
PALETTES := [4][2]Vec3 {
	{{1.0, 0.10, 0.55}, {0.10, 0.85, 1.00}}, // magenta / cyan
	{{1.0, 0.12, 0.05}, {1.00, 0.55, 0.08}}, // red / amber
	{{0.55, 0.12, 1.0}, {0.15, 1.00, 0.40}}, // violet / green
	{{0.85, 0.88, 1.0}, {0.25, 0.45, 1.00}}, // cold white / blue
}

Station :: struct {
	name:  string,
	freq:  f32,
	style: Music_Style, // what it synthesizes (music.odin) when it has no stream or is offline
	url:   string,      // a real internet radio stream, played through ffmpeg (audio.odin)
}

// Real stations where there is one: SomaFM (listener-supported, no ads) and Psybr Lo-Fi.
// Offline, each falls back to its synthesized style.
STATIONS := [?]Station {
	{"NEON FM", 88.1, .Synthwave, "https://ice1.somafm.com/vaporwaves-128-mp3"},
	{"AME LO-FI", 91.7, .Lofi, "https://radio.psybrazil.com.br/lofi"}, // ame: rain
	{"FLUID BEATS", 94.3, .Lofi, "https://ice1.somafm.com/fluid-128-mp3"},
	{"GROOVE SALAD", 96.5, .Ambient, "https://ice1.somafm.com/groovesalad-128-mp3"},
	{"--STATIC--", 99.0, .Static, ""},
	{"ARCADE 8BIT", 101.3, .Chiptune, ""},
	{"TOKYO 1984", 104.5, .Citypop, "https://ice1.somafm.com/u80s-128-mp3"},
	{"DEEP NODE", 107.9, .Ambient, "https://ice1.somafm.com/deepspaceone-128-mp3"},
}

// Material key: everything with the same key is merged into one static mesh.
Mat_Key :: struct {
	effect: Effect,
	kind:   f32, // Metal: 0 paint, 1 steel, 2 rubber, 3 paper, 4 chrome, 5 gloss plastic, 6 glass, 7 concrete
	color:  [3]f32,
	detail: bool, // small parts: left out of the (low resolution) reflection
}

K_STEEL    :: Mat_Key{effect = .Metal, kind = 1, color = {0.06, 0.06, 0.065}}
K_RUBBER   :: Mat_Key{effect = .Metal, kind = 2, color = {0.018, 0.018, 0.02}}
K_CHROME   :: Mat_Key{effect = .Metal, kind = 4, color = {0.50, 0.48, 0.46}}
K_DARKMET  :: Mat_Key{effect = .Metal, kind = 4, color = {0.12, 0.11, 0.11}}
K_BLACK    :: Mat_Key{effect = .Metal, kind = 5, color = {0.014, 0.014, 0.016}}
K_GLASS    :: Mat_Key{effect = .Metal, kind = 6, color = {0.6, 0.7, 0.8}}
K_BRASS    :: Mat_Key{effect = .Metal, kind = 4, color = {0.62, 0.44, 0.18}}
K_CONCRETE :: Mat_Key{effect = .Metal, kind = 7, color = {0.085, 0.08, 0.085}}

paint :: proc(c: Vec3) -> Mat_Key { return {effect = .Metal, kind = 0, color = c} }

Part :: struct {
	mesh: Mesh,
	key:  Mat_Key,
}

// A movable model: one mesh per material, in its own local space.
Model :: struct {
	parts: [dynamic]Part,
}

Light_Group :: enum {
	None,
	Lamp_L,
	Lamp_R,
	Fan,
}

Light :: struct {
	a, b:     Vec3,
	range:    f32,
	color:    Vec3,  // fixed colour, or for palette lights only .r = strength
	flicker:  f32,   // 0 = steady, otherwise the seed of a neon stutter
	role:     int,   // -1 fixed colour, 0/1 = palette tube A/B
	group:    Light_Group,
}

Neon :: struct {
	a, b:      Vec3,
	radius:    f32,
	intensity: f32,
	flicker:   f32,
	role:      int, // -1 fixed colour, 0/1 palette tube A/B
	color:     Vec3,
}

Drop :: struct {
	pos:   Vec3,
	speed: f32,
	tint:  Vec3,
}

Sign_Text :: struct {
	id, text:  string,
	font:      ^Font,
	pos:       Vec3,
	rot:       Quat,
	right:     Vec3,
	height:    f32,
	color:     Vec3,
	intensity: f32,
	flicker:   f32,
}

Prop_Kind :: enum {
	Monitor_Power,
	Monitor_Channel,
	Radio_Power,
	Radio_Tune,
	Radio_Volume,
	Deck,
	Deck_Next,
	Drawer,
	Lights,
	Rain,
	Fan,
	Lamp,
	Rack,
	Speaker,
	Floor_TV,
	// the controls on each CRT's frame (index: see build_monitor; screen = the monitor)
	Tv_Plate,  // name plate: back to the booth
	Tv_Bulb,   // index = the workspace it stands for
	Tv_Layout, // index = Layout_Kind
	Tv_Mode,
	Tv_Dot,
	Tv_Glare,
	// the BT LINK unit (Bluetooth headphones)
	Bt_Unit, // its body: zoom in to it (and back out)
	Bt_Select,
	Bt_Link,
	Bt_Scan,
	Gun, // the pistol on the counter
}

// Something you can click. The pick box is in world space, or relative to a workspace's
// screen frame for the controls on a monitor (monitors can be moved in the editor).
Prop :: struct {
	kind:   Prop_Kind,
	index:  int,
	name:   string,
	screen: int,
	center: Vec3,
	rot:    Quat,
	half:   Vec3,
	hover:  f32,
}

Booth :: struct {
	rng:          Rng,
	batches:      map[Mat_Key]Builder,
	pending:      [dynamic]Pending_Model, // models waiting for the AO bake
	refl_batches: map[Mat_Key]Builder, // low-poly stand-ins drawn in the reflection
	refl_statics: [dynamic]Part,
	occluders:    [dynamic]Occluder,
	statics:      [dynamic]Part, // baked, world space
	faces:        [dynamic]Draw, // device faces, labels, buildings (world space)
	neon:         [dynamic]Neon,
	lights:       [dynamic]Light,
	signs:        [dynamic]Sign_Text,
	props:        [dynamic]Prop,
	using shared: core.Theme_Shared, // hover, gun_recoil: WC reads them (core/shared_types.odin)

	// shared meshes and models
	box, tube, bulb, led:      Mesh,
	globe, filament:           Mesh, // the frame bulbs: glass and filament, for a socket radius of 1
	headphones:                Mesh, // the BT LINK unit's neon sign, about 2 units across
	knob_s, knob_l, button:    Model,
	key, fan, cone:            Model,
	surround, tweeter:         Model,
	port_ring:                 Mesh,
	drawer, tray:              Model,
	drawer_items:              [12]Model,
	monitor:                   [MAX_WORKSPACES]Model,
	glass:                     [MAX_WORKSPACES]Mesh,
	tv:                        Model,
	tv_glass:                  Mesh,

	// placement of moving things
	radio:        Mat4, // frame at the radio's front-face centre
	radio_size:   Vec3,
	decks:        [2]Mat4,
	speakers:     [2]Mat4,
	fan_frame:    Mat4,
	drawers:      [12]Mat4,
	lamps:        [2]Vec3,
	vu_faces:     [2]int,
	cassettes:    [2]int,
	deck_levels:  [2]int, // each deck's level display (an 8-band spectrum)
	bt_frame:     Mat4,   // the BT LINK unit (Bluetooth headphones), where the patch panel was
	bt_mac:       string, // the device the SELECT knob is on
	bt_turn:      f32,
	bt_press:     [2]f32, // LINK, SCAN buttons going down
	bt_glow:      f32,    // the neon headphones: lit while connected
	bt_view:      bool,   // the camera is zoomed in on the unit (its controls work)
	glare_press:  [MAX_WORKSPACES]f32, // a TV's GLARE button going down
	// the pistol: lying on the counter, or in your hand (gun_held) to shoot screens
	gun:          Model,
	gun_frame:    Mat4,
	gun_held:     bool,
	gun_flash:    f32,
	gun_muzzle:   Vec3,
	gun_look:     Vec2, // FPS aim while the pistol is in hand: yaw, pitch (rad) off the view (eases back when put down)
	gun_sway:     Vec2, // the pistol lagging behind as you turn
	tracers:      [MAX_TRACERS]Tracer,
	tracer_count: int,
	hole_tex:     [HOLE_VARIANTS]Texture_Handle, // themes/booth/textures/bullet_hole_N.png (none: drawn procedurally)
	hole_tex_tried: bool,
	holes:        [MAX_WORKSPACES][MAX_HOLES]Bullet_Hole,
	hole_count:   [MAX_WORKSPACES]int, // holes made so far (the oldest are replaced)
	band_face:    int,
	lcd_face:     int,
	rack_faces:   [4]int,
	glow_faces:   [dynamic]int,
	tv_frame:     Mat4,
	string_bulbs: [dynamic]Vec3,
	lights_prop:  int,
	rain_prop:    int,

	// state
	power:        [MAX_WORKSPACES]bool,
	power_anim:   [MAX_WORKSPACES]f32,
	channel_turn: [MAX_WORKSPACES]f32,
	bulb_heat:    [MAX_WORKSPACES]f32, // the frame bulbs' filaments (one per workspace, on every TV)
	mode_turn:    [MAX_WORKSPACES]f32, // the MODE and DOT knobs, animated
	dot_turn:     [MAX_WORKSPACES]f32,
	radio_on:     bool,
	station:      int,
	needle:       f32,
	tuned_at:     f32,
	volume:       int,
	deck_playing: [2]bool,
	next_press:   [2]f32,
	reel:         [2]f32,
	key_press:    [2]f32,
	drawer_open:  [12]bool,
	drawer_anim:  [12]f32,
	palette:      int,
	palette_t:    f32,
	rain_level:   int, // 0 heavy, 1 light, 2 off
	rain_amount:  f32,
	fan_speed:    int,
	fan_angle:    f32,
	fan_spin:     f32,
	lamp_on:      [2]bool,
	lamp_level:   [2]f32,
	rack_boot:    f32,
	thump:        [2]f32,
	tv_kick:      f32,
	tv_style:     int,
	audio:        f32,
	flash:        f32,
	strike:       f32,
	rain:         [RAIN_COUNT]Drop,

	// live system stats for the SYS monitor
	stats:        [4]f32, // cpu, ram, temperature, network (0..1)
	stats_text:   [4]string,
	stats_next:   f32,
	cpu_prev:     [2]u64, // busy, total
	net_prev:     u64,
}

booth: Booth

MAX_HOLES :: 16

// A bullet hole in a TV's glass, in the monitor's local metres (glass centre, y up).
Bullet_Hole :: struct {
	pos:   Vec2,
	size:  f32, // the crack web's width (m)
	seed:  f32,
	born:  f32, // scene time it was made: after HOLE_LIFE it fades away
	angle: f32, // the texture turned this much (no two holes alike)
}

HOLE_VARIANTS :: 4

// A round's flight: a bright streak racing from the muzzle to what it hit, and the faint
// smoke it leaves hanging in the air.
Tracer :: struct {
	from, to: Vec3,
	born:     f32,
	hit:      bool, // it struck something (a flash where it landed)
}

MAX_TRACERS :: 8
TRACER_LIFE :: 0.9 // seconds the smoke line hangs
GUN_LOOK_SENS :: 0.0022 // radians of look per pixel of mouse movement
// With the pistol in hand you stand at the counter facing the booth: the aim turns within
// a cone ahead of you, never round to the street behind (rad off the view you picked it up with)
GUN_YAW_LIMIT   :: 0.7
GUN_PITCH_LIMIT :: 0.45

HOLE_LIFE :: 30 // seconds a bullet hole stays (the last 4 fading out)

// Loose things you can grab and throw (physics.odin). Each kind has one model, drawn at
// its body's pose; crates of different sizes share a unit model scaled per object.
Loose_Kind :: enum {
	Crate_Green,
	Crate_Wood,
	Can_Red,
	Can_Blue,
	Bottle,
	Ball,
	Cone,
}

@(private = "file")
loose_models: [Loose_Kind]Model

// ---------------------------------------------------------------------------- frames & helpers

arc :: proc(x, y, depth: f32) -> (pos: Vec3, rot: Quat, normal, right: Vec3) {
	th := x / BOOTH_R
	normal = {-math.sin(th), 0, math.cos(th)}
	right = {math.cos(th), 0, math.sin(th)}
	pos = Vec3{BOOTH_R * math.sin(th), y, BOOTH_R * (1 - math.cos(th))} + normal * depth
	rot = quat_axis_angle({0, 1, 0}, -th)
	return
}

@(private = "file")
arc_point :: proc(x, y, depth: f32) -> Vec3 {
	p, _, _, _ := arc(x, y, depth)
	return p
}

// Local frame at an arc position: x right along the curve, y up, z towards the viewer.
@(private = "file")
F :: proc(x, y, depth: f32) -> Mat4 {
	p, r, _, _ := arc(x, y, depth)
	return trs(p, r, 1)
}

@(private = "file")
T :: proc(v: Vec3) -> Mat4 { return linalg.matrix4_translate_f32(v) }

@(private = "file")
R :: proc(axis: Vec3, angle: f32) -> Mat4 { return linalg.matrix4_from_quaternion_f32(quat_axis_angle(axis, angle)) }

@(private = "file")
S :: proc(v: Vec3) -> Mat4 { return linalg.matrix4_scale_f32(v) }

// Lathes spin around +Y; this stands them up on a face (+Y -> +Z).
@(private = "file")
Y2Z :: proc() -> Mat4 { return R({1, 0, 0}, math.PI / 2) }

@(private = "file")
frame_rot :: proc(m: Mat4) -> Quat { return linalg.quaternion_from_matrix4_f32(m) }

@(private = "file")
xf_point :: proc(m: Mat4, p: Vec3) -> Vec3 { return (m * Vec4{p.x, p.y, p.z, 1}).xyz }

@(private = "file")
xf_dir :: proc(m: Mat4, d: Vec3) -> Vec3 { return (m * Vec4{d.x, d.y, d.z, 0}).xyz }

@(private = "file")
rnd :: proc(lo, hi: f32) -> f32 { return rng_range(&booth.rng, lo, hi) }

// Adds static geometry to its material batch; `occ` registers a box occluder for AO.
@(private = "file")
add :: proc(key: Mat_Key, part: Builder, xf: Mat4, occ: Vec3 = {}) {
	if key not_in booth.batches do booth.batches[key] = builder_make()
	builder_merge(&booth.batches[key], part, xf)
	if occ != {} do append(&booth.occluders, occluder_make(xf, occ))
}

// Small decorative geometry (rivets, knobs, trims, clips, wires).
@(private = "file")
add_detail :: proc(key: Mat_Key, part: Builder, xf: Mat4) {
	k := key
	k.detail = true
	add(k, part, xf)
}

// A bevelled box centred at `xf` (static). Boxes big enough to matter also get a plain
// 24-vertex stand-in for the low-resolution reflection pass.
@(private = "file")
add_box :: proc(key: Mat_Key, xf: Mat4, size: Vec3, r: f32 = 0.006, occlude := true) {
	add(key, prim_box(size, r), xf, size if occlude else {})
	if max(size.x, max(size.y, size.z)) > 0.1 && min(size.x, min(size.y, size.z)) > 0.004 {
		if key not_in booth.refl_batches do booth.refl_batches[key] = builder_make()
		builder_merge(&booth.refl_batches[key], prim_box(size, 0, 1, 100), xf)
	}
}

// Collects the parts of a movable model per material.
@(private = "file")
Model_Builder :: struct {
	parts: map[Mat_Key]Builder,
}

@(private = "file")
mb_add :: proc(mb: ^Model_Builder, key: Mat_Key, part: Builder, xf: Mat4 = 1) {
	if mb.parts == nil do mb.parts = make(map[Mat_Key]Builder, context.temp_allocator)
	if key not_in mb.parts do mb.parts[key] = builder_make()
	builder_merge(&mb.parts[key], part, xf)
}

// Uploads a model without ambient occlusion (small moving parts).
@(private = "file")
mb_finish :: proc(mb: ^Model_Builder, world: Mat4 = 1, ao := false) -> Model {
	m: Model
	for key, &b in mb.parts do append(&m.parts, Part{builder_mesh(&b), key})
	return m
}

// A model whose AO is baked together with the static geometry at the end of booth_init;
// `world` places it among the occluders. Its meshes are uploaded into `dst` then.
Pending_Model :: struct {
	parts: map[Mat_Key]Builder,
	world: Mat4,
	dst:   ^Model,
}

@(private = "file")
mb_finish_baked :: proc(mb: ^Model_Builder, world: Mat4, dst: ^Model) {
	append(&booth.pending, Pending_Model{mb.parts, world, dst})
}

@(private = "file")
key_draw :: proc(k: Mat_Key, mesh: ^Mesh, model: Mat4, highlight: f32 = 0) -> Draw {
	return Draw {
		mesh = mesh, model = model, color = {k.color[0], k.color[1], k.color[2], 1}, effect = k.effect,
		opacity = 1, highlight = highlight, extra = {k.kind, 0, 0}, no_depth_write = k.kind == 6,
	}
}

@(private = "file")
draw_model :: proc(solid, trans: ^[dynamic]Draw, m: ^Model, model: Mat4, highlight: f32 = 0) {
	for &p in m.parts {
		append(trans if p.key.kind == 6 else solid, key_draw(p.key, &p.mesh, model, highlight))
	}
}

// A device face: a quad drawn with the Device effect (kind = face design).
@(private = "file")
face :: proc(frame: Mat4, center: Vec2, w, h: f32, kind: f32, color := PAINT_DEVICE, z: f32 = 0.0012, param: [4]f32 = {}, extra_w: f32 = 0) -> int {
	append(&booth.faces, Draw {
		mesh = &scene.quad, model = frame * T({center.x, center.y, z}) * S({w, h, 1}),
		color = {color.r, color.g, color.b, 1}, effect = .Device, opacity = 1,
		extra = {kind, f32(rng_next(&booth.rng) % 97), extra_w}, uv_rect = param,
	})
	return len(booth.faces) - 1
}

// A paper sticker (design: 0 text, 1 hazard, 2 barcode, 3 stripes).
@(private = "file")
label :: proc(frame: Mat4, center: Vec2, h: f32, design: f32, w: f32 = 0, text := "", font: ^Font = nil, tilt: f32 = 0, z: f32 = 0.0015) {
	tex: Texture_Handle
	ww := w
	if text != "" && font != nil {
		tt := ui_text_texture(fmt.tprintf("booth.label.%s", text), font, text, 64)
		tex = tt.texture
		ww = h * f32(tt.size.x) / f32(tt.size.y)
	}
	append(&booth.faces, Draw {
		mesh = &scene.quad, model = frame * T({center.x, center.y, z}) * R({0, 0, 1}, tilt) * S({ww, h, 1}),
		color = {1, 1, 1, 1}, texture = tex, effect = .Metal, opacity = 1, extra = {3, 0, 0}, uv_rect = {design, 0, 0, 0},
	})
}

@(private = "file")
add_prop :: proc(kind: Prop_Kind, index: int, name: string, frame: Mat4, center, half: Vec3, screen := -1) -> int {
	if screen >= 0 {
		append(&booth.props, Prop{kind = kind, index = index, name = name, screen = screen, center = center, rot = 1, half = half})
	} else {
		append(&booth.props, Prop{kind = kind, index = index, name = name, screen = -1, center = xf_point(frame, center), rot = frame_rot(frame), half = half})
	}
	return len(booth.props) - 1
}

@(private = "file")
rivets :: proc(frame: Mat4, pts: []Vec2, z: f32, r: f32 = 0.006) {
	dome := prim_lathe({{r, -0.001}, {r, 0.0}, {r * 0.85, r * 0.45}, {r * 0.5, r * 0.62}, {0, r * 0.68}}, 10)
	for p in pts do add_detail(K_DARKMET, dome, frame * T({p.x, p.y, z}) * Y2Z())
}

// A small knob baked into the static geometry (decoration).
@(private = "file")
static_knob :: proc(xf: Mat4) {
	r, h := f32(0.014), f32(0.016)
	add_detail(K_BLACK, prim_lathe({{r * 1.15, -0.001}, {r * 1.15, h * 0.12}, {r, h * 0.16}, {r, h * 0.85}, {r * 0.94, h * 0.98}, {r * 0.8, h}, {0, h}}, 24), xf * Y2Z())
	add_detail(K_CHROME, prim_lathe({{r * 0.62, h - 0.0005}, {r * 0.6, h + 0.0012}, {0, h + 0.0016}}, 16), xf * Y2Z())
	add_detail(K_CHROME, prim_box({r * 0.16, r * 0.75, 0.002}, 0.0005), xf * T({0, r * 0.45, h + 0.001}))
}

@(private = "file")
add_neon :: proc(a, b: Vec3, radius, intensity: f32, role: int, flicker: f32 = 0, color := Vec3{}) {
	append(&booth.neon, Neon{a = a, b = b, radius = radius, intensity = intensity, flicker = flicker, role = role, color = color})
}

@(private = "file")
add_light :: proc(a, b: Vec3, range: f32, color: Vec3, role := -1, flicker: f32 = 0, group := Light_Group.None) {
	append(&booth.lights, Light{a = a, b = b, range = range, color = color, flicker = flicker, role = role, group = group})
}

// A neon tube with rubber electrode caps and mounting clips.
@(private = "file")
neon_tube :: proc(a, b: Vec3, radius: f32, intensity: f32, role: int, flicker: f32 = 0, clips := true) {
	add_neon(a, b, radius, intensity, role, flicker)
	dir := linalg.normalize(b - a)
	l := linalg.length(b - a)
	axis := linalg.cross(Vec3{0, 1, 0}, dir)
	rot: Mat4 = 1
	if linalg.length(axis) > 1e-4 do rot = R(axis, math.acos(clamp(dir.y, -1, 1)))
	cap := prim_lathe({{radius * 1.25, 0}, {radius * 1.3, 0.004}, {radius * 1.3, 0.022}, {radius * 0.6, 0.03}, {0, 0.031}}, 12)
	add_detail(K_RUBBER, cap, T(a) * rot * R({1, 0, 0}, math.PI))
	add_detail(K_RUBBER, cap, T(b) * rot)
	if clips {
		n := max(int(l / 0.34), 1)
		for i in 1 ..< n + 1 {
			p := linalg.lerp(a, b, f32(i) / f32(n + 1))
			add_detail(K_DARKMET, prim_box({radius * 3.2, 0.014, radius * 3.2}, 0.002), T(p) * rot)
		}
	}
}

// ---------------------------------------------------------------------------- setup

booth_init :: proc() {
	b := &booth
	b.rng = Rng{state = 0xB007_0007}
	b.hover = -1
	b.batches = make(map[Mat_Key]Builder)
	b.refl_batches = make(map[Mat_Key]Builder)
	b.power = true
	b.volume = 0
	b.palette_t = -10
	b.rack_boot = 10
	b.lamp_on = true
	b.lamp_level = 1
	b.fan_speed = 1
	b.radio_on = true
	b.tuned_at = -10
	b.rain_amount = 1
	for &a in b.power_anim do a = 1

	build_shared_meshes()
	build_structure()
	build_devices()
	build_neon()
	build_alley()

	// WC's workspaces are made here the first time; when the theme is reloaded they already
	// exist (with their windows), and the booth is rebuilt around them
	if len(scene.workspaces) == 0 do for _ in 0 ..< MAX_WORKSPACES do workspace_create()
	for i in 0 ..< MAX_WORKSPACES do append(&b.occluders, monitor_occluder(i))
	for i in 0 ..< MAX_WORKSPACES do build_monitor(i)
	build_drawers()
	build_floor_tv()

	// Bake AO into the static batches and the CRT / TV models in one parallel pass (cached
	// on disk: unchanged geometry loads instantly), then upload them.
	// (maps are walked in sorted key order: the cache key must not depend on map layout)
	tasks := make([dynamic]AO_Task, context.temp_allocator)
	total := 0
	batch_keys := sorted_keys(b.batches)
	for k in batch_keys {
		bb := &b.batches[k]
		append(&tasks, AO_Task{bb.vertices[:], 1})
		total += len(bb.vertices)
	}
	for &pm in b.pending {
		for k in sorted_keys(pm.parts) do append(&tasks, AO_Task{pm.parts[k].vertices[:], pm.world})
	}
	cached := bake_ao_all(tasks[:], b.occluders[:], ao_cache_path())
	for k in batch_keys do append(&b.statics, Part{builder_mesh(&b.batches[k]), k})
	delete(b.batches)
	for &pm in b.pending {
		for k in sorted_keys(pm.parts) do append(&pm.dst.parts, Part{builder_mesh(&pm.parts[k]), k})
	}
	delete(b.pending)
	log.infof("booth: %d static vertices in %d batches, %d occluders, AO %s", total, len(b.statics), len(b.occluders), "from cache" if cached else "baked")
	for key, &bb in b.refl_batches do append(&b.refl_statics, Part{builder_mesh(&bb), key})
	delete(b.refl_batches)

	// The radio's LCD shows the clock: it is the scene's clock object for scripts.
	rp := xf_point(b.radio, {0, 0, -b.radio_size.z * 0.5})
	if scene.clock_hotspot < 0 {
		scene.clock_hotspot = add_hotspot({home = rp, pos = rp, radius = 0.4})
	} else { // reloaded: the same hotspot, where the new booth puts the radio
		scene.hotspots[scene.clock_hotspot].home, scene.hotspots[scene.clock_hotspot].pos = rp, rp
	}

	for &d in b.rain do d = rain_spawn(rng_range(&b.rng, 0, 6))
	scene.next_lightning = 6
	booth_physics_init()
	drawers_init()
	b.strike = 100
	stats_update()
	audio_init()
}

@(private = "file")
build_shared_meshes :: proc() {
	b := &booth
	b.box = box_mesh()
	b.tube = beam_mesh(1, 1, 20)
	bulb := prim_lathe({{0, -0.07}, {0.03, -0.065}, {0.05, -0.04}, {0.058, -0.0}, {0.052, 0.035}, {0.035, 0.06}, {0.022, 0.075}, {0, 0.078}}, 20)
	b.bulb = builder_mesh(&bulb)
	led := prim_lathe({{0.0045, 0}, {0.0045, 0.002}, {0.004, 0.0035}, {0.0025, 0.0048}, {0, 0.0052}}, 10)
	b.led = builder_mesh(&led)
	// A marquee bulb, along +z out of its socket: a round glass globe on a narrow neck, and
	// inside it a zigzag filament on two support wires, facing the viewer.
	globe_profile := make([dynamic]Vec2, context.temp_allocator)
	append(&globe_profile, Vec2{0.5, 0.55}, Vec2{0.52, 0.75})
	for k in 0 ..= 12 {
		a := -0.95 + f32(k) / 12 * (math.PI / 2 + 0.95)
		append(&globe_profile, Vec2{math.cos(a), 1.75 + math.sin(a)})
	}
	globe := prim_lathe(globe_profile[:], 20)
	globe_b := builder_make()
	builder_merge(&globe_b, globe, Y2Z())
	b.globe = builder_mesh(&globe_b)
	fil := builder_make()
	zig := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 8 do append(&zig, Vec3{-0.44 + f32(k) * 0.11, 0.1 if k % 2 == 0 else -0.1, 1.75})
	builder_merge(&fil, prim_tube(zig[:], 0.045, 6))
	for sx in ([]f32{-1, 1}) do builder_merge(&fil, prim_tube({{sx * 0.3, 0, 0.6}, {sx * 0.44, 0.1, 1.75}}, 0.025, 5))
	b.filament = builder_mesh(&fil)

	// the BT LINK sign: neon headphones, a headband arc and two ear cups
	hp := builder_make()
	band := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 16 {
		a := f32(k) / 16 * math.PI
		append(&band, Vec3{math.cos(a), 0.15 + math.sin(a) * 1.05, 0})
	}
	builder_merge(&hp, prim_tube(band[:], 0.09, 6))
	for sx in ([]f32{-1, 1}) {
		builder_merge(&hp, prim_tube(circle_points({sx * 1.0, -0.35, 0}, 0.42, {0.6, 0, 0}, {0, 1, 0}, 16), 0.09, 6, closed = true))
	}
	b.headphones = builder_mesh(&hp)

	// knobs: a gloss black body with a skirt, a chrome cap and a pointer
	knob :: proc(r, h: f32) -> Model {
		mb: Model_Builder
		profile := []Vec2{{r * 1.15, -0.001}, {r * 1.15, h * 0.12}, {r, h * 0.16}, {r, h * 0.85}, {r * 0.94, h * 0.98}, {r * 0.8, h}, {0, h}}
		mb_add(&mb, K_BLACK, prim_lathe(profile, 28), Y2Z())
		mb_add(&mb, K_CHROME, prim_lathe({{r * 0.62, h - 0.0005}, {r * 0.6, h + 0.0012}, {0, h + 0.0016}}, 20), Y2Z())
		mb_add(&mb, K_CHROME, prim_box({r * 0.16, r * 0.75, 0.002}, 0.0005), T({0, r * 0.45, h + 0.001}))
		return mb_finish(&mb, ao = false)
	}
	b.knob_s = knob(0.014, 0.016)
	b.knob_l = knob(0.032, 0.026)

	mb: Model_Builder
	mb_add(&mb, K_CHROME, prim_lathe({{0.011, 0}, {0.011, 0.006}, {0.0095, 0.0085}, {0, 0.009}}, 20), Y2Z())
	mb_add(&mb, K_BLACK, prim_lathe({{0.0075, 0.008}, {0.0072, 0.0105}, {0, 0.011}}, 16), Y2Z())
	b.button = mb_finish(&mb, ao = false)

	// The pistol: a compact striker-fired pistol, barrel along -z, units in metres, the
	// top of the grip at the origin. A steel slide (lofted, bevelled at the muzzle) with
	// serrations, an ejection port and sights; a polymer frame with its dust cover and
	// rail slots, a raked grip with textured panels and a magazine base plate, the trigger
	// guard and a curved trigger; the slide stop, takedown lever and magazine release.
	{
		g: Model_Builder
		steel := Mat_Key{effect = .Metal, kind = 1, color = {0.20, 0.21, 0.23}}
		polymer := Mat_Key{effect = .Metal, kind = 5, color = {0.075, 0.08, 0.09}}
		grip_tex := Mat_Key{effect = .Metal, kind = 2, color = {0.06, 0.062, 0.07}}
		X :: Vec3{1, 0, 0}
		SY :: f32(0.024) // the slide's centre height
		// slide
		sh := Vec2{0.0145, 0.0145}
		mb_add(&g, steel, prim_loft({
			{center = {0, SY}, half = sh - 0.003, radius = 0.003, z = 0.0145},
			{center = {0, SY}, half = sh, radius = 0.0045, z = 0.0135, hard = true},
			{center = {0, SY}, half = sh, radius = 0.0045, z = -0.165, hard = true},
			{center = {0, SY}, half = sh - 0.0012, radius = 0.004, z = -0.171},
			{center = {0, SY}, half = sh - 0.004, radius = 0.003, z = -0.1725},
		}, cap_last = true), 1)
		// rear and front serrations, both sides
		for sx in ([]f32{-1, 1}) {
			for k in 0 ..< 7 do mb_add(&g, K_BLACK, prim_box({0.0012, 0.02, 0.0016}, 0.0003), T({sx * 0.0146, SY, 0.006 - f32(k) * 0.0055}))
			for k in 0 ..< 4 do mb_add(&g, K_BLACK, prim_box({0.0012, 0.016, 0.0014}, 0.0003), T({sx * 0.0146, SY + 0.002, -0.137 - f32(k) * 0.0055}))
		}
		// ejection port (top right) with the barrel hood showing through it
		mb_add(&g, K_BLACK, prim_box({0.017, 0.0016, 0.036}, 0.0004), T({0.0035, SY + 0.0142, -0.062}))
		mb_add(&g, K_BLACK, prim_box({0.0014, 0.012, 0.036}, 0.0004), T({0.0143, SY + 0.007, -0.062}))
		mb_add(&g, K_STEEL, prim_box({0.011, 0.0014, 0.033}, 0.0004), T({0.0025, SY + 0.0148, -0.063}))
		// striker plate on the back of the slide
		mb_add(&g, K_DARKMET, prim_box({0.017, 0.017, 0.0012}, 0.0005), T({0, SY, 0.0146}))
		// sights: a rear notch on a base, a front post
		mb_add(&g, K_BLACK, prim_box({0.017, 0.0022, 0.008}, 0.0006), T({0, SY + 0.0155, 0.006}))
		for sx in ([]f32{-1, 1}) do mb_add(&g, K_BLACK, prim_box({0.005, 0.0058, 0.006}, 0.0008), T({sx * 0.0044, SY + 0.0185, 0.006}))
		mb_add(&g, K_BLACK, prim_box({0.003, 0.0065, 0.004}, 0.0006), T({0, SY + 0.018, -0.162}))
		// muzzle: the barrel's crown and bore, the guide rod under it
		mb_add(&g, K_STEEL, prim_lathe({{0.0062, 0}, {0.0062, 0.0022}, {0.0046, 0.0028}, {0, 0.0028}}, 18), T({0, SY + 0.002, -0.1725}) * R(X, -math.PI / 2))
		mb_add(&g, K_BLACK, prim_lathe({{0.0042, 0.0029}, {0, 0.0029}}, 14), T({0, SY + 0.002, -0.1725}) * R(X, -math.PI / 2))
		mb_add(&g, K_STEEL, prim_lathe({{0.003, 0}, {0.003, 0.002}, {0, 0.002}}, 12), T({0, 0.004, -0.161}) * R(X, -math.PI / 2))
		// frame: the dust cover under the slide, with rail slots
		fh := Vec2{0.0132, 0.0072}
		mb_add(&g, polymer, prim_loft({
			{center = {0, 0.0028}, half = fh - 0.002, radius = 0.002, z = 0.009},
			{center = {0, 0.0028}, half = fh, radius = 0.003, z = 0.008, hard = true},
			{center = {0, 0.0028}, half = fh, radius = 0.003, z = -0.155},
			{center = {0, 0.0028}, half = fh - 0.002, radius = 0.0025, z = -0.16},
		}, cap_last = true), 1)
		for k in 0 ..< 3 do mb_add(&g, K_BLACK, prim_box({0.0236, 0.0014, 0.0045}, 0.0004), T({0, -0.0046, -0.112 - f32(k) * 0.012}))
		// grip: raked back, a little fuller at the palm, with textured panels and the
		// magazine's base plate under it
		grip_xf := T({0, -0.001, 0.012}) * R(X, -1.89)
		mb_add(&g, polymer, prim_loft({
			{half = {0.0145, 0.0238}, radius = 0.0095, z = 0.012},
			{half = {0.0150, 0.0236}, radius = 0.0095, z = -0.035},
			{half = {0.0150, 0.0230}, radius = 0.0095, z = -0.075},
			{half = {0.0147, 0.0224}, radius = 0.009, z = -0.098, hard = true},
			{half = {0.012, 0.019}, radius = 0.007, z = -0.1005},
		}, cap_last = true), grip_xf)
		for sx in ([]f32{-1, 1}) do mb_add(&g, grip_tex, prim_box({0.0016, 0.034, 0.062}, 0.0008), grip_xf * T({sx * 0.0149, 0.001, -0.05}))
		mb_add(&g, K_DARKMET, prim_box({0.031, 0.05, 0.006}, 0.0015), grip_xf * T({0, 0.001, -0.103}))
		// a beavertail over the web of the hand
		mb_add(&g, polymer, prim_box({0.026, 0.006, 0.016}, 0.0025), T({0, 0.0, 0.026}) * R(X, 0.35))
		// trigger guard, squared at the front, and the curved trigger with its safety blade
		mb_add(&g, polymer, prim_tube({{0, -0.003, -0.086}, {0, -0.028, -0.085}, {0, -0.037, -0.077}, {0, -0.038, -0.035}, {0, -0.035, -0.012}, {0, -0.028, -0.004}}, 0.0038, 8), 1)
		mb_add(&g, polymer, prim_tube({{0, -0.004, -0.051}, {0, -0.012, -0.0525}, {0, -0.02, -0.0505}, {0, -0.027, -0.0445}}, 0.0027, 8), 1)
		mb_add(&g, K_DARKMET, prim_box({0.0015, 0.012, 0.002}, 0.0004), T({0, -0.016, -0.0538}))
		// controls on the frame: slide stop (left), takedown lever, magazine release
		mb_add(&g, K_DARKMET, prim_box({0.0024, 0.0042, 0.022}, 0.0008), T({-0.0144, 0.0075, -0.058}))
		for sx in ([]f32{-1, 1}) do mb_add(&g, K_DARKMET, prim_box({0.0022, 0.006, 0.0065}, 0.0008), T({sx * 0.0141, 0.0045, -0.086}))
		mb_add(&g, K_DARKMET, prim_lathe({{0.0042, 0}, {0.0042, 0.0018}, {0.0034, 0.0024}, {0, 0.0024}}, 14), T({-0.0141, -0.012, -0.012}) * R({0, 0, 1}, math.PI / 2))
		b.gun = mb_finish(&g, ao = false)
	}

	mb = {}
	mb_add(&mb, K_CHROME, prim_box({0.07, 0.05, 0.03}, 0.004))
	b.key = mb_finish(&mb, ao = false)

	// fan: hub and five pitched blades
	mb = {}
	mb_add(&mb, K_DARKMET, prim_lathe({{0.06, -0.01}, {0.06, 0.015}, {0.045, 0.03}, {0, 0.034}}, 24), Y2Z())
	for i in 0 ..< 5 {
		a := f32(i) / 5 * math.TAU
		mb_add(&mb, K_DARKMET, prim_box({0.10, 0.17, 0.006}, 0.003), R({0, 0, 1}, a) * T({0, 0.15, 0.01}) * R({0, 1, 0}, 0.45))
	}
	b.fan = mb_finish(&mb, ao = false)

	// Speaker moving parts (they follow the music): a matte paper cone with a gloss dust
	// cap; the ribbed half-roll surround (separate, so it can flex); a silk tweeter dome
	// with a chrome phase plug; the glowing ring inside each bass-reflex port.
	mb = {}
	paper_cone := Mat_Key{effect = .Metal, kind = 2, color = {0.12, 0.112, 0.105}}
	cone_profile := make([dynamic]Vec2, context.temp_allocator)
	for k in 0 ..= 16 {
		u := f32(k) / 16
		r := 0.124 - 0.084 * u
		z := -0.004 - 0.04 * (u * 0.75 + 0.25 * u * u) + 0.0008 * math.sin(u * math.PI * 6) // shallow ribs
		append(&cone_profile, Vec2{r, z})
	}
	mb_add(&mb, paper_cone, prim_lathe(cone_profile[:], 48), Y2Z())
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = {0.02, 0.02, 0.024}}, prim_lathe({{0.042, -0.045}, {0.041, -0.038}, {0.034, -0.03}, {0.02, -0.025}, {0, -0.0235}}, 32), Y2Z())
	b.cone = mb_finish(&mb, ao = false)
	mb = {}
	roll := make([dynamic]Vec2, context.temp_allocator)
	for k in 0 ..= 32 {
		a := f32(k) / 32 * math.PI
		append(&roll, Vec2{0.1335 + 0.0095 * math.cos(a), 0.0105 * math.sin(a) + 0.0007 * math.sin(a * 12) * math.sin(a)})
	}
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.04, 0.04, 0.045}}, prim_lathe(roll[:], 64), Y2Z())
	b.surround = mb_finish(&mb, ao = false)
	mb = {}
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.07, 0.066, 0.062}}, prim_lathe({{0.021, -0.012}, {0.019, -0.006}, {0.014, -0.0015}, {0.007, 0.001}, {0, 0.0015}}, 32), Y2Z())
	mb_add(&mb, K_CHROME, prim_lathe({{0.0045, 0.0}, {0.004, 0.004}, {0.0025, 0.0068}, {0, 0.0075}}, 16), Y2Z())
	b.tweeter = mb_finish(&mb, ao = false)
	ring := prim_tube(circle_points({}, 0.0195, {1, 0, 0}, {0, 1, 0}, 32), 0.0022, 6, closed = true)
	b.port_ring = builder_mesh(&ring)
}

@(private = "file")
build_structure :: proc() {
	// Back wall: rusty plates with gaps and rivets, over a dark steel backing.
	for i in 0 ..< 10 {
		x := -2.30 + (f32(i) + 0.5) * 0.46
		add_box(K_STEEL, F(x, 1.66, -0.05), {0.47, 3.32, 0.06}, 0.002)
	}
	for row in 0 ..< 6 {
		for i in 0 ..< 8 {
			x := -2.30 + (f32(i) + 0.5) * 0.575
			y := (f32(row) + 0.5) * 0.553
			fr := F(x, y, -0.012 + rnd(-0.003, 0.003)) * R({0, 0, 1}, rnd(-0.005, 0.005))
			add_box(paint(PAINT_WALL * (0.85 + 0.15 * f32(rng_next(&booth.rng) % 3))), fr, {0.565, 0.543, 0.016}, 0.004, occlude = false)
			rivets(fr, {{-0.25, -0.24}, {0.25, -0.24}, {-0.25, 0.24}, {0.25, 0.24}, {0, 0.24}, {0, -0.24}}, 0.008, 0.0055)
		}
	}

	// Pillars with a riveted front strip.
	for side in ([]f32{-1, 1}) {
		fr := F(side * 2.39, 1.66, 0.34)
		add_box(paint(PAINT_CABINET), fr, {0.18, 3.32, 0.76}, 0.012)
		add_box(paint(PAINT_CABINET * 0.7), fr * T({0, 0, 0.38}), {0.11, 3.2, 0.012}, 0.003, occlude = false)
		pts := make([dynamic]Vec2, context.temp_allocator)
		for k in 0 ..< 16 {
			append(&pts, Vec2{-0.07, -1.55 + f32(k) * 0.207}, Vec2{0.07, -1.55 + f32(k) * 0.207})
		}
		rivets(fr * T({0, 0, 0.386}), pts[:], 0, 0.006)
	}
	// Header beam with fascia plates, corrugated roof.
	for i in 0 ..< 10 {
		x := -2.48 + (f32(i) + 0.5) * 0.496
		add_box(paint(PAINT_CABINET), F(x, 3.15, 0.36), {0.51, 0.32, 0.80}, 0.01)
		add_box(paint(PAINT_WALL * 1.2), F(x, 3.16, 0.77), {0.49, 0.26, 0.02}, 0.004, occlude = false)
	}
	roof := corrugated(0.56, 1.04)
	for i in 0 ..< 10 {
		x := -2.56 + (f32(i) + 0.5) * 0.512
		add(K_STEEL, roof, F(x, 3.34, 0.44) * R({1, 0, 0}, 0.06))
	}
	append(&booth.occluders, occluder_make(F(0, 3.35, 0.44), {5.2, 0.04, 1.04}))

	// Base cabinet and kick plate.
	for i in 0 ..< 8 {
		x := -2.30 + (f32(i) + 0.5) * 0.575
		if i == 3 || i == 4 {
			// behind the fan vent the cabinet is hollow: a shallow back, covers above and below
			add_box(paint(PAINT_CABINET), F(x, 0.47, 0.25), {0.59, 0.86, 0.50}, 0.006)
			add_box(paint(PAINT_CABINET), F(x, 0.875, 0.765), {0.59, 0.05, 0.03}, 0.004)
			add_box(paint(PAINT_CABINET), F(x, 0.075, 0.765), {0.59, 0.05, 0.03}, 0.004)
		} else {
			add_box(paint(PAINT_CABINET), F(x, 0.47, 0.39), {0.59, 0.86, 0.78}, 0.006)
		}
		add_box(K_STEEL, F(x, 0.03, 0.37), {0.59, 0.06, 0.74}, 0.004)
	}
	// Counters with chrome edge trims; brackets under the shelf.
	counter :: proc(y, depth, h, d: f32) {
		for i in 0 ..< 10 {
			x := -2.30 + (f32(i) + 0.5) * 0.46
			add_box(K_STEEL, F(x, y, depth), {0.475, h, d}, 0.008)
		}
		trim := make([dynamic]Vec3, context.temp_allocator)
		for k in 0 ..= 40 do append(&trim, arc_point(-2.30 + 4.6 * f32(k) / 40, y + h * 0.5 - 0.004, depth + d * 0.5 + 0.004))
		add_detail(K_CHROME, prim_tube(trim[:], 0.007, 8), 1)
	}
	counter(0.93, 0.43, 0.06, 0.86)
	counter(1.325, 0.31, 0.05, 0.62)
	counter(2.285, 0.27, 0.05, 0.54)
	for x in ([]f32{-1.9, -0.6, 0.6, 1.9}) {
		fr := F(x, 2.2, 0.15)
		add_box(K_STEEL, fr, {0.02, 0.12, 0.25}, 0.003)
		add_box(K_STEEL, fr * T({0, -0.03, 0.06}) * R({1, 0, 0}, 0.6), {0.016, 0.02, 0.25}, 0.003, occlude = false)
	}


	// Stickers.
	label(F(-1.76, 0.80, 0.815), {0, 0}, 0.045, 0, text = "電子部品", font = &ui.font_cjk, tilt = -0.03)
	label(F(1.76, 0.80, 0.815), {0, 0}, 0.10, 1, w = 0.11, tilt = 0.06)
	label(F(1.0, 0.24, 0.815), {0, 0}, 0.04, 0, text = "WAYLAND ONLY", font = &ui.font_bold, tilt = 0.02)
	label(F(-2.39, 2.05, 0.725), {0, 0}, 0.035, 0, text = "NO X11", font = &ui.font_bold, tilt = -0.05, z = 0.008)
	label(F(2.39, 1.30, 0.725), {0, 0}, 0.03, 0, text = "NO TEARING", font = &ui.font_bold, tilt = 0.04, z = 0.008)
	label(F(-0.975, 2.70, 0.36), {0, 0}, 0.08, 1, w = 0.09, tilt = -0.04)
}

// A corrugated steel sheet in XZ (ridges run front to back).
@(private = "file")
corrugated :: proc(w, d: f32) -> Builder {
	b := builder_make()
	nx, nz := 48, 6
	wave, amp := f32(0.076), f32(0.011)
	for j in 0 ..= nz {
		for i in 0 ..= nx {
			x := (f32(i) / f32(nx) - 0.5) * w
			z := (f32(j) / f32(nz) - 0.5) * d
			ph := x / wave * math.TAU
			dy := amp * math.cos(ph) * math.TAU / wave
			append(&b.vertices, Vertex{pos = {x, amp * math.sin(ph), z}, normal = linalg.normalize(Vec3{-dy, 1, 0}), uv = {f32(i) / f32(nx), f32(j) / f32(nz)}})
		}
	}
	w1 := u32(nx + 1)
	for j in 0 ..< u32(nz) {
		for i in 0 ..< u32(nx) {
			a := j * w1 + i
			append(&b.indices, a, a + w1, a + w1 + 1, a, a + w1 + 1, a + 1)
		}
	}
	return b
}

// A device's body: a bevelled box behind its front face (local frame at the face centre).
@(private = "file")
body :: proc(frame: Mat4, w, h, d: f32, color: Vec3, r: f32 = 0.008) {
	add_box(paint(color), frame * T({0, 0, -d * 0.5}), {w, h, d}, r)
}

// A chrome frame around a face, with optional glass in front of it.
@(private = "file")
window_frame :: proc(frame: Mat4, center: Vec2, w, h: f32, rim: f32 = 0.006, glass := false) {
	for s in ([]f32{-1, 1}) {
		add_box(K_CHROME, frame * T({center.x, center.y + s * (h * 0.5 + rim * 0.5), 0.003}), {w + 2 * rim, rim, 0.006}, 0.0015, occlude = false)
		add_box(K_CHROME, frame * T({center.x + s * (w * 0.5 + rim * 0.5), center.y, 0.003}), {rim, h, 0.006}, 0.0015, occlude = false)
	}
	if glass do add(K_GLASS, prim_panel(w, h, 1, 1), frame * T({center.x, center.y, 0.005}))
}

@(private = "file")
build_devices :: proc() {
	b := &booth
	row_y, row_d := f32(1.115), f32(0.46)

	// Radio: two-tone body, chrome face plate, LCD, tuning scale, knobs, grille, handle, antenna.
	b.radio = F(-1.90, row_y, row_d)
	b.radio_size = {0.58, 0.30, row_d}
	body(b.radio, 0.58, 0.30, row_d, PAINT_RADIO, 0.025)
	add_box(K_DARKMET, b.radio * T({0, 0, 0.001}), {0.55, 0.27, 0.002}, 0.001, occlude = false)
	b.lcd_face = face(b.radio, {-0.08, 0.05}, 0.30, 0.085, 1, z = 0.0035)
	window_frame(b.radio, {-0.08, 0.05}, 0.30, 0.085, glass = true)
	b.band_face = face(b.radio, {-0.08, -0.035}, 0.30, 0.04, 5, z = 0.003)
	face(b.radio, {-0.08, -0.105}, 0.32, 0.05, 7, z = 0.003)
	add_prop(.Radio_Tune, 0, "RADIO / TUNING", b.radio, {0.18, 0.04, 0.02}, {0.04, 0.04, 0.03})
	add_prop(.Radio_Volume, 0, "RADIO / VOLUME", b.radio, {0.18, -0.075, 0.015}, {0.025, 0.025, 0.025})
	add_prop(.Radio_Power, 0, "RADIO / POWER", b.radio, {0.245, -0.11, 0.01}, {0.015, 0.015, 0.02})
	handle := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 16 {
		a := f32(k) / 16 * math.PI
		append(&handle, Vec3{-0.22 * math.cos(a), 0.15 + 0.07 * math.sin(a), -0.23})
	}
	add(K_CHROME, prim_tube(handle[:], 0.009, 10), b.radio)
	add(K_CHROME, prim_tube({{0.24, 0.15, -0.35}, {0.33, 0.62, -0.42}}, 0.003, 6), b.radio)
	add(K_CHROME, prim_lathe({{0.008, 0}, {0.008, 0.012}, {0, 0.014}}, 10), b.radio * T({0.24, 0.149, -0.35}))

	// Patch panel, then the two tape decks.
	bt_unit(F(-1.345, row_y, row_d), 0.45, 0.30)
	for i in 0 ..< 2 {
		fr := F(-0.77 if i == 0 else -0.10, row_y, row_d)
		b.decks[i] = fr
		body(fr, 0.64, 0.30, row_d, PAINT_DECK, 0.01)
		// the cassette door on the left, the level display and tape counter on the right
		add_box(K_BLACK, fr * T({DECK_DOOR_X, 0.045, -0.012}), {0.40, 0.15, 0.02}, 0.004, occlude = false)
		b.cassettes[i] = face(fr, {DECK_DOOR_X, 0.045}, 0.36, 0.13, 8, color = {0.9, 0.85, 0.75}, z = 0.003)
		window_frame(fr, {DECK_DOOR_X, 0.045}, 0.40, 0.15, 0.008, glass = true)
		b.deck_levels[i] = face(fr, {0.222, 0.035}, 0.15, 0.115, 12, z = 0.003)
		window_frame(fr, {0.222, 0.035}, 0.15, 0.115, 0.005, glass = true)
		face(fr, {0.222, 0.118}, 0.08, 0.026, 6, z = 0.002)
		window_frame(fr, {0.222, 0.118}, 0.08, 0.026, 0.004)
		label(fr, {-0.215, 0.136}, 0.022, 0, text = "DECK A" if i == 0 else "DECK B", font = &ui.font_mono_bold)
		add_prop(.Deck, i, "TAPE DECK A" if i == 0 else "TAPE DECK B", fr, {0, -0.03, 0.02}, {0.32, 0.15, 0.04})
		// the fast-forward key skips to the next track (its box stands proud of the deck's)
		add_prop(.Deck_Next, i, "TAPE DECK A / NEXT" if i == 0 else "TAPE DECK B / NEXT", fr, {0.042, -0.09, 0.05}, {0.036, 0.026, 0.03})
	}

	// Server rack: ears with screws, four 1U units with handles and drive bays.
	{
		fr := F(0.725, row_y, row_d)
		body(fr, 0.95, 0.30, row_d, PAINT_DEVICE * 0.8, 0.004)
		for s in ([]f32{-1, 1}) {
			add_box(K_DARKMET, fr * T({s * 0.455, 0, 0.004}), {0.04, 0.29, 0.008}, 0.002)
			rivets(fr * T({s * 0.455, 0, 0.008}), {{0, -0.11}, {0, -0.04}, {0, 0.04}, {0, 0.11}}, 0, 0.005)
		}
		for u in 0 ..< 4 {
			y := -0.105 + f32(u) * 0.07
			add_box(paint(PAINT_DEVICE * (0.7 + 0.15 * f32(u % 2))), fr * T({0, y, 0.008}), {0.86, 0.066, 0.016}, 0.003)
			b.rack_faces[u] = face(fr * T({0, 0, 0.016}), {0, y}, 0.74, 0.06, 3, z = 0.0005)
			for s in ([]f32{-1, 1}) {
				add_detail(K_CHROME, prim_tube({{s * 0.40, y - 0.02, 0.016}, {s * 0.40, y - 0.02, 0.03}, {s * 0.40, y + 0.02, 0.03}, {s * 0.40, y + 0.02, 0.016}}, 0.004, 6), fr)
			}
		}
		add_prop(.Rack, 0, "SERVER RACK", fr, {0, 0, 0.02}, {0.47, 0.15, 0.03})
	}

	// Vent panel and a riveted blank at the end of the row.
	fr := F(1.455, row_y, row_d)
	body(fr, 0.45, 0.30, row_d, PAINT_DEVICE)
	face(fr, {0, 0}, 0.40, 0.25, 9, z = 0.001)
	fr = F(1.955, row_y, row_d)
	body(fr, 0.49, 0.30, row_d, PAINT_CABINET)
	rivets(fr, {{-0.22, -0.13}, {0.22, -0.13}, {-0.22, 0.13}, {0.22, 0.13}}, 0)

	// Middle row: speakers with panels above, VU meters, a channel strip.
	for side, i in ([]f32{-1, 1}) {
		sf := F(side * 1.99, 1.66, 0.42)
		b.speakers[i] = sf
		speaker(sf, 0.46, 0.46, 0.42)
		add_prop(.Speaker, i, "SPEAKER", sf, {0, -0.03, 0.01}, {0.2, 0.2, 0.04})
		top := F(side * 1.99, 2.07, 0.34)
		if side < 0 {
			lights_panel(top, 0.44, 0.30, 0.34)
		} else {
			knob_panel(top, 0.44, 0.30, "AUX")
		}
		// the stand under the speaker: narrower and set back, so the cabinet's chamfered
		// corners stand clear of it
		body(F(side * 1.99, 1.385, 0.30), 0.30, 0.07, 0.30, PAINT_DEVICE * 0.7)
	}
	vu_panel(F(-0.53, 1.57, 0.40), 0.38, 0.40, 0.40)

	// Top row fillers, the electrical box with the rain switch.
	knob_panel(F(-2.00, 2.60, 0.36), 0.42, 0.46, "MOD")
	// (no fillers between the top row's TVs: they are 16:9 now and fill the row)
	electrical_box(F(1.97, 2.58, 0.36), 0.50, 0.50, 0.36)

	// The nameplate on the header: a black box, neon lettering, a neon tube border.
	nf := F(0, 3.14, 0.79)
	add_box(K_BLACK, nf * T({0, 0, -0.015}), {1.40, 0.20, 0.03}, 0.006)
	append(&b.signs, Sign_Text{"sign.node", "WAYLAND NODE 07", &ui.font_mono_bold, xf_point(nf, {0, 0, 0.002}), frame_rot(nf), xf_dir(nf, {1, 0, 0}), 0.085, {0.1, 0.85, 1.0}, 5, 0})
	loop := make([dynamic]Vec3, context.temp_allocator)
	for p in circle_points({}, 1, {1, 0, 0}, {0, 1, 0}, 64) {
		q := Vec2{math.sign(p.x) * math.pow(abs(p.x), 0.2), math.sign(p.y) * math.pow(abs(p.y), 0.2)}
		append(&loop, xf_point(nf, {q.x * 0.665, q.y * 0.08, 0.008}))
	}
	for k in 0 ..< len(loop) do add_neon(loop[k], loop[(k + 1) % len(loop)], 0.004, 4, 1)

	// Cables, with plugs where they meet the structure.
	dark := Vec3{0.02, 0.02, 0.022}
	red := Vec3{0.12, 0.015, 0.015}
	blue := Vec3{0.015, 0.03, 0.08}
	cable(arc_point(-2.3, 3.0, 0.80), arc_point(-0.75, 2.98, 0.80), 0.16, 0.012, dark)
	cable(arc_point(-1.9, 3.0, 0.82), arc_point(-1.1, 3.0, 0.82), 0.10, 0.009, red)
	cable(arc_point(0.75, 2.98, 0.80), arc_point(2.3, 3.0, 0.80), 0.18, 0.012, dark)
	cable(arc_point(1.2, 3.0, 0.83), arc_point(2.0, 3.0, 0.83), 0.09, 0.008, blue)
	cable(arc_point(-2.25, 2.25, 0.5), arc_point(-1.75, 2.25, 0.5), 0.06, 0.008, red)
	for i in 0 ..< 4 {
		fi := f32(i)
		drop_cable(arc_point(-2.45, 3.2 - fi * 0.08, 0.3 + fi * 0.08), arc_point(-3.0 - fi * 0.1, 2.0, 0.6 + fi * 0.1), arc_point(-2.75 - fi * 0.12, 0.0, 0.9 + fi * 0.15), 0.010 + fi * 0.002, dark if i % 2 == 0 else red)
		// (down the booth's right side, clear of the drinks machine)
		drop_cable(arc_point(2.45, 3.15 - fi * 0.1, 0.35 + fi * 0.07), arc_point(2.5 + fi * 0.04, 1.6, 0.72), arc_point(2.42 + fi * 0.06, 0.0, 0.95 + fi * 0.1), 0.011, blue if i == 1 else dark)
	}
}

@(private = "file")
cable :: proc(a, b: Vec3, sag, radius: f32, color: Vec3) {
	pts := make([dynamic]Vec3, context.temp_allocator)
	for i in 0 ..= 28 {
		t := f32(i) / 28
		append(&pts, linalg.lerp(a, b, t) - Vec3{0, sag * 4 * t * (1 - t), 0})
	}
	add(Mat_Key{effect = .Metal, kind = 2, color = color}, prim_tube(pts[:], radius, 8), 1)
	for p in ([]Vec3{a, b}) do add_detail(K_DARKMET, prim_box({radius * 3, radius * 3, radius * 3}, 0.002), T(p))
}

@(private = "file")
drop_cable :: proc(a, ctrl, b: Vec3, radius: f32, color: Vec3) {
	pts := make([dynamic]Vec3, context.temp_allocator)
	for i in 0 ..= 36 do append(&pts, bezier2(a, ctrl, b, f32(i) / 36))
	add(Mat_Key{effect = .Metal, kind = 2, color = color}, prim_tube(pts[:], radius, 8), 1)
}

// Where a speaker's drivers sit on its front face.
SPEAKER_WOOFER  :: Vec3{0, -0.045, 0.004}
SPEAKER_WOOFER_SCALE :: 0.84 // the woofer's parts are modelled at 1; it sits well inside the opening
SPEAKER_TWEETER :: Vec3{0, 0.148, 0.004}
SPEAKER_PORTS   :: [2]Vec3{{-0.142, 0.148, 0.004}, {0.142, 0.148, 0.004}}

// A flat plate (normal +z) filling `rect` (x0, y0, x1, y1) around a round hole: a quad
// strip from the hole's edge out to the border along rays from its centre, with rays
// through the four corners so the corners are covered exactly.
@(private = "file")
plate_hole :: proc(rect: [4]f32, c: Vec2, r: f32) -> Builder {
	N :: 48
	angles: [N + 5]f32
	for i in 0 ..< N do angles[i] = f32(i) / N * math.TAU
	corners := [4]Vec2{{rect[0], rect[1]}, {rect[2], rect[1]}, {rect[2], rect[3]}, {rect[0], rect[3]}}
	for k in 0 ..< 4 {
		a := math.atan2(corners[k].y - c.y, corners[k].x - c.x)
		angles[N + k] = a if a >= 0 else a + math.TAU
	}
	slice.sort(angles[:N + 4])
	angles[N + 4] = angles[0] + math.TAU
	b := builder_make()
	size := Vec2{rect[2] - rect[0], rect[3] - rect[1]}
	for a in angles {
		dir := Vec2{math.cos(a), math.sin(a)}
		t := f32(1e9)
		if dir.x > 1e-6 do t = min(t, (rect[2] - c.x) / dir.x)
		if dir.x < -1e-6 do t = min(t, (rect[0] - c.x) / dir.x)
		if dir.y > 1e-6 do t = min(t, (rect[3] - c.y) / dir.y)
		if dir.y < -1e-6 do t = min(t, (rect[1] - c.y) / dir.y)
		for p in ([2]Vec2{c + dir * r, c + dir * t}) {
			append(&b.vertices, Vertex{pos = {p.x, p.y, 0}, normal = {0, 0, 1}, uv = {(p.x - rect[0]) / size.x, (p.y - rect[1]) / size.y}})
		}
	}
	for i in 0 ..< u32(len(angles) - 1) {
		k := i * 2
		append(&b.indices, k, k + 1, k + 3, k, k + 3, k + 2)
	}
	return b
}

// Speaker: an open tolex-covered cabinet with chrome corner caps, a gloss black baffle
// (cut out for the drivers) in a chrome frame, a woofer behind a gasket and screwed trim
// ring with a deep basket behind the cone, a dome tweeter in a flared waveguide and two
// flared bass-reflex ports. The cone, surround, tweeter dome and port glow are moving
// parts (booth_build_draws).
@(private = "file")
speaker :: proc(fr: Mat4, w, h, d: f32) {
	tolex := Mat_Key{effect = .Metal, kind = 2, color = {0.055, 0.05, 0.058}}
	// The cabinet: one rounded shell, not a box. Generous corners, a soft lip round the
	// front, sides that bow out a little, and a body that tapers towards the back.
	cr := min(w, h) * 0.16 // how far the chamfers cut in
	shell := []Contour {
		{half = {w * 0.5 - 0.042, h * 0.5 - 0.042}, radius = cr - 0.04, z = -0.03, hard = true, chamfer = true}, // the recess's floor, round the baffle
		{half = {w * 0.5 - 0.02, h * 0.5 - 0.02}, radius = cr - 0.016, z = -0.006, chamfer = true},        // the opening's edge
		{half = {w * 0.5 - 0.009, h * 0.5 - 0.009}, radius = cr - 0.006, z = 0.004, chamfer = true},        // the lip rolling over
		{half = {w * 0.5 - 0.002, h * 0.5 - 0.002}, radius = cr - 0.001, z = 0.002, chamfer = true},
		{half = {w * 0.5, h * 0.5}, radius = cr, z = -0.01, chamfer = true},
		{half = {w * 0.5 + 0.007, h * 0.5 + 0.004}, radius = cr + 0.006, z = -d * 0.35, chamfer = true}, // the bow
		{half = {w * 0.5 - 0.004, h * 0.5 - 0.006}, radius = cr + 0.004, z = -d * 0.8, chamfer = true},
		{half = {w * 0.42, h * 0.42}, radius = cr * 0.9, z = -d, hard = true, chamfer = true},
	}
	add(tolex, prim_loft(shell, cap_last = true), fr, {})
	append(&booth.occluders, occluder_make(fr * T({0, 0, -d * 0.5}), {w, h, d}))
	// the baffle, recessed: its square corners stay under the opening's sloped walls
	iw, ih := w * 0.5 - 0.04, h * 0.5 - 0.04
	split_y := f32(0.103)
	split_x := f32(0.084)
	baffle := fr * T({0, 0, -0.031})
	add(K_BLACK, plate_hole({-iw, -ih, iw, split_y}, SPEAKER_WOOFER.xy, 0.146 * SPEAKER_WOOFER_SCALE), baffle)
	add(K_BLACK, plate_hole({-iw, split_y, -split_x, ih}, SPEAKER_PORTS[0].xy, 0.033), baffle)
	add(K_BLACK, plate_hole({-split_x, split_y, split_x, ih}, SPEAKER_TWEETER.xy, 0.044), baffle)
	add(K_BLACK, plate_hole({split_x, split_y, iw, ih}, SPEAKER_PORTS[1].xy, 0.033), baffle)
	// a thin chrome trim following the rounded opening
	trim := make([dynamic]Vec3, context.temp_allocator)
	tw_, th_, tr := w * 0.5 - 0.021, h * 0.5 - 0.021, cr - 0.017
	for c in 0 ..< 4 {
		cx := tw_ - tr if c == 0 || c == 3 else -(tw_ - tr)
		cy := th_ - tr if c < 2 else -(th_ - tr)
		a0 := f32(c) * math.PI * 0.5
		for k in 0 ..= 1 { // a chamfer: the two ends of the cut
			a := a0 + f32(k) * math.PI * 0.5
			append(&trim, Vec3{cx + tr * math.cos(a), cy + tr * math.sin(a), 0})
		}
	}
	add_detail(K_CHROME, prim_tube(trim[:], 0.0022, 6, closed = true), fr * T({0, 0, -0.004}))
	// rubber feet
	for sx in ([]f32{-1, 1}) {
		add_detail(K_RUBBER, prim_lathe({{0.018, 0}, {0.018, 0.008}, {0.014, 0.012}, {0, 0.012}}, 16), fr * T({sx * w * 0.3, -h * 0.5 - 0.002, -d * 0.4}) * R({1, 0, 0}, math.PI))
	}
	// woofer: basket, gasket, trim ring and screws
	wf := fr * T(SPEAKER_WOOFER) * S(SPEAKER_WOOFER_SCALE)
	add(K_DARKMET, prim_lathe({{0.146, 0.0}, {0.13, -0.03}, {0.06, -0.07}, {0, -0.075}}, 40), wf * Y2Z())
	add(K_RUBBER, prim_lathe({{0.162, 0.002}, {0.162, 0.005}, {0.143, 0.005}, {0.143, 0.002}}, 48), wf * Y2Z())
	add(K_CHROME, prim_tube(circle_points({}, 0.155, {1, 0, 0}, {0, 1, 0}, 64), 0.0055, 8, closed = true), wf * T({0, 0, 0.006}))
	for k in 0 ..< 8 {
		a := (f32(k) + 0.5) / 8 * math.TAU
		add_detail(K_DARKMET, prim_lathe({{0.0045, 0}, {0.004, 0.003}, {0, 0.004}}, 8), wf * T({0.155 * math.cos(a), 0.155 * math.sin(a), 0.011}) * Y2Z())
	}
	// tweeter: a flared black waveguide with a chrome rim
	tw := fr * T(SPEAKER_TWEETER)
	add(K_BLACK, prim_lathe({{0.045, 0.003}, {0.04, 0.0}, {0.031, -0.006}, {0.023, -0.012}, {0.0, -0.013}}, 40), tw * Y2Z())
	add(K_CHROME, prim_tube(circle_points({}, 0.045, {1, 0, 0}, {0, 1, 0}, 40), 0.0025, 6, closed = true), tw * T({0, 0, 0.004}))
	// bass-reflex ports: flared rubber mouths into dark tubes
	for pc in SPEAKER_PORTS {
		pf := fr * T(pc)
		add(K_RUBBER, prim_lathe({{0.033, 0.004}, {0.031, 0.0}, {0.026, -0.005}, {0.024, -0.012}, {0.024, -0.09}, {0, -0.09}}, 28), pf * Y2Z())
		add(K_CHROME, prim_tube(circle_points({}, 0.034, {1, 0, 0}, {0, 1, 0}, 28), 0.002, 6, closed = true), pf * T({0, 0, 0.004}))
	}
	label(fr, {0, -h * 0.5 + 0.011}, 0.012, 0, text = "夜 AUDIO", font = &ui.font_cjk, z = 0.006) // on the lip, below the woofer
}

// A panel with a 7-segment readout, knobs, toggle switches and a label.
@(private = "file")
knob_panel :: proc(fr: Mat4, w, h: f32, name: string) {
	body(fr, w, h, 0.34, PAINT_DEVICE)
	dh := min(h * 0.2, 0.07)
	face(fr, {0, h * 0.3}, w * 0.72, dh, 6, z = 0.002)
	window_frame(fr, {0, h * 0.3}, w * 0.72, dh, 0.005)
	n := 3 if w > 0.3 else 2
	for k in 0 ..< n do static_knob(fr * T({(f32(k) - f32(n - 1) * 0.5) * w * 0.3, -h * 0.02, 0}) * R({0, 0, 1}, rnd(-2, 2)))
	for k in 0 ..< 2 do toggle(fr * T({(f32(k) - 0.5) * w * 0.4, -h * 0.3, 0}), rnd(-0.5, 0.5))
	label(fr, {-w * 0.5 + 0.04, h * 0.5 - 0.025}, 0.02, 0, text = name, font = &ui.font_mono_bold)
}

// BT LINK: where Bluetooth headphones connect (bluetooth.odin). A fluorescent display shows
// the device the SELECT knob is on and its state; LINK connects or disconnects it (pairing
// a new set first), SCAN searches for sets in pairing mode. Blue LEDs show the link and the
// search, and a neon headphones sign lights while a set is connected.
@(private = "file")
bt_unit :: proc(fr: Mat4, w, h: f32) {
	b := &booth
	b.bt_frame = fr
	body(fr, w, h, 0.34, Vec3{0.06, 0.065, 0.085})
	label(fr, {-w * 0.5 + 0.06, h * 0.5 - 0.024}, 0.02, 0, text = "BT LINK", font = &ui.font_mono_bold)
	// the display: smoked glass over a dot grid, in a chrome frame
	add_box(K_BLACK, fr * T({0, BT_DISPLAY_Y, -0.008}), {BT_DISPLAY_W + 0.02, BT_DISPLAY_H + 0.02, 0.02}, 0.004, occlude = false)
	face(fr, {0, BT_DISPLAY_Y}, BT_DISPLAY_W, BT_DISPLAY_H, 10, z = 0.003, param = {1, 0, 0, 0})
	window_frame(fr, {0, BT_DISPLAY_Y}, BT_DISPLAY_W, BT_DISPLAY_H, 0.006, glass = true)
	// the whole unit: a click from the booth zooms in on it; the controls stand in front
	add_prop(.Bt_Unit, 0, "BT LINK", fr, {0, 0, 0.008}, {w * 0.5, h * 0.5, 0.012})
	// controls, with their legends under them
	add_prop(.Bt_Select, 0, "BLUETOOTH / SELECT", fr, {BT_KNOB_X, BT_CONTROL_Y, 0.015}, {0.025, 0.025, 0.025})
	add_prop(.Bt_Link, 0, "BLUETOOTH / LINK", fr, {BT_LINK_X, BT_CONTROL_Y, 0.01}, {0.018, 0.018, 0.02})
	add_prop(.Bt_Scan, 0, "BLUETOOTH / SCAN", fr, {BT_SCAN_X, BT_CONTROL_Y, 0.01}, {0.018, 0.018, 0.02})
	for c in ([]struct{x: f32, text: string}{{BT_KNOB_X, "SELECT"}, {BT_LINK_X, "LINK"}, {BT_SCAN_X, "SCAN"}}) {
		label(fr, {c.x, BT_CONTROL_Y - 0.042}, 0.013, 0, text = c.text, font = &ui.font_mono_bold)
	}
	rivets(fr * T({0, 0, 0.002}), {{-w * 0.5 + 0.015, h * 0.5 - 0.015}, {w * 0.5 - 0.015, h * 0.5 - 0.015}, {-w * 0.5 + 0.015, -h * 0.5 + 0.015}, {w * 0.5 - 0.015, -h * 0.5 + 0.015}}, 0, 0.004)
}

BT_DISPLAY_Y :: f32(0.035)
BT_DISPLAY_W :: f32(0.39)
BT_DISPLAY_H :: f32(0.105)
BT_CONTROL_Y :: f32(-0.075)
BT_KNOB_X    :: f32(-0.13)
BT_LINK_X    :: f32(0.03)
BT_SCAN_X    :: f32(0.14)
BT_BLUE      :: Vec3{0.15, 0.45, 1.0}

index_of_device :: proc(snap: ^Bt_Snapshot, mac: string) -> int {
	for d, i in snap.devices do if d.mac == mac do return i
	return 0
}

// Zooms the camera in on the BT LINK unit, straight on and close enough that it fills the
// view (like looking into a drawer). Any other flight ends it.
bt_zoom :: proc() {
	b := &booth
	aspect := f32(scene.output.x) / max(f32(scene.output.y), 1)
	tan_v := math.tan(f32(FOV_Y) * 0.5)
	dist := max(0.27 / (tan_v * aspect), 0.19 / tan_v) // the unit (0.45 x 0.30) and a little around it
	eye := xf_point(b.bt_frame, {0, 0.01, dist})
	target := xf_point(b.bt_frame, {0, 0, 0})
	scene_look_at(eye, target)
	b.bt_view = true
}

bt_leave :: proc() {
	booth.bt_view = false
	scene_go_to(-1)
}

bt_view_active :: proc() -> bool {
	return booth.bt_view && scene_looking_at()
}

// The device the SELECT knob is on (the first one when it has gone away).
bt_selected :: proc(snap: ^Bt_Snapshot) -> (Bt_Device, bool) {
	if len(snap.devices) == 0 do return {}, false
	for d in snap.devices do if d.mac == booth.bt_mac do return d, true
	return snap.devices[0], true
}

// A bat-handle toggle switch: hex nut and an angled chrome lever.
@(private = "file")
toggle :: proc(fr: Mat4, tilt: f32) {
	add_detail(K_CHROME, prim_lathe({{0.009, 0}, {0.009, 0.004}, {0.006, 0.006}, {0, 0.006}}, 6), fr * Y2Z())
	add_detail(K_CHROME, prim_lathe({{0.0025, 0}, {0.0022, 0.02}, {0.0035, 0.024}, {0, 0.026}}, 10), fr * R({1, 0, 0}, tilt) * Y2Z())
}

// LIGHTS panel: a big rotary selector for the neon colour scheme (knob and LEDs are live).
@(private = "file")
lights_panel :: proc(fr: Mat4, w, h, d: f32) {
	body(fr, w, h, d, PAINT_DEVICE)
	label(fr, {-w * 0.5 + 0.045, h * 0.5 - 0.03}, 0.022, 0, text = "LIGHTS", font = &ui.font_mono_bold)
	booth.lights_prop = add_prop(.Lights, 0, "LIGHTS", fr, {0, -0.02, 0.02}, {0.05, 0.05, 0.03})
	toggle(fr * T({w * 0.33, -0.08, 0}), 0.4)
	toggle(fr * T({-w * 0.33, -0.08, 0}), -0.4)
}

// Electrical box: a door with hinges, a hazard sticker and the rotary RAIN switch.
@(private = "file")
electrical_box :: proc(fr: Mat4, w, h, d: f32) {
	body(fr, w, h, d, Vec3{0.12, 0.10, 0.06})
	add_box(paint(Vec3{0.14, 0.12, 0.07}), fr * T({0, 0, 0.006}), {w - 0.05, h - 0.05, 0.012}, 0.005, occlude = false)
	add_box(K_CHROME, fr * T({-w * 0.5 + 0.03, 0.12, 0.016}), {0.012, 0.06, 0.012}, 0.003, occlude = false)
	add_box(K_CHROME, fr * T({-w * 0.5 + 0.03, -0.12, 0.016}), {0.012, 0.06, 0.012}, 0.003, occlude = false)
	label(fr, {0.08, 0.12}, 0.11, 1, w = 0.12, z = 0.013)
	label(fr, {0.0, -0.17}, 0.026, 0, text = "RAIN", font = &ui.font_mono_bold, z = 0.013)
	booth.rain_prop = add_prop(.Rain, 0, "RAIN", fr, {0.0, -0.06, 0.03}, {0.045, 0.045, 0.03})
}

// Two analog VU meters behind glass in chrome bezels, four knobs below.
@(private = "file")
vu_panel :: proc(fr: Mat4, w, h, d: f32) {
	body(fr, w, h, d, PAINT_DEVICE)
	dials := [2]struct{numbers: []string, unit, sub: string} {
		{{"0", "50", "100", "150", "200", "250"}, "VOLTS", "AC  CLASS 1.5"},
		{{"0", "1", "2", "3", "4", "5"}, "AMPS", "DC  CLASS 1.5"},
	}
	for i in 0 ..< 2 {
		c := Vec2{(f32(i) - 0.5) * w * 0.48, h * 0.17}
		add_box(K_BLACK, fr * T({c.x, c.y, -0.008}), {w * 0.44, h * 0.42, 0.012}, 0.003, occlude = false)
		booth.vu_faces[i] = face(fr, c, w * 0.42, h * 0.4, 4, color = {0.85, 0.74, 0.5}, z = 0.002)
		booth.faces[booth.vu_faces[i]].texture = meter_dial(dials[i].numbers, dials[i].unit, dials[i].sub)
		window_frame(fr, c, w * 0.42, h * 0.4, 0.007, glass = true)
	}
	for k in 0 ..< 4 do static_knob(fr * T({(f32(k) - 1.5) * w * 0.22, -h * 0.3, 0}) * R({0, 0, 1}, rnd(-2, 2)))
}

// The printing on a panel meter's dial, as a texture whose alpha is ink: the scale's
// numbers inside the arc, the unit, and the maker's small print. The arc itself, its
// ticks and the needle are drawn by the shader (booth.slang device_face kind 4), which
// places the scale on the same circle: its pivot at (0.5, 0.12), radius 0.62, +-0.72 rad.
@(private = "file")
meter_dial :: proc(numbers: []string, unit, sub: string) -> Texture_Handle {
	N :: 512
	img := make([]u32, N * N, context.temp_allocator)
	blit :: proc(img: []u32, f: ^Font, text: string, px, cx, cy: f32) {
		pix, w, h := text_image(f, text, px, 2, context.temp_allocator)
		if pix == nil do return
		x0, y0 := i32(cx) - w / 2, i32(cy) - h / 2
		for y in 0 ..< h {
			for x in 0 ..< w {
				ix, iy := x0 + x, y0 + y
				if ix < 0 || iy < 0 || ix >= N || iy >= N do continue
				a := pix[y * w + x] >> 24
				dst := &img[iy * N + ix]
				if a > dst^ >> 24 do dst^ = a << 24 | a << 16 | a << 8 | a
			}
		}
	}
	// (u, v from the bottom) -> image pixels (rows from the top)
	at :: proc(u, v: f32) -> (f32, f32) { return u * N, (1 - v) * N }
	n := len(numbers)
	for k in 0 ..< n {
		a := -0.72 + 1.44 * f32(k) / f32(max(n - 1, 1))
		x, y := at(0.5 + math.sin(a) * 0.5, 0.12 + math.cos(a) * 0.5)
		blit(img, &ui.font_bold, numbers[k], 30, x, y)
	}
	x, y := at(0.5, 0.36)
	blit(img, &ui.font_bold, unit, 46, x, y)
	x, y = at(0.5, 0.27)
	blit(img, &ui.font_regular, sub, 20, x, y)
	x, y = at(0.5, 0.95)
	blit(img, &ui.font_regular, "WAYLAND INSTRUMENT CO.", 16, x, y)
	tex := texture_create(N, N, opaque = false)
	texture_upload(tex, raw_data(img), N * 4, N, N)
	return tex
}

@(private = "file")
build_neon :: proc() {
	b := &booth
	// Tube A under the header, tube B under the shelf, a tube-A glow under the counter.
	for seg in ([][2]f32{{-1.85, -1.1}, {-1.05, -0.35}, {0.35, 1.05}, {1.1, 1.85}}) {
		neon_tube(arc_point(seg.x, 2.975, 0.74), arc_point(seg.y, 2.975, 0.74), 0.016, 7, 0, flicker = 0.37 if seg.x == 1.1 else 0)
	}
	add_light(arc_point(-1.8, 2.94, 0.85), arc_point(-0.4, 2.94, 0.85), 3.2, 0.8, role = 0)
	add_light(arc_point(0.4, 2.94, 0.85), arc_point(1.8, 2.94, 0.85), 3.2, 0.8, role = 0, flicker = 0.37)
	for i in 0 ..< 4 {
		x0 := -2.1 + f32(i) * 1.05
		neon_tube(arc_point(x0 + 0.04, 2.245, 0.50), arc_point(x0 + 1.01, 2.245, 0.50), 0.010, 6, 1)
	}
	add_light(arc_point(-2.0, 2.2, 0.62), arc_point(2.0, 2.2, 0.62), 2.2, 0.5, role = 1)
	for i in 0 ..< 4 {
		x0 := -2.1 + f32(i) * 1.05
		neon_tube(arc_point(x0 + 0.04, 0.885, 0.82), arc_point(x0 + 1.01, 0.885, 0.82), 0.008, 5, 0, clips = false)
	}
	add_light(arc_point(-2.0, 0.84, 0.95), arc_point(2.0, 0.84, 0.95), 1.8, 0.55, role = 0)
	// the counter neon bouncing back off the wet street onto the drawers
	add_light(arc_point(-2.1, 0.12, 1.5), arc_point(2.1, 0.12, 1.5), 1.6, 0.35, role = 0)

	// Vertical tubes in glass sleeves on the pillars; caged lamps on brackets outside them.
	for side, i in ([]f32{-1, 1}) {
		a := arc_point(side * 2.39, 1.42, 0.79)
		c := arc_point(side * 2.39, 2.32, 0.79)
		fl := f32(0.71) if side > 0 else 0
		add_neon(a, c, 0.012, 6, 0, fl)
		fr := F(side * 2.39, 1.87, 0.79)
		add(K_GLASS, prim_lathe({{0.03, -0.45}, {0.03, 0.45}}, 20), fr)
		for s in ([]f32{-1, 1}) {
			add(K_CHROME, prim_lathe({{0.036, -0.03}, {0.036, 0.03}, {0.02, 0.04}, {0, 0.04}}, 20), fr * T({0, s * 0.46, 0}) * R({1, 0, 0}, 0 if s > 0 else math.PI))
			add_box(K_STEEL, fr * T({0, s * 0.46, -0.03}), {0.03, 0.03, 0.06}, 0.003, occlude = false)
		}
		add_light(a, c, 2.6, 0.8, role = 0, flicker = fl)

		_, lrot, _, _ := arc(side * 2.66, 2.60, 0.52)
		lamp := arc_point(side * 2.66, 2.60, 0.52)
		b.lamps[i] = lamp
		lf := trs(lamp, lrot, 1)
		arm := []Vec3{xf_point(lf, {-side * 0.18, 0.17, -0.1}), xf_point(lf, {-side * 0.06, 0.19, -0.05}), xf_point(lf, {0, 0.17, 0}), xf_point(lf, {0, 0.125, 0})}
		add(K_DARKMET, prim_tube(arm, 0.009, 8), 1)
		add(K_DARKMET, prim_lathe({{0.065, 0.0}, {0.064, 0.012}, {0.03, 0.05}, {0.014, 0.06}, {0, 0.062}}, 24), lf * T({0, 0.065, 0}))
		for k in 0 ..< 8 {
			ang := f32(k) / 8 * math.TAU
			pts := make([dynamic]Vec3, context.temp_allocator)
			for j in 0 ..= 10 {
				t := f32(j) / 10
				rr := 0.064 * math.sin(math.PI * (0.15 + 0.85 * t)) + 0.012
				append(&pts, Vec3{math.cos(ang) * rr, 0.065 - t * 0.16, math.sin(ang) * rr})
			}
			add_detail(K_DARKMET, prim_tube(pts[:], 0.0022, 5), lf)
		}
		for yy in ([]f32{0.02, -0.04}) {
			rr := 0.064 * math.sin(math.PI * (0.15 + 0.85 * (0.065 - yy) / 0.16)) + 0.012
			add_detail(K_DARKMET, prim_tube(circle_points({0, yy, 0}, rr, {1, 0, 0}, {0, 0, 1}, 24), 0.0024, 5, closed = true), lf)
		}
		add_light(lamp, lamp, 3.0, WARM * 0.9, group = .Lamp_L if i == 0 else .Lamp_R)
		add_prop(.Lamp, i, "LAMP", lf, {0, -0.01, 0}, {0.08, 0.1, 0.08})
	}
}

@(private = "file")
build_drawers :: proc() {
	b := &booth
	// drawer front: raised centre panel, chrome bar handle, label holder
	mb: Model_Builder
	mb_add(&mb, paint(PAINT_CABINET * 1.15), prim_box({0.72, 0.235, 0.022}, 0.005), T({0, 0, -0.011}))
	mb_add(&mb, paint(PAINT_CABINET * 1.05), prim_box({0.64, 0.17, 0.008}, 0.004), T({0, 0, 0.002}))
	mb_add(&mb, K_CHROME, prim_tube({{-0.13, 0.04, 0.004}, {-0.13, 0.04, 0.03}, {-0.12, 0.04, 0.038}, {0.12, 0.04, 0.038}, {0.13, 0.04, 0.03}, {0.13, 0.04, 0.004}}, 0.0065, 10))
	mb_add(&mb, K_CHROME, prim_box({0.10, 0.04, 0.004}, 0.0015), T({0, -0.035, 0.007}))
	mb_add(&mb, Mat_Key{effect = .Metal, kind = 3, color = {1, 1, 1}}, prim_panel(0.088, 0.03), T({0, -0.035, 0.0092}))
	b.drawer = mb_finish(&mb, ao = false)
	mb = {}
	mb_add(&mb, K_STEEL, prim_box({0.012, 0.17, 0.5}, 0.002), T({-0.33, -0.01, -0.27}))
	mb_add(&mb, K_STEEL, prim_box({0.012, 0.17, 0.5}, 0.002), T({0.33, -0.01, -0.27}))
	mb_add(&mb, K_STEEL, prim_box({0.67, 0.012, 0.5}, 0.002), T({0, -0.09, -0.27}))
	mb_add(&mb, K_STEEL, prim_box({0.67, 0.17, 0.012}, 0.002), T({0, -0.01, -0.515}))
	b.tray = mb_finish(&mb, ao = false)

	// contents: floppies, cassettes, a coiled cable, a manual
	items := Rng{state = 77}
	for i in 0 ..< 12 {
		mb = {}
		switch i % 4 {
		case 0:
			for k in 0 ..< 7 {
				col := Vec3{rng_range(&items, 0.02, 0.25), rng_range(&items, 0.02, 0.15), rng_range(&items, 0.03, 0.3)}
				mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = col}, prim_box({0.09, 0.09, 0.0033}, 0.001), T({-0.2 + f32(k) * 0.01, -0.035, -0.15 - f32(k) * 0.012}) * R({1, 0, 0}, -0.5))
			}
		case 1:
			for k in 0 ..< 5 {
				mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = {0.05, 0.05, 0.06}}, prim_box({0.1, 0.064, 0.013}, 0.002), T({0.12 - f32(k % 3) * 0.11, -0.077, -0.12 - f32(k / 3) * 0.08}) * R({1, 0, 0}, -math.PI / 2))
			}
		case 2:
			for k in 0 ..< 3 {
				mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.1, 0.01, 0.01}}, prim_tube(circle_points({0.1, -0.075 + f32(k) * 0.009, -0.25}, 0.08 - f32(k) * 0.006, {1, 0, 0}, {0, 0, 1}, 28), 0.0045, 6, closed = true))
			}
		case 3:
			mb_add(&mb, Mat_Key{effect = .Metal, kind = 0, color = {0.25, 0.04, 0.05}}, prim_box({0.21, 0.025, 0.29}, 0.003), T({-0.05, -0.07, -0.25}) * R({0, 1, 0}, 0.2))
		}
		b.drawer_items[i] = mb_finish(&mb, ao = false)
	}

	for side in ([]f32{-1, 1}) {
		for col in 0 ..< 2 {
			for row in 0 ..< 3 {
				idx := (0 if side < 0 else 6) + col * 3 + row
				fr := F(side * (0.99 + f32(col) * 0.77), 0.20 + f32(row) * 0.27, 0.80)
				b.drawers[idx] = fr
				add_box(K_BLACK, fr * T({0, 0, -0.021}), {0.75, 0.255, 0.004}, 0.001, occlude = false)
				add_prop(.Drawer, idx, "DRAWER", fr, {0, 0, 0}, {0.36, 0.12, 0.03})
			}
		}
	}

	// the vent: a frame, angled slats, a fan behind them, the glow behind the fan
	fr := F(0, 0.47, 0.80)
	b.fan_frame = fr
	for s in ([]f32{-1, 1}) {
		add_box(paint(PAINT_CABINET * 1.1), fr * T({s * 0.545, 0, -0.012}), {0.09, 0.74, 0.03}, 0.004)
		add_box(paint(PAINT_CABINET * 1.1), fr * T({0, s * 0.355, -0.012}), {1.0, 0.03, 0.03}, 0.004)
		add_box(K_BLACK, fr * T({s * 0.5, 0, -0.1}), {0.01, 0.68, 0.2}, 0.002, occlude = false)
		add_box(K_BLACK, fr * T({0, s * 0.34, -0.1}), {1.0, 0.01, 0.2}, 0.002, occlude = false)
	}
	add_box(K_BLACK, fr * T({0, 0, -0.2}), {1.0, 0.68, 0.02}, 0.002, occlude = false)
	append(&b.glow_faces, face(fr * T({0, 0, -0.188}), {0, 0}, 0.98, 0.66, 2, color = {1, 0.1, 0.6}, z = 0, extra_w = 1))
	// louvres: thin horizontal blades, open enough to see the fan glowing behind them
	for k in 0 ..< 12 {
		y := -0.30 + f32(k) * 0.055
		add_box(paint(PAINT_CABINET * 0.9), fr * T({0, y, -0.02}) * R({1, 0, 0}, -0.35), {1.0, 0.004, 0.034}, 0.0015, occlude = false)
	}
	add(K_DARKMET, prim_lathe({{0.29, -0.06}, {0.3, -0.05}, {0.3, 0.0}, {0.29, 0.005}}, 48), fr * T({0, 0, -0.1}) * Y2Z())
	add_prop(.Fan, 0, "FAN", fr, {0, 0, 0}, {0.5, 0.35, 0.03})
	add_light(xf_point(fr, {-0.4, 0, 0.1}), xf_point(fr, {0.4, 0, 0.1}), 1.4, 0.5, role = 0, group = .Fan)
}

@(private = "file")
monitor_occluder :: proc(i: int) -> Occluder {
	s := &scene.workspaces[i].screen
	w, h := s.height * s.aspect, s.height
	bar := tv_bar(h)
	top := tv_top_bezel(h)
	return occluder_make(trs(s.pos, s.rot, 1) * T({-bar * 0.5, (top - BEZEL - CHIN) * 0.5, -0.12}), {w + 2 * BEZEL + bar, h + top + BEZEL + CHIN, 0.26})
}

// The CRT model for workspace i: bezel and tapered housing in one loft, a curved glass
// screen, a chin with a power button, LED and channel knob, a name plate, and feet or a
// pedestal down to the surface below.
@(private = "file")
build_monitor :: proc(i: int) {
	b := &booth
	s := &scene.workspaces[i].screen
	slot := BOOTH_SLOTS[i]
	w, h := s.height * s.aspect, s.height
	// the housing: a bezel round the glass, wider on the left where the control bar is
	bar := tv_bar(h)
	top := tv_top_bezel(h) // taller than the others: it carries the strip of bulbs
	bw, bh := w + 2 * BEZEL + bar, h + top + BEZEL + CHIN
	oc := Vec2{-bar * 0.5, (top - BEZEL - CHIN) * 0.5}
	hr := min(0.008, h * 0.02) // the opening's corners: tight, like the windows' (tiling.odin screen_corner)
	depth := 0.36 * (0.6 + 0.4 * h / 0.62)
	mb: Model_Builder
	lip := tv_lip(h)
	bulge := h * TUBE_BULGE // the glass bows out like the phosphor behind it (tiling.odin screen_bulge)
	contours := []Contour {
		// the opening's walls widen going back (an undercut, like a picture frame's), so
		// from in front only the front edge shows: a camera looking into a straight-sided
		// opening sees its inner walls in perspective, as a dark band round the picture
		// The lip follows the glass: the faceplate's edge is level with the screen's plane at
		// the middle of each side and half the bulge further back at the corners, so the
		// opening's edge curves back with it and stands the same small step in front of the
		// picture all the way round (a flat lip leaves deep wells at the corners)
		{half = {w * 0.5 + lip * 0.6 + 0.035, h * 0.5 + lip * 0.6 + 0.035}, radius = hr + lip * 0.4 + 0.035, z = -0.02 - bulge * 0.5},
		{half = {w * 0.5 + lip * 0.6, h * 0.5 + lip * 0.6}, radius = hr + lip * 0.4, z = 0.010, dome = bulge * DOME_OPEN_K2},
		{half = {w * 0.5 + lip, h * 0.5 + lip}, radius = hr + lip * 0.67, z = 0.016, dome = bulge * DOME_OPEN_K2 * 0.6},
		{center = oc, half = {bw * 0.5 - 0.012, bh * 0.5 - 0.012}, radius = 0.03, z = 0.016, hard = true},
		{center = oc, half = {bw * 0.5 - 0.003, bh * 0.5 - 0.003}, radius = 0.035, z = 0.013},
		{center = oc, half = {bw * 0.5, bh * 0.5}, radius = 0.036, z = 0.006},
		{center = oc, half = {bw * 0.5, bh * 0.5}, radius = 0.036, z = -0.05, hard = true},
		{center = oc, half = {bw * 0.5 - 0.01, bh * 0.5 - 0.01}, radius = 0.034, z = -0.06},
		{center = oc + {0, 0.01}, half = {bw * 0.46, bh * 0.44}, radius = 0.05, z = -0.14, hard = true},
		{center = oc + {0, 0.03}, half = {bw * 0.31, bh * 0.3}, radius = 0.06, z = -depth},
	}
	mb_add(&mb, paint(PAINT_HOUSING), prim_loft(contours, cap_last = true))
	glass := prim_panel(w + lip * 1.2, h + lip * 1.2, 32, 24, bulge, dome = true) // fills the opening
	gb := builder_make()
	builder_merge(&gb, glass, T({0, 0, 0.002 - bulge})) // its apex stays 2 mm in front of the screen plane
	b.glass[i] = builder_mesh(&gb)

	cy := -h * 0.5 - (BEZEL + CHIN) * 0.5 - 0.006
	mb_add(&mb, K_DARKMET, prim_lathe({{0.016, 0}, {0.016, 0.002}, {0.012, 0.003}, {0, 0.003}}, 20), T({w * 0.5 - 0.02, cy, 0.016}) * Y2Z())
	mb_add(&mb, K_CHROME, prim_box({0.075, 0.018, 0.002}, 0.0008), T({-w * 0.5 + 0.045, cy, 0.017}))
	for k in 0 ..< 7 {
		mb_add(&mb, K_BLACK, prim_box({0.012, 0.004, 0.09}, 0.0015), T({oc.x + (f32(k) - 3) * bw * 0.07, oc.y + bh * 0.5 - 0.004, -0.12}) * R({1, 0, 0}, 0.25))
	}
	bottom := s.pos.y + oc.y - bh * 0.5
	gap := bottom - slot.rest
	if gap > 0.03 {
		mb_add(&mb, K_STEEL, prim_box({bw * 0.5, gap, 0.26}, 0.006), T({oc.x, oc.y - bh * 0.5 - gap * 0.5, -0.16}))
		mb_add(&mb, K_STEEL, prim_box({bw * 0.62, 0.012, 0.3}, 0.004), T({oc.x, oc.y - bh * 0.5 - gap + 0.006, -0.16}))
	} else if gap > 0.002 {
		for sx in ([]f32{-1, 1}) {
			mb_add(&mb, K_RUBBER, prim_box({0.05, gap, 0.05}, 0.004), T({oc.x + sx * bw * 0.32, oc.y - bh * 0.5 - gap * 0.5, -0.12}))
		}
	}
	tv_controls_build(&mb, i, w, h)
	world := trs(s.pos, s.rot, 1)
	mb_finish_baked(&mb, world, &b.monitor[i])

	label(world * T({-w * 0.5 + 0.045, cy, 0.0185}), {0, 0}, 0.011, 0, text = fmt.tprintf("NODE-%02d", i + 1), font = &ui.font_mono_bold, z = 0)
	add_prop(.Monitor_Power, i, fmt.aprintf("%02d %s / POWER", i + 1, slot.name), 1, {w * 0.5 - 0.02, cy, 0.022}, {0.016, 0.016, 0.012}, screen = i)
	add_prop(.Monitor_Channel, i, fmt.aprintf("%02d %s / CHANNEL", i + 1, slot.name), 1, {w * 0.5 - 0.1, cy, 0.024}, {0.018, 0.018, 0.016}, screen = i)
}

// ---------------------------------------------------------------------------- the TV's controls
//
// Every CRT carries its workspace's state on its own frame, in a strip above the glass
// and a bar down its left side, so that docked (the camera keeps them in view, see
// tiling.odin dock_frame) they are your status bar, and from the overview every TV tells
// you about its workspace.
//
//   top     a name plate (click: back to the booth), a row of marquee bulbs, one per
//           workspace (lit: the one you are on; glowing: it has windows; click one to
//           change channel), and a red LED clock
//           the window count, and a vacuum-fluorescent display with the focused
//           window's title (and messages)
//   left    a thin bar, its legends written top to bottom: three jewel lamps for the
//           layout (click one to pick it), two knobs, MODE (plain or CRT) and DOT (the
//           CRT's pixel size), and the GLARE button (the glass's reflections: full, low, off)
//
// Everything is sized from the glass height, so the strips look alike on every TV.

// The sloped lip between the glass and the bezel's face (m).
tv_lip :: proc(h: f32) -> f32 {
	return 0.008 * clamp(h / 0.42, 0.6, 1)
}

// The height of a strip of controls (m).
tv_band :: proc(h: f32) -> f32 {
	return max(0.07 * h, 0.014)
}

// How much frame the docked camera keeps in view above and below the glass (m), at the
// depth of the frame's face (TV_FACE_Z in front of the glass).
tv_frame_strip :: proc(h: f32) -> f32 {
	return tv_lip(h) * 0.6 + 0.002 + tv_band(h) + 0.004 // the strip, and the housing's edge just past it
}

// Centre height (local y) of the top strip; the bottom strip is its mirror.
@(private = "file")
tv_strip_y :: proc(h: f32) -> f32 {
	return h * 0.5 + tv_lip(h) * 0.6 + 0.002 + tv_band(h) * 0.5 // right above the opening
}

// Where the TV's controls sit (local x, y on the frame), shared by building and drawing.
// The top strip carries the name plate, the window count, the bulbs and the channel
// readout. A thin bar down the left side is a vertical title bar: the app's icon and the
// focused window's title written top to bottom, and under it the layout lamps and the
// MODE, DOT and GLARE controls, each showing its setting.
@(private = "file")
Tv_Layout_Spots :: struct {
	plate_x, plate_w:    f32,
	count_x:             f32,
	bulb_x0, bulb_gap:   f32,
	bulb_r:              f32,
	clock_x, clock_w:    f32,
	// the left bar (sized from its width u)
	bar_x, bar_w:        f32,
	icon_y, icon_s:      f32,
	title_top, title_bottom: f32, // the title display's extent
	lamp_y0, lamp_step:  f32,
	mode_y, dot_y:       f32,
	glare_y:             f32,
	knob_r:              f32,
	legend_h:            f32, // letter height of the bar's text (across the bar)
}

@(private = "file")
tv_spots :: proc(w, h: f32) -> Tv_Layout_Spots {
	bd := tv_band(h)
	lip := tv_lip(h)
	p: Tv_Layout_Spots
	u := tv_bar(h)
	p.bar_w = u
	p.bar_x = -w * 0.5 - lip - u * 0.5
	// top strip, left to right
	p.plate_w = bd * 3.0
	p.plate_x = p.bar_x - u * 0.5 + bd * 0.1 + p.plate_w * 0.5
	p.count_x = p.plate_x + p.plate_w * 0.5 + bd * 0.6
	p.bulb_r = bd * 0.36
	p.bulb_gap = bd * 0.95
	p.bulb_x0 = -p.bulb_gap * f32(MAX_WORKSPACES - 1) * 0.5
	p.clock_w = bd * 2.6
	p.clock_x = w * 0.5 - bd * 0.3 - p.clock_w * 0.5
	// the bar, from the bottom up: GLARE, DOT and MODE (a knob over its setting), the
	// three layout lamps; the icon at the top and the title filling what is left between
	p.knob_r = u * 0.3
	p.legend_h = u * 0.36
	block := u * 1.85
	p.glare_y = -h * 0.5 + u * 1.15
	p.dot_y = p.glare_y + block
	p.mode_y = p.dot_y + block
	p.lamp_step = u * 1.05
	p.lamp_y0 = p.mode_y + u * 0.75 + p.lamp_step * 3 // the top lamp
	p.icon_s = u * 0.62 // the icon's little screen (the icon itself is a little smaller)
	p.icon_y = h * 0.5 - u * 0.25 - p.icon_s * 0.5
	p.title_top = p.icon_y - p.icon_s * 0.5 - u * 0.2
	p.title_bottom = p.lamp_y0 + u * 0.55
	return p
}

// The width of the control bar down a TV's left side (m).
tv_bar :: proc(h: f32) -> f32 {
	return max(h * 0.06, 0.013)
}

// The bezel above the glass: tall enough for the strip of bulbs (m).
tv_top_bezel :: proc(h: f32) -> f32 {
	return max(BEZEL, tv_lip(h) * 0.6 + 0.002 + tv_band(h) + 0.025) // reaches past the top of the docked view
}

// How much of the TV the docked camera keeps in view around the glass, at the depth of
// the frame's face: left (the control bar), right, top (the strip of bulbs) and bottom
// (just past the glass: the chin below stays out of the way).
tv_dock_frame :: proc(w, h: f32) -> (left, right, top, bottom: f32) {
	lip := tv_lip(h)
	left = w * 0.5 + lip + tv_bar(h) + 0.006
	right = w * 0.5 + lip + 0.006
	top = h * 0.5 + tv_frame_strip(h)
	bottom = h * 0.5 + lip + 0.004
	return
}

// The fixed parts: the plate, chrome bulb sockets and lamp bezels, the display windows'
// frames. The model is in the monitor's local space (glass centre, +z towards you).
@(private = "file")
tv_controls_build :: proc(mb: ^Model_Builder, i: int, w, h: f32) {
	bd := tv_band(h)
	p := tv_spots(w, h)
	yt := tv_strip_y(h)
	z := f32(0.016)
	// name plate: brushed aluminium on two rivets
	mb_add(mb, K_CHROME, prim_box({p.plate_w, bd * 0.72, 0.0016}, 0.0006), T({p.plate_x, yt, z + 0.0008}))
	for sx in ([]f32{-1, 1}) {
		mb_add(mb, K_DARKMET, prim_lathe({{bd * 0.06, 0}, {bd * 0.05, bd * 0.03}, {0, bd * 0.04}}, 10), T({p.plate_x + sx * (p.plate_w * 0.5 - bd * 0.14), yt, z + 0.0016}) * Y2Z())
	}
	// bulb sockets: a brass screw base in a dark collar
	for k in 0 ..< MAX_WORKSPACES {
		x := p.bulb_x0 + f32(k) * p.bulb_gap
		r := p.bulb_r
		mb_add(mb, K_RUBBER, prim_lathe({{r * 1.2, 0}, {r * 1.2, r * 0.12}, {r * 1.05, r * 0.2}, {r * 0.8, r * 0.2}}, 20), T({x, yt, z}) * Y2Z())
		mb_add(mb, K_BRASS, prim_lathe({{r * 0.62, r * 0.15}, {r * 0.62, r * 0.25}, {r * 0.54, r * 0.31}, {r * 0.62, r * 0.38}, {r * 0.54, r * 0.44}, {r * 0.62, r * 0.51}, {r * 0.52, r * 0.58}, {r * 0.48, r * 0.6}}, 16), T({x, yt, z}) * Y2Z())
	}
	// display windows: a chrome bezel around each
	bezel :: proc(mb: ^Model_Builder, x, y, w, h, z: f32) {
		t := min(w, h) * 0.09 // from the narrow side: the bar's tall title display too
		mb_add(mb, K_DARKMET, prim_box({w + 2 * t, t, 0.002}, 0.0006), T({x, y + h * 0.5 + t * 0.5, z + 0.001}))
		mb_add(mb, K_DARKMET, prim_box({w + 2 * t, t, 0.002}, 0.0006), T({x, y - h * 0.5 - t * 0.5, z + 0.001}))
		mb_add(mb, K_DARKMET, prim_box({t, h, 0.002}, 0.0006), T({x - w * 0.5 - t * 0.5, y, z + 0.001}))
		mb_add(mb, K_DARKMET, prim_box({t, h, 0.002}, 0.0006), T({x + w * 0.5 + t * 0.5, y, z + 0.001}))
	}
	bezel(mb, p.clock_x, yt, p.clock_w, bd * 0.74, z)
	bezel(mb, p.count_x, yt, bd * 0.9, bd * 0.66, z)
	// the bar: the icon's little screen and the title display's window, jewel lamp bezels
	bezel(mb, p.bar_x, p.icon_y, p.icon_s, p.icon_s, z)
	bezel(mb, p.bar_x, (p.title_top + p.title_bottom) * 0.5, p.bar_w * 0.8, p.title_top - p.title_bottom, z)
	for l in 0 ..< 3 {
		y := p.lamp_y0 - f32(l) * p.lamp_step
		r := p.bar_w * 0.12
		mb_add(mb, K_CHROME, prim_lathe({{r * 1.6, 0}, {r * 1.6, r * 0.3}, {r * 1.2, r * 0.45}, {r * 1.05, r * 0.3}}, 16), T({p.bar_x, y, z}) * Y2Z())
	}

	slot := BOOTH_SLOTS[i]
	add_prop(.Tv_Plate, i, fmt.aprintf("%02d %s / NAME PLATE", i + 1, slot.name), 1, {p.plate_x, yt, z + 0.004}, {p.plate_w * 0.5, bd * 0.4, 0.008}, screen = i)
	for k in 0 ..< MAX_WORKSPACES {
		x := p.bulb_x0 + f32(k) * p.bulb_gap
		add_prop(.Tv_Bulb, k, fmt.aprintf("%02d %s / BULB %d · %s", i + 1, slot.name, k + 1, BOOTH_SLOTS[k].name), 1, {x, yt, z + 0.004}, {p.bulb_gap * 0.5, bd * 0.5, 0.01}, screen = i)
	}
	names := [3]string{"DWINDLE", "MASTER", "FLOATING"}
	for l in 0 ..< 3 {
		y := p.lamp_y0 - f32(l) * p.lamp_step
		add_prop(.Tv_Layout, l, fmt.aprintf("%02d %s / LAYOUT %s", i + 1, slot.name, names[l]), 1, {p.bar_x, y - p.bar_w * 0.15, z + 0.004}, {p.bar_w * 0.5, p.lamp_step * 0.5, 0.01}, screen = i)
	}
	knob_half := Vec3{p.bar_w * 0.5, p.bar_w * 0.85, 0.012}
	add_prop(.Tv_Mode, i, fmt.aprintf("%02d %s / MODE", i + 1, slot.name), 1, {p.bar_x, p.mode_y - p.bar_w * 0.35, z + 0.006}, knob_half, screen = i)
	add_prop(.Tv_Dot, i, fmt.aprintf("%02d %s / DOT", i + 1, slot.name), 1, {p.bar_x, p.dot_y - p.bar_w * 0.35, z + 0.006}, knob_half, screen = i)
	add_prop(.Tv_Glare, i, fmt.aprintf("%02d %s / GLARE", i + 1, slot.name), 1, {p.bar_x, p.glare_y - p.bar_w * 0.35, z + 0.006}, knob_half, screen = i)
}

// The prop of `kind` and `index` on monitor `screen`: how hovered it is.
@(private = "file")
tv_hover :: proc(kind: Prop_Kind, index, screen: int) -> f32 {
	for &p in booth.props do if p.kind == kind && p.index == index && p.screen == screen do return p.hover
	return 0
}

// Emissive text on a monitor's frame: `x`, `y` in its local space.
@(private = "file")
tv_text :: proc(out: ^[dynamic]Draw, s: ^Screen, id: string, font: ^Font, text: string, px: f32, x, y, height: f32, align: Align, color: Vec3, intensity: f32, mode: f32 = 2) {
	world_text(out, id, font, text, px, s.pos + s.right * x + s.up * y + s.normal * 0.0185, s.rot, s.right, height, align, color, intensity, mode, 0)
}

// The same, written top to bottom (the letters turned a quarter clockwise), starting at
// `x`, `y`: the legends in a TV's thin control bar. The capitals are centred on `x` (not
// the line box, whose descender room would push them off the lamp or knob above).
@(private = "file")
tv_text_down :: proc(out: ^[dynamic]Draw, s: ^Screen, id: string, font: ^Font, text: string, px: f32, x, y, height: f32, color: Vec3, intensity: f32, mode: f32 = 1) {
	rot := s.rot * quat_axis_angle({0, 0, 1}, -math.PI / 2)
	letter_up := linalg.mul(rot, Vec3{0, 1, 0}) // the way the letters' tops point
	origin := s.pos + s.right * x + s.up * y + s.normal * 0.0185 - letter_up * (font_caps_shift(font) * height)
	world_text(out, id, font, text, px, origin, rot, -s.up, height, .Left, color, intensity, mode, 0)
}

VFD_CYAN  :: Vec3{0.35, 1.0, 0.82}

// The GLARE button's settings: how much the glass reflects.
GLARE_STEP :: f32(0.05) // one click (or wheel notch) of the GLARE knob

// Turns a TV's GLARE knob by `steps` clicks, 0..100%.
screen_step_glare :: proc(s: ^Screen, steps: int) {
	s.glare = clamp(math.round((s.glare + f32(steps) * GLARE_STEP) * 100) / 100, 0, 1)
	osd_show(fmt.tprintf("GLARE %d%%", int(math.round(s.glare * 100))))
}
LED_RED   :: Vec3{1.0, 0.07, 0.03}
BULB_WARM :: Vec3{1.0, 0.56, 0.22}
LAMP_AMBER :: Vec3{1.0, 0.42, 0.05}

// The moving and glowing parts of a TV's controls, from the workspace's state.
@(private = "file")
tv_controls_draw :: proc(solid, trans, glow: ^[dynamic]Draw, ws: ^Workspace, i: int, world: Mat4, power: f32) {
	b := &booth
	s := &ws.screen
	w, h := s.height * s.aspect, s.height
	bd := tv_band(h)
	p := tv_spots(w, h)
	yt := tv_strip_y(h)
	z := f32(0.016)
	on := power > 0.5

	// the name plate's engraving
	append(solid, Draw {
		mesh = &scene.quad, model = world * T({p.plate_x, yt, z + 0.0017}) * S({p.plate_w * 0.8, bd * 0.42, 1}),
		color = {1, 1, 1, 1}, texture = ui_text_texture(fmt.tprintf("tv.plate.%d", i), &ui.font_mono_bold, fmt.tprintf("%02d %s", i + 1, ws.name), 64).texture,
		effect = .Metal, opacity = 1, extra = {3, 0, 0}, uv_rect = {4, 0, 0, 0}, highlight = tv_hover(.Tv_Plate, i, i),
	})

	// bulbs: the filament glows from dull red to orange-white as it heats, light fills the
	// glass around it, and the globe catches the booth's reflections
	for k in 0 ..< MAX_WORKSPACES {
		x := p.bulb_x0 + f32(k) * p.bulb_gap
		heat := b.bulb_heat[k] * power
		hv := tv_hover(.Tv_Bulb, k, i)
		r := p.bulb_r
		m := world * T({x, yt, z}) * S({r, r, r})
		if heat > 0.03 {
			col := linalg.lerp(Vec3{1.0, 0.18, 0.02}, BULB_WARM, min(heat * 1.3, 1))
			append(solid, Draw{mesh = &b.filament, model = m, color = {col.r, col.g, col.b, 1}, effect = .Neon, intensity = 0.5 + heat * heat * 16, opacity = 1, highlight = hv})
			// light filling the glass, and a soft halo around it
			centre := xf_point(world, {x, yt, z + r * 1.75})
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(centre, Vec2(r * 2.4)), color = {col.r, col.g * 0.85, col.b * 0.6, 1},
				effect = .Glow, intensity = heat * 3.5, opacity = 1, blend = .Additive, no_depth_write = true,
			})
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(centre, Vec2(r * (5 + 3 * heat))), color = {col.r, col.g * 0.7, col.b * 0.4, 1},
				effect = .Glow, intensity = heat * 0.9, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		} else {
			append(solid, key_draw(K_DARKMET, &b.filament, m, hv))
		}
		append(trans, key_draw(K_GLASS, &b.globe, m, hv))
	}

	// the clock: a seven-segment LED readout behind smoked red glass, the colon blinking
	// (booth.slang device_face kind 15 draws the segments)
	{
		now := local_time_string("%H%M")
		hh := f32((int(now[0]) - '0') * 10 + int(now[1]) - '0')
		mm := f32((int(now[2]) - '0') * 10 + int(now[3]) - '0')
		colon := f32(1) if math.mod(scene.time, 1) < 0.5 else 0
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.clock_x, yt, z + 0.0012}) * S({p.clock_w, bd * 0.74, 1}),
			color = {0.05, 0.004, 0.003, 1}, effect = .Device, opacity = 1, extra = {15, 0, 0},
			uv_rect = {hh, mm, colon, 1 if on else 0},
		})
	}

	// the bar: layout lamps, each with its letter under it
	letters := [3]string{"D", "M", "F"}
	legend := Vec3{0.9, 0.85, 0.8}
	// the legends: small, like the printing on a set's case (the panel face is wide, so a
	// little smaller than the old mono lettering keeps "100%" on the bar)
	lh := p.legend_h * 0.8 * font_caps_height(&ui.font_mono_bold) / font_caps_height(&ui.font_panel)
	for l in 0 ..< 3 {
		y := p.lamp_y0 - f32(l) * p.lamp_step
		lit := on && int(s.layout) == l
		hv := tv_hover(.Tv_Layout, l, i)
		m := world * T({p.bar_x, y, z + 0.0004}) * Y2Z() * S(p.bar_w * 0.12 / 0.0045)
		append(solid, Draw{mesh = &b.led, model = m, color = {LAMP_AMBER.r, LAMP_AMBER.g, LAMP_AMBER.b, 1}, effect = .Neon, intensity = 7 if lit else 0.25, opacity = 1, highlight = hv})
		if on do tv_text_down(glow, s, fmt.tprintf("tv.lay.%d.%d", i, l), &ui.font_panel, letters[l], 48, p.bar_x, y - p.bar_w * 0.26, lh * 0.9, legend, 0.45 + 0.3 * hv + (0.4 if lit else 0))
	}

	// top strip: the window count, right of the name plate
	{
		count := min(ws_window_count(ws), 99)
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.count_x, yt, z + 0.0012}) * S({bd * 0.9, bd * 0.66, 1}),
			color = {0.003, 0.03, 0.006, 1}, effect = .Device, opacity = 1, extra = {11, 0, 0}, uv_rect = {0.2, 1, 0.3, 0.6 if on else 0.1},
		})
		if on do tv_text(glow, s, fmt.tprintf("tv.count.%d", i), &ui.font_mono_bold, fmt.tprintf("%02d", count), 48, p.count_x, yt, bd * 0.48, .Center, {0.25, 1.0, 0.35}, 2.4)
	}

	// the bar's title display: the app's icon on top, then the focused window's title (or
	// a message on the TV you are on) written top to bottom on a vacuum-fluorescent
	// strip; a title too long to fit scrolls through it a character at a time
	{
		th := p.title_top - p.title_bottom
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.bar_x, (p.title_top + p.title_bottom) * 0.5, z + 0.0012}) * S({p.bar_w * 0.8, th, 1}),
			color = {0.003, 0.02, 0.018, 1}, effect = .Device, opacity = 1, extra = {11, 0, 0}, uv_rect = {VFD_CYAN.r, VFD_CYAN.g, VFD_CYAN.b, 0.6 if on else 0.1},
		})
		fw := ws_focused_window(ws)
		// the icon on its own little CRT: dark glass when there is nothing to show
		icon := app_icon_texture(window_app_id(fw)) if on else {}
		append(solid, Draw {
			mesh = &scene.quad, model = world * T({p.bar_x, p.icon_y, z + 0.0012}) * S({p.icon_s, p.icon_s, 1}),
			color = {1, 1, 1, 1}, texture = icon, effect = .Metal, extra = {14, 1 if icon != {} else 0, 0}, opacity = 1,
		})
		if on {
			text := ""
			color := VFD_CYAN
			toast_msg, toast_until, toast_error := toast_state()
			if i == scene.current && scene.time < toast_until && toast_msg != "" {
				text = strings.to_upper(toast_msg, context.temp_allocator)
				if toast_error do color = {1.0, 0.4, 0.15}
			} else if title := window_title(fw); title != "" {
				text = title
			} else {
				mod := strings.to_upper(scene.mod_name, context.temp_allocator)
				text = fmt.tprintf("NO SIGNAL  %s+Q TERMINAL  %s+D LAUNCHER", mod, mod)
			}
			height := p.bar_w * 0.42
			fit := max(int((th - p.bar_w * 0.2) / (height * 0.6)), 4)
			runes := utf8.string_to_runes(text, context.temp_allocator)
			if len(runes) > fit {
				loop := make([dynamic]rune, context.temp_allocator)
				append(&loop, ..runes)
				for _ in 0 ..< 4 do append(&loop, ' ')
				start := int(scene.time * 5) % len(loop)
				shown := make([dynamic]rune, context.temp_allocator)
				for c in 0 ..< fit do append(&shown, loop[(start + c) % len(loop)])
				text = utf8.runes_to_string(shown[:], context.temp_allocator)
			}
			tv_text_down(glow, s, fmt.tprintf("tv.vfd.%d", i), &ui.font_vfd, text, 48, p.bar_x, p.title_top - p.bar_w * 0.1, height, color, 2.0, 2)
		}
	}

	// the bar: MODE and DOT knobs and the GLARE button, each with its setting running
	// down underneath. The knobs are low (a third of their height) so they read as dials.
	{
		mode := 1 if s.effect == .CRT else 0
		ks := p.knob_r / 0.014
		draw_model(solid, trans, &b.knob_s, world * T({p.bar_x, p.mode_y, z}) * R({0, 0, 1}, -b.mode_turn[i]) * S({ks, ks, ks * 0.35}), tv_hover(.Tv_Mode, i, i))
		draw_model(solid, trans, &b.knob_s, world * T({p.bar_x, p.dot_y, z}) * R({0, 0, 1}, -b.dot_turn[i]) * S({ks, ks, ks * 0.35}), tv_hover(.Tv_Dot, i, i))
		draw_model(solid, trans, &b.knob_s, world * T({p.bar_x, p.glare_y, z}) * R({0, 0, 1}, -(s.glare * 2 - 1) * 2.2 - math.sin(b.glare_press[i] * math.PI) * 0.1) * S({ks, ks, ks * 0.35}), tv_hover(.Tv_Glare, i, i))
		if on {
			modes := [2]string{"PLN", "CRT"}
			dot := fmt.tprintf("%dX", clamp(s.dot, 1, MAX_DOT)) if s.effect == .CRT else "--"
			below := p.knob_r + p.bar_w * 0.12
			tv_text_down(glow, s, fmt.tprintf("tv.mode.%d", i), &ui.font_panel, modes[mode], 48, p.bar_x, p.mode_y - below, lh, legend, 0.6 + 0.4 * tv_hover(.Tv_Mode, i, i))
			tv_text_down(glow, s, fmt.tprintf("tv.dot.%d", i), &ui.font_panel, dot, 48, p.bar_x, p.dot_y - below, lh, legend, 0.6 + 0.4 * tv_hover(.Tv_Dot, i, i))
			tv_text_down(glow, s, fmt.tprintf("tv.glare.%d", i), &ui.font_panel, fmt.tprintf("%d%%", int(math.round(s.glare * 100))), 48, p.bar_x, p.glare_y - below, lh, legend, 0.6 + 0.4 * tv_hover(.Tv_Glare, i, i))
		}
	}
}

// An old TV lying on the street, still showing static.
@(private = "file")
build_floor_tv :: proc() {
	b := &booth
	b.tv_style = 6
	w, h := f32(0.3), f32(0.23)
	b.tv_frame = trs({-2.85, 0.19, 1.75}, quat_axis_angle({0, 1, 0}, 0.55) * quat_axis_angle({0, 0, 1}, 0.07), 1)
	mb: Model_Builder
	contours := []Contour {
		{half = {w * 0.5, h * 0.5}, radius = 0.03, z = -0.012},
		{half = {w * 0.5 + 0.012, h * 0.5 + 0.012}, radius = 0.036, z = 0.014},
		{half = {w * 0.5 + 0.05, h * 0.5 + 0.05}, radius = 0.04, z = 0.016, hard = true},
		{half = {w * 0.5 + 0.055, h * 0.5 + 0.055}, radius = 0.045, z = 0.005},
		{half = {w * 0.5 + 0.055, h * 0.5 + 0.055}, radius = 0.045, z = -0.15, hard = true},
		{half = {w * 0.3, h * 0.3}, radius = 0.05, z = -0.32},
	}
	mb_add(&mb, paint({0.16, 0.13, 0.09}), prim_loft(contours, cap_last = true))
	mb_add(&mb, K_CHROME, prim_tube({{-0.04, h * 0.5 + 0.05, -0.1}, {-0.12, h * 0.5 + 0.3, -0.12}}, 0.0025, 6))
	mb_add(&mb, K_CHROME, prim_tube({{0.04, h * 0.5 + 0.05, -0.1}, {0.15, h * 0.5 + 0.26, -0.08}}, 0.0025, 6))
	mb_add(&mb, K_RUBBER, prim_box({0.3, 0.02, 0.25}, 0.004), T({0, -h * 0.5 - 0.065, -0.12}))
	mb_finish_baked(&mb, b.tv_frame, &b.tv)
	gb := builder_make()
	builder_merge(&gb, prim_panel(w, h, 12, 9, 0.01), T({0, 0, -0.008}))
	b.tv_glass = builder_mesh(&gb)
	add_prop(.Floor_TV, 0, "BROKEN TV", b.tv_frame, {0, 0, -0.1}, {0.21, 0.19, 0.18})
}

@(private = "file")
build_alley :: proc() {
	b := &booth
	facade :: proc(center, size: Vec3, seed: f32) {
		append(&booth.faces, Draw {
			mesh = &booth.box, model = trs(center, 1, size), effect = .Facade, opacity = 1, extra = {0, seed, 0},
		})
		append(&booth.occluders, occluder_make(trs(center, 1, 1), size))
	}
	facade({-9.2, 15, 1}, {12, 30, 26}, 1)
	facade({9.4, 15, 1}, {12, 30, 26}, 2)
	facade({0, 15, -8.6}, {40, 30, 12}, 3)

	// Drain pipes with bands, wall brackets and an outlet bend.
	pipe :: proc(x, z, wall: f32) {
		out := f32(1) if x < 0 else -1
		add(K_STEEL, prim_tube({{x, 7.5, z}, {x, 0.32, z}, {x + out * 0.1, 0.14, z}, {x + out * 0.22, 0.1, z}}, 0.055, 14), 1)
		for y in ([]f32{0.9, 2.1, 3.3, 4.5, 5.7}) {
			add(K_DARKMET, prim_tube(circle_points({x, y, z}, 0.062, {1, 0, 0}, {0, 0, 1}, 20), 0.008, 6, closed = true), 1)
			add_box(K_DARKMET, T({(x + wall) * 0.5, y, z}), {abs(wall - x), 0.03, 0.02}, 0.003, occlude = false)
		}
	}
	pipe(-3.09, 2.3, -3.2)
	pipe(3.29, 1.4, 3.4)

	// Wall AC units with a round fan grille.
	ac :: proc(pos: Vec3, facing: f32) {
		fr := trs(pos, quat_axis_angle({0, 1, 0}, facing), 1)
		add_box(paint({0.16, 0.16, 0.15}), fr * T({0, 0, -0.2}), {0.8, 0.55, 0.4}, 0.012)
		face(fr, {0.12, 0}, 0.42, 0.42, 9, color = {0.14, 0.14, 0.13}, z = 0.001)
		add(K_DARKMET, prim_tube(circle_points({0.12, 0, 0.004}, 0.215, {1, 0, 0}, {0, 1, 0}, 32), 0.006, 6, closed = true), fr)
	}
	ac({-2.8, 3.4, 3.2}, math.PI / 2)
	ac({3.0, 2.7, 3.6}, -math.PI / 2)

	// Stacked crates beside the booth.
	crate :: proc(pos: Vec3, size: Vec3, yaw: f32, col: Vec3) {
		fr := trs(pos, quat_axis_angle({0, 1, 0}, yaw), 1)
		add_box(paint(col), fr, size, 0.012)
		for k in 0 ..< 3 {
			add_box(paint(col * 0.8), fr * T({0, (f32(k) - 1) * size.y * 0.35, 0}), {size.x + 0.01, 0.025, size.z + 0.01}, 0.004, occlude = false)
		}
	}
	// (they are loose objects now: see booth_physics_init)
	_ = crate

	// String lights across the alley.
	a, c := Vec3{-3.2, 4.9, 2.6}, Vec3{3.4, 4.7, 2.2}
	pts := make([dynamic]Vec3, context.temp_allocator)
	for k in 0 ..= 32 {
		t := f32(k) / 32
		append(&pts, linalg.lerp(a, c, t) - Vec3{0, 0.55 * 4 * t * (1 - t), 0})
	}
	add(K_RUBBER, prim_tube(pts[:], 0.006, 6), 1)
	for k in 1 ..< 12 {
		t := f32(k) / 12
		append(&b.string_bulbs, linalg.lerp(a, c, t) - Vec3{0, 0.55 * 4 * t * (1 - t) + 0.035, 0})
	}
	add_light(a + {0.5, -0.4, 0}, c + {-0.5, -0.4, 0}, 4, WARM * 0.5)

	// Neon signs: a vertical blade sign on each wall and a big one above the booth.
	blade :: proc(x, y, z: f32, chars: []string, color: Vec3, flicker: f32, id: string) {
		h := f32(len(chars)) * 0.42 + 0.2
		add_box(K_BLACK, T({x, y, z}), {0.5, h, 0.08}, 0.01)
		cs := []Vec3{{-0.22, -h * 0.5 + 0.03, 0.045}, {0.22, -h * 0.5 + 0.03, 0.045}, {0.22, h * 0.5 - 0.03, 0.045}, {-0.22, h * 0.5 - 0.03, 0.045}}
		for k in 0 ..< 4 do add_neon(Vec3{x, y, z} + cs[k], Vec3{x, y, z} + cs[(k + 1) % 4], 0.007, 4, -1, flicker, color)
		for ch, i in chars {
			append(&booth.signs, Sign_Text{fmt.aprintf("%s.%d", id, i), ch, &ui.font_cjk, {x, y + h * 0.5 - 0.31 - f32(i) * 0.42, z + 0.042}, 1, {1, 0, 0}, 0.36, color, 7, flicker})
		}
		add_light({x, y + h * 0.4, z + 0.3}, {x, y - h * 0.4, z + 0.3}, 4.5, color, flicker = flicker)
		wall := f32(-3.2) if x < 0 else 3.4
		for s in ([]f32{-1, 1}) do add_box(K_DARKMET, T({(x + wall) * 0.5, y + s * h * 0.3, z}), {abs(wall - x), 0.04, 0.04}, 0.004, occlude = false)
	}
	blade(-2.85, 4.3, 1.6, {"電", "脳", "街"}, {1.0, 0.10, 0.55}, 0, "sign.l")
	blade(3.05, 4.0, 2.6, {"ラ", "ー", "メ", "ン"}, {0.10, 0.85, 1.00}, 0.53, "sign.r")

	put := Vec3{0.3, 5.0, -2.55}
	add_box(K_BLACK, T(put), {2.6, 0.9, 0.1}, 0.012)
	pink := Vec3{1.0, 0.25, 0.65}
	append(&b.signs, Sign_Text{"sign.back", "夜市", &ui.font_cjk, put + {-0.45, 0.02, 0.055}, 1, {1, 0, 0}, 0.62, pink, 6, 0})
	append(&b.signs, Sign_Text{"sign.back2", "NIGHT MARKET", &ui.font_mono_bold, put + {0.65, 0.0, 0.055}, 1, {1, 0, 0}, 0.16, {1.0, 0.75, 0.4}, 5, 0})
	bc := []Vec3{{-1.25, -0.4, 0.06}, {1.25, -0.4, 0.06}, {1.25, 0.4, 0.06}, {-1.25, 0.4, 0.06}}
	for k in 0 ..< 4 do add_neon(put + bc[k], put + bc[(k + 1) % 4], 0.009, 4, -1, color = pink)
	add_light(put + {-1.2, 0, 0.6}, put + {1.2, 0, 0.6}, 5.5, pink * 1.5)

	// Cool street light from somewhere above and in front.
	add_light({0.5, 7, 6}, {0.5, 7, 6}, 16, Vec3{0.35, 0.45, 0.9} * 1.5)

	build_corners()

	// the pistol, lying on its side on the counter between the rack and the bottles
	{
		p, rot, _, _ := arc(1.28, 0.96 + 0.045, 0.74)
		base := trs(p, rot, 1)
		b.gun_frame = base * R({0, 1, 0}, 2.3) * R({0, 0, 1}, math.PI / 2)
		add_prop(.Gun, 0, "PISTOL", base, {0, 0.01, 0}, {0.11, 0.035, 0.11})
	}
}

// The corners between the booth and the alley walls: on the left a ribbed bin, trash bags
// and a meter box with its conduits; on the right a glowing drinks machine and a stack of
// tyres. All of them are solid to the loose objects.
@(private = "file")
build_corners :: proc() {
	b := &booth
	Y :: Vec3{0, 1, 0}
	bag_key := Mat_Key{effect = .Metal, kind = 5, color = {0.018, 0.018, 0.022}}
	// trash bags: a sack with a tied neck, squashed and leant each its own way
	bag := prim_lathe({{0, 0}, {0.17, 0.015}, {0.24, 0.1}, {0.245, 0.2}, {0.2, 0.3}, {0.11, 0.37}, {0.035, 0.4}, {0.028, 0.44}, {0.05, 0.47}, {0.03, 0.5}, {0, 0.505}}, 18)
	for bg in ([]struct{p: Vec3, yaw, tilt: f32, s: Vec3}{
		{{-2.95, 0, 1.22}, 0.4, 0.12, {1.0, 0.78, 1.15}},
		{{-2.62, 0, 1.42}, 2.1, -0.18, {0.9, 0.66, 1.0}},
		{{-2.88, 0, 1.68}, 4.0, 0.25, {0.95, 0.55, 1.1}},
	}) {
		xf := T(bg.p) * R(Y, bg.yaw) * R({1, 0, 0}, bg.tilt) * S(bg.s)
		add(bag_key, bag, xf)
		append(&b.occluders, occluder_make(T(bg.p + {0, 0.18 * bg.s.y, 0}) * R(Y, bg.yaw), {0.42 * bg.s.x, 0.36 * bg.s.y, 0.42 * bg.s.z}))
	}
	// a ribbed metal bin with its lid pushed open
	{
		c := Vec3{-2.88, 0, 0.62}
		green := paint({0.10, 0.14, 0.11})
		add(green, prim_lathe({{0.19, 0}, {0.2, 0.02}, {0.215, 0.66}, {0.225, 0.68}, {0.225, 0.7}, {0.2, 0.7}, {0.19, 0.05}, {0, 0.05}}, 28), T(c))
		for y in ([]f32{0.12, 0.34, 0.56}) do add(green, prim_tube(circle_points(c + {0, y, 0}, 0.212, {1, 0, 0}, {0, 0, 1}, 28), 0.008, 6, closed = true), 1)
		add(green, prim_lathe({{0.235, 0}, {0.235, 0.02}, {0.18, 0.06}, {0, 0.075}}, 28), T(c + {0.06, 0.71, -0.04}) * R({1, 0, 0}, -0.35))
		append(&b.occluders, occluder_make(T(c + {0, 0.36, 0}), {0.44, 0.72, 0.44}))
	}
	// a meter box on the left wall, conduits running up and down out of it
	{
		fr := trs({-3.2 + 0.002, 1.45, 0.95}, quat_axis_angle(Y, math.PI / 2), 1)
		add_box(paint({0.13, 0.13, 0.12}), fr * T({0, 0, 0.07}), {0.34, 0.44, 0.14}, 0.01)
		face(fr * T({0, 0, 0.14}), {0, 0.07}, 0.16, 0.06, 6, z = 0.002)
		label(fr * T({0, 0, 0.14}), {0, -0.1}, 0.07, 1, z = 0.002)
		for dz in ([]f32{-0.08, 0.08}) {
			add(K_DARKMET, prim_tube({{-3.17, 1.67, 0.95 + dz}, {-3.17, 3.6, 0.95 + dz}}, 0.016, 8), 1)
		}
		add(K_DARKMET, prim_tube({{-3.17, 1.23, 0.95}, {-3.17, 0.12, 0.95}, {-3.12, 0.02, 0.95}}, 0.02, 8), 1)
		// a caged bulkhead lamp above it, lighting the corner
		lf := trs({-3.2 + 0.002, 2.25, 1.0}, quat_axis_angle(Y, math.PI / 2), 1)
		add(K_DARKMET, prim_lathe({{0.09, 0}, {0.09, 0.03}, {0.07, 0.05}, {0, 0.05}}, 20), lf * Y2Z())
		face(lf, {0, 0}, 0.11, 0.11, 2, color = {1.0, 0.7, 0.4}, z = 0.052, extra_w = 2.5)
		for k in 0 ..< 3 do add(K_DARKMET, prim_tube(circle_points({0, 0, 0.055 + f32(k) * 0.012}, 0.065, {1, 0, 0}, {0, 1, 0}, 16), 0.003, 5, closed = true), lf)
		add_light(xf_point(lf, {0, 0, 0.3}), xf_point(lf, {0, -0.6, 0.3}), 2.6, Vec3{1.0, 0.62, 0.32} * 1.4)
	}

	// The drinks machine: a Japanese street vending machine against the right wall, facing
	// into the alley (+z local). A glossy chamfered cabinet under a roof cap; a lit header;
	// three rows of drinks in front of a glowing backdrop, behind glass, each with a price
	// tag and a lit selection button; the payment panel (coin and bill slots, the change
	// readout, the coin-return lever); a pickup flap and a kick plate; a lit graphic down the
	// street-facing side, and a pair of recycling bins beside it.
	{
		fr := trs({3.4 - 0.72, 0.0, 0.72}, quat_axis_angle(Y, -math.PI / 2), 1) // origin on the ground
		W, H, D := f32(0.86), f32(1.83), f32(0.70)
		body := Mat_Key{effect = .Metal, kind = 5, color = {0.42, 0.035, 0.06}} // glossy red
		cream := Mat_Key{effect = .Metal, kind = 5, color = {0.78, 0.76, 0.70}}
		// the cabinet: chamfered vertical edges, a slight draft to the front face
		add(body, prim_loft({
			{center = {0, H * 0.5}, half = {W * 0.5 - 0.012, H * 0.5 - 0.012}, radius = 0.02, z = 0.0, chamfer = true},
			{center = {0, H * 0.5}, half = {W * 0.5, H * 0.5}, radius = 0.03, z = -0.012, chamfer = true},
			{center = {0, H * 0.5}, half = {W * 0.5, H * 0.5}, radius = 0.03, z = -D, hard = true, chamfer = true},
		}, cap_last = true), fr)
		append(&b.occluders, occluder_make(fr * T({0, H * 0.5, -D * 0.5}), {W, H, D}))
		// roof cap and plinth
		add(K_DARKMET, prim_box({W + 0.04, 0.035, D + 0.03}, 0.008), fr * T({0, H + 0.017, -D * 0.5 + 0.015}))
		add(K_BLACK, prim_box({W - 0.02, 0.06, 0.02}, 0.004), fr * T({0, 0.03, 0.004}))
		// the header: a lit panel in a cream surround
		add(cream, prim_box({W - 0.06, 0.17, 0.02}, 0.006), fr * T({0, H - 0.12, 0.004}))
		face(fr, {0, H - 0.12}, W - 0.12, 0.12, 2, color = {1.0, 0.25, 0.55}, z = 0.016, extra_w = 1.8)
		append(&b.signs, Sign_Text{"sign.vend", "つめた〜い  ドリンク", &ui.font_cjk, xf_point(fr, {0, H - 0.12, 0.02}), frame_rot(fr), xf_dir(fr, {1, 0, 0}), 0.06, {1.0, 0.95, 0.98}, 3.5, 0})

		// the display: three rows of five drinks
		dx0, dx1 := f32(-0.38), f32(0.38)
		dy0, dy1 := f32(0.80), f32(1.60)
		dw, dh := dx1 - dx0, dy1 - dy0
		dc := Vec2{(dx0 + dx1) * 0.5, (dy0 + dy1) * 0.5}
		// the window's well: a back panel and four walls (the drinks stand inside it)
		add(K_BLACK, prim_box({dw + 0.03, dh + 0.03, 0.01}, 0.003), fr * T({dc.x, dc.y, -0.155}))
		for sx in ([]f32{-1, 1}) {
			add(K_BLACK, prim_box({0.012, dh + 0.03, 0.15}, 0.003), fr * T({dc.x + sx * (dw * 0.5 + 0.009), dc.y, -0.08}))
			add(K_BLACK, prim_box({dw + 0.03, 0.012, 0.15}, 0.003), fr * T({dc.x, dc.y + sx * (dh * 0.5 + 0.009), -0.08}))
		}
		face(fr, dc, dw, dh, 2, color = {0.75, 0.9, 1.0}, z = -0.145, extra_w = 1.5) // backlight
		can_profile := []Vec2{{0, 0}, {0.022, 0.0}, {0.026, 0.006}, {0.026, 0.104}, {0.021, 0.116}, {0.021, 0.12}, {0, 0.12}}
		pet_profile := []Vec2{{0, 0}, {0.026, 0.0}, {0.028, 0.01}, {0.028, 0.11}, {0.016, 0.15}, {0.012, 0.165}, {0, 0.165}}
		colors := [?]Vec3{{0.75, 0.05, 0.06}, {0.05, 0.22, 0.65}, {0.92, 0.62, 0.05}, {0.08, 0.5, 0.18}, {0.85, 0.84, 0.82}, {0.05, 0.05, 0.06}, {0.55, 0.1, 0.5}, {0.9, 0.35, 0.08}}
		prices := [?]string{"¥120", "¥130", "¥150", "¥110", "¥160"}
		row_h := dh / 3
		for row in 0 ..< 3 {
			y0 := dy0 + f32(row) * row_h // the row's floor
			// shelf: a chrome lip, then the strip with price tags and buttons below the drinks
			add(K_CHROME, prim_box({dw, 0.006, 0.12}, 0.002), fr * T({dc.x, y0 + 0.06, -0.07}))
			add(cream, prim_box({dw, 0.05, 0.01}, 0.003), fr * T({dc.x, y0 + 0.03, -0.004}))
			for k in 0 ..< 5 {
				x := dx0 + dw * (f32(k) + 0.5) / 5
				c := colors[(k + row * 3) % len(colors)]
				pet := (k + row) % 3 == 2
				prod := fr * T({x, y0 + 0.064, -0.07})
				if pet {
					add(Mat_Key{effect = .Metal, kind = 5, color = c * 0.6 + 0.25}, prim_lathe(pet_profile, 16), prod)
					add(paint(c), prim_lathe({{0.0285, 0.05}, {0.0285, 0.09}, {0, 0.09}}, 16), prod) // the label
					add(paint({0.9, 0.9, 0.9}), prim_lathe({{0.012, 0.165}, {0.012, 0.18}, {0, 0.18}}, 12), prod) // cap
				} else {
					add(paint(c), prim_lathe(can_profile, 16), prod)
					add(K_CHROME, prim_lathe({{0.021, 0.116}, {0.021, 0.121}, {0, 0.121}}, 16), prod) // the lid
				}
				label(fr, {x, y0 + 0.042}, 0.016, 0, text = prices[(k + row * 2) % len(prices)], font = &ui.font_mono_bold, z = 0.002)
				// the selection button: a lit pill
				add(K_DARKMET, prim_box({0.05, 0.022, 0.006}, 0.004), fr * T({x, y0 + 0.017, 0.002}))
				face(fr, {x, y0 + 0.017}, 0.04, 0.013, 2, color = {0.2, 0.7, 1.0} if (k + row) % 4 != 1 else {1.0, 0.2, 0.15}, z = 0.0055, extra_w = 2.2)
			}
		}
		window_frame(fr, dc, dw, dh, 0.014, glass = true)

		// lower panel: a cold-drinks sticker on the left, the payment panel on the right
		add(cream, prim_box({0.5, 0.52, 0.012}, 0.008), fr * T({-0.16, 0.48, 0.004}))
		label(fr, {-0.16, 0.62}, 0.05, 0, text = "COLD 冷", font = &ui.font_cjk, z = 0.011)
		label(fr, {-0.16, 0.5}, 0.11, 2, w = 0.36, z = 0.011) // a barcode-ish product sticker
		face(fr, {-0.16, 0.36}, 0.42, 0.07, 2, color = {0.3, 0.8, 1.0}, z = 0.011, extra_w = 1.2)
		pay := fr * T({0.27, 0.48, 0.004})
		add(K_DARKMET, prim_box({0.18, 0.52, 0.016}, 0.008), pay)
		face(pay, {0, 0.19}, 0.13, 0.045, 6, z = 0.009) // the change readout
		window_frame(pay, {0, 0.19}, 0.13, 0.045, 0.004)
		add(K_CHROME, prim_box({0.1, 0.07, 0.012}, 0.006), pay * T({0, 0.08, 0.012}))   // coin slot plate
		add(K_BLACK, prim_box({0.008, 0.04, 0.004}, 0.002), pay * T({0, 0.08, 0.019}))
		add(K_CHROME, prim_box({0.13, 0.05, 0.012}, 0.006), pay * T({0, -0.02, 0.012}))  // bill slot
		add(K_BLACK, prim_box({0.09, 0.006, 0.004}, 0.002), pay * T({0, -0.02, 0.019}))
		add(K_CHROME, prim_tube({{0.03, -0.1, 0.012}, {0.03, -0.1, 0.03}, {-0.02, -0.12, 0.03}}, 0.006, 8), pay) // coin-return lever
		add(K_BLACK, prim_box({0.07, 0.045, 0.02}, 0.006), pay * T({0, -0.19, 0.006}))  // the change cup
		// the pickup flap, recessed, with a chrome hinge bar; the kick plate
		add(K_BLACK, prim_box({0.56, 0.18, 0.05}, 0.008), fr * T({-0.08, 0.17, -0.02}))
		add(Mat_Key{effect = .Metal, kind = 5, color = {0.06, 0.06, 0.07}}, prim_box({0.52, 0.15, 0.008}, 0.004), fr * T({-0.08, 0.165, 0.004}) * R({1, 0, 0}, -0.12))
		add(K_CHROME, prim_box({0.54, 0.014, 0.014}, 0.005), fr * T({-0.08, 0.245, 0.01}))
		label(fr, {-0.08, 0.14}, 0.016, 0, text = "取出口 PUSH", font = &ui.font_cjk, z = 0.011)
		add(K_STEEL, prim_box({W - 0.04, 0.05, 0.008}, 0.003), fr * T({0, 0.03, 0.012}))

		// the street-facing side (+x local): a tall lit graphic, stickers
		sf := fr * T({W * 0.5 + 0.0015, H * 0.55, -D * 0.5}) * R(Y, math.PI / 2)
		face(sf, {0, 0}, D - 0.14, 1.2, 2, color = {0.2, 0.55, 1.0}, z = 0, extra_w = 0.9)
		append(&b.signs, Sign_Text{"sign.vend.side", "自販機", &ui.font_cjk, xf_point(sf, {0, 0.38, 0.004}), frame_rot(sf), xf_dir(sf, {1, 0, 0}), 0.12, {0.95, 0.98, 1.0}, 2.5, 0})
		label(sf, {-0.1, -0.35}, 0.08, 1, z = 0.003)
		label(sf, {0.12, -0.45}, 0.05, 3, w = 0.16, tilt = 0.08, z = 0.003)

		add_light(xf_point(fr, {0, 1.4, 0.45}), xf_point(fr, {0, 0.5, 0.45}), 2.8, Vec3{0.5, 0.78, 1.0} * 1.4)

		// recycling bins beside it: two blue drums with round can holes
		for k in 0 ..< 2 {
			bf := fr * T({W * 0.5 + 0.17, 0, -0.12 - f32(k) * 0.26})
			add(Mat_Key{effect = .Metal, kind = 5, color = {0.08, 0.22, 0.55}}, prim_lathe({{0.11, 0}, {0.115, 0.02}, {0.12, 0.56}, {0.11, 0.58}, {0.11, 0.6}, {0, 0.6}}, 24), bf)
			add(K_BLACK, prim_lathe({{0.045, 0.601}, {0, 0.601}}, 18), bf)
			add(K_CHROME, prim_tube(circle_points({0, 0.602, 0}, 0.048, {1, 0, 0}, {0, 0, 1}, 18), 0.004, 6, closed = true), bf)
			label(bf * T({0, 0.35, 0.12}), {0, 0}, 0.05, 0, text = "缶 CANS" if k == 0 else "PET", font = &ui.font_cjk, z = 0.001)
			append(&b.occluders, occluder_make(bf * T({0, 0.3, 0}), {0.24, 0.6, 0.24}))
		}
	}
	// a stack of tyres in the right corner
	for k in 0 ..< 3 {
		c := Vec3{3.05 + f32(k % 2) * 0.03, 0.085 + f32(k) * 0.165, 2.78 - f32(k) * 0.02}
		add(K_RUBBER, prim_tube(circle_points(c, 0.24, {1, 0, 0}, {0, 0, 1}, 28), 0.085, 10, closed = true), 1)
	}
	append(&b.occluders, occluder_make(T({3.06, 0.25, 2.76}), {0.66, 0.5, 0.66}))
}

booth_workspace_create :: proc(i: int) -> Workspace {
	slot := BOOTH_SLOTS[i]
	pos, rot, normal, right := arc(slot.x, slot.y, slot.depth)
	w := slot.h * slot.aspect
	hotspot := add_hotspot({home = pos, pos = pos, radius = math.sqrt(w * w + slot.h * slot.h) * 0.62, veins = 1})
	return Workspace {
		name = slot.name,
		hotspot = hotspot,
		screen = {
			pos = pos, rot = rot, normal = normal, up = {0, 1, 0}, right = right,
			effect = .CRT, // every TV starts as a real tube; MOD+Enter / the MODE knob changes it
			height = slot.h, aspect = slot.aspect, style = slot.style, tint = slot.tint, power = 1,
		},
	}
}

// ---------------------------------------------------------------------------- interaction

// World-space pick box of a prop (monitor controls follow their screen; drawers slide).
@(private = "file")
prop_box :: proc(p: ^Prop) -> (center: Vec3, rot: Quat) {
	if p.screen >= 0 && p.screen < len(scene.workspaces) {
		s := &scene.workspaces[p.screen].screen
		return s.pos + s.right * p.center.x + s.up * p.center.y + s.normal * p.center.z, s.rot
	}
	center, rot = p.center, p.rot
	if p.kind == .Drawer {
		center += linalg.mul(rot, Vec3{0, 0, 1}) * ease_in_out_cubic(booth.drawer_anim[p.index]) * 0.32
	}
	return
}

// The nearest prop under a ray, and its distance.
booth_pick :: proc(ray: Ray) -> (index: int, t: f32) {
	index, t = -1, max(f32)
	for &p, i in booth.props {
		c, r := prop_box(&p)
		if t0, ok := ray_box(ray, c, r, p.half); ok && t0 < t do index, t = i, t0
	}
	return
}

// The nearest of one monitor's frame controls under a ray (docked: the TV's frame).
booth_pick_on_screen :: proc(ray: Ray, screen: int) -> int {
	best, best_t := -1, max(f32)
	for &p, i in booth.props {
		if p.screen != screen || p.kind < .Tv_Plate do continue
		c, r := prop_box(&p)
		if t, ok := ray_box(ray, c, r, p.half); ok && t < best_t do best, best_t = i, t
	}
	return best
}

// Where a ray enters an oriented box (centre c, rotation r, half extents), if it does.
@(private = "file")
ray_box :: proc(ray: Ray, c: Vec3, r: Quat, half: Vec3) -> (t: f32, ok: bool) {
	inv := linalg.quaternion_inverse(r)
	o := linalg.mul(inv, ray.origin - c)
	d := linalg.mul(inv, ray.dir)
	t0, t1 := f32(-1e9), f32(1e9)
	for k in 0 ..< 3 {
		if abs(d[k]) < 1e-7 {
			if abs(o[k]) > half[k] do return 0, false
			continue
		}
		a := (-half[k] - o[k]) / d[k]
		bb := (half[k] - o[k]) / d[k]
		if a > bb do a, bb = bb, a
		t0 = max(t0, a)
		t1 = min(t1, bb)
		if t0 > t1 do return 0, false
	}
	return t0, t0 > 0
}

// What a prop says in its tooltip: its name and what clicking does.
booth_tooltip :: proc() -> (name, action: string, ok: bool) {
	b := &booth
	if dn, da, dok := drawers_tooltip(); dok do return dn, da, true
	if b.hover < 0 || b.hover >= len(b.props) do return "", "", false
	p := &b.props[b.hover]
	rain := [3]string{"lighter rain", "stop the rain", "heavy rain"}
	fan := [3]string{"start", "faster", "stop"}
	switch p.kind {
	case .Monitor_Power:   action = "turn off" if b.power[p.index] else "turn on"
	case .Monitor_Channel: action = "change channel"
	case .Radio_Power:     action = "turn off" if b.radio_on else "turn on"
	case .Radio_Tune:      action = fmt.tprintf("next station  (%s %.1f)", STATIONS[b.station].name, STATIONS[b.station].freq)
	case .Radio_Volume:    action = fmt.tprintf("volume %d/3", b.volume + 1)
	case .Deck:            action = fmt.tprintf("%s  (%s)", "pause" if b.deck_playing[p.index] else "play", music_tape_label(p.index))
	case .Deck_Next:       action = "next track"
	case .Drawer:          action = "close" if b.drawer_open[p.index] else "open"
	case .Lights:          action = "change the neon colours"
	case .Rain:            action = rain[b.rain_level]
	case .Fan:             action = fan[b.fan_speed]
	case .Lamp:            action = "turn off" if b.lamp_on[p.index] else "turn on"
	case .Rack:            action = "reboot"
	case .Speaker:         action = "thump"
	case .Floor_TV:        action = "kick it"
	case .Tv_Plate:        action = "back to the booth" if p.screen == scene.current else "go to this workspace"
	case .Tv_Bulb:         action = fmt.tprintf("go to workspace %d", p.index + 1)
	case .Tv_Layout:       action = "use this layout"
	case .Tv_Mode:         action = "plain / CRT"
	case .Tv_Glare:        action = "glare on the glass: click +10%, right-click or scroll down to lower"
	case .Tv_Dot:          action = "CRT pixel size: click or scroll up for bigger, right-click or scroll down for smaller"
	case .Gun:             action = "pick it up (then click a screen to shoot it; right-click puts it down)"
	case .Bt_Unit:         action = "back to the booth" if bt_view_active() else "zoom in"
	case .Bt_Select:       action = "next device" if bt_view_active() else "zoom in"
	case .Bt_Link:
		snap := bt_snapshot()
		action = "connect (pair if new)"
		if d, found := bt_selected(&snap); found && d.connected do action = fmt.tprintf("disconnect %s", d.name)
		else if found do action = fmt.tprintf("connect %s", d.name)
	case .Bt_Scan:         action = "search for headphones (put them in pairing mode)" if bt_view_active() else "zoom in"
	}
	return p.name, action, true
}

// ---------------------------------------------------------------------------- the pistol

// The pistol's lights: a thin cyan line along each side of the slide's lower edge, and
// the glowing dots of its sights.
@(private = "file")
gun_neon :: proc(out: ^[dynamic]Draw, m: Mat4) {
	for sx in ([]f32{-1, 1}) {
		append(out, Draw {
			mesh = &booth.tube, model = m * T({sx * 0.0147, 0.0118, 0.004}) * R({1, 0, 0}, -math.PI / 2) * S({0.0011, 0.15, 0.0011}),
			color = {0.2, 0.9, 1.0, 1}, effect = .Neon, intensity = 4, opacity = 1,
		})
	}
	dots := [3]Vec3{{-0.0044, 0.0435, 0.0092}, {0.0044, 0.0435, 0.0092}, {0, 0.044, -0.1598}}
	for d in dots {
		append(out, Draw {
			mesh = &booth.led, model = m * T(d) * R({1, 0, 0}, math.PI / 2) * S(0.0011 / 0.0045), color = {0.4, 1.0, 0.5, 1},
			effect = .Neon, intensity = 6, opacity = 1,
		})
	}
}

// In hand the pistol works like a first-person shooter's: the mouse turns the view, the
// crosshair stays in the middle of the screen and the shot goes where it points. The
// pointer is captured (it stays in the middle) until the pistol is put down, and then the
// view eases back to where it was.
gun_pick_up :: proc() {
	booth.gun_held = true
	booth.gun_look, booth.gun_sway = {}, {}
	mouse_capture(true) // the pointer stays in the middle; the motion turns the view
	script_toast("PISTOL: MOVE THE MOUSE TO AIM, CLICK TO SHOOT  ·  RIGHT-CLICK OR ESC PUTS IT DOWN", false)
}

gun_put_down :: proc() {
	booth.gun_held = false
	mouse_capture(false)
}

// The mouse moved by (dx, dy) pixels with the pistol in hand: turn the view.
gun_look_motion :: proc(dx, dy: f32) {
	b := &booth
	look := Vec2 {
		clamp(b.gun_look.x - dx * GUN_LOOK_SENS, -GUN_YAW_LIMIT, GUN_YAW_LIMIT),
		clamp(b.gun_look.y - dy * GUN_LOOK_SENS, -GUN_PITCH_LIMIT, GUN_PITCH_LIMIT),
	}
	// the gun sways only with the turn you actually got: pushing against the edge of the
	// cone does nothing, like a hand that will not go further
	moved := (b.gun_look - look) / GUN_LOOK_SENS
	b.gun_look = look
	b.gun_sway = {clamp(b.gun_sway.x + moved.x * 0.0005, -0.08, 0.08), clamp(b.gun_sway.y + moved.y * 0.0005, -0.08, 0.08)}
}

// Turns the camera by the pistol's look (after camera_update has placed it this frame).
@(private = "file")
gun_apply_look :: proc(dt: f32) {
	b := &booth
	if !b.gun_held {
		b.gun_look = {damp(b.gun_look.x, 0, 9, dt), damp(b.gun_look.y, 0, 9, dt)}
		if abs(b.gun_look.x) < 1e-4 && abs(b.gun_look.y) < 1e-4 do b.gun_look = {}
	}
	b.gun_sway = {damp(b.gun_sway.x, 0, 7, dt), damp(b.gun_sway.y, 0, 7, dt)}
	if abs(b.gun_sway.x) < 1e-4 && abs(b.gun_sway.y) < 1e-4 do b.gun_sway = {} // settled (so the loop can idle)
	cam := &scene.camera
	if cam.free || b.gun_look == {} do return
	d := cam.target - cam.eye
	dist := linalg.length(d)
	if dist < 1e-5 do return
	fwd := d / dist
	right := linalg.normalize(linalg.cross(fwd, cam.up))
	q := quat_axis_angle(cam.up, b.gun_look.x) * quat_axis_angle(right, b.gun_look.y)
	cam.target = cam.eye + linalg.mul(q, fwd) * dist
}

// Is the pistol still moving (a shot's kick, flash or tracer, the view easing back)? The
// main loop keeps drawing frames until it is done, idle or not.
gun_animating :: proc() -> bool {
	b := &booth
	if b.gun_recoil > 0 || b.gun_flash > 0 || b.gun_sway != {} || (!b.gun_held && b.gun_look != {}) do return true
	for k in 0 ..< min(b.tracer_count, MAX_TRACERS) do if scene.time - b.tracers[k].born < TRACER_LIFE do return true
	return false
}

gun_held :: proc() -> bool {
	return booth.gun_held
}

// Fires where the crosshair is (the middle of the screen).
gun_fire :: proc() {
	gun_fire_ray(camera_ray(f32(scene.output.x) * 0.5, f32(scene.output.y) * 0.5))
}

// Fires along `ray`: the nearest TV glass on it gets a bullet hole (and its picture
// glitches); a loose object in front of it is knocked away instead. Either way a tracer
// streaks from the muzzle to where it landed.
gun_fire_ray :: proc(ray: Ray) {
	b := &booth
	b.gun_recoil, b.gun_flash = 1, 1
	sound_shot()
	best_t := f32(1e9)
	best_ws := -1
	best_pos: Vec2
	for &ws, i in scene.workspaces {
		s := &ws.screen
		uv, ok := screen_uv(s, ray)
		if !ok do continue
		dims := s.surface_dims
		x, y := (uv.x - 0.5) * dims.x, (0.5 - uv.y) * dims.y
		w, h := s.height * s.aspect, s.height
		if abs(x) > w * 0.5 - 0.004 || abs(y) > h * 0.5 - 0.004 do continue
		denom := linalg.dot(ray.dir, s.normal)
		if abs(denom) < 1e-4 do continue
		t := linalg.dot(s.pos - ray.origin, s.normal) / denom
		if t > 0 && t < best_t do best_t, best_ws, best_pos = t, i, {x, y}
	}
	tracer :: proc(to: Vec3, hit: bool) {
		b := &booth
		from := b.gun_muzzle if b.gun_muzzle != {} else scene.camera.eye
		b.tracers[b.tracer_count % MAX_TRACERS] = {from = from, to = to, born = scene.time, hit = hit}
		b.tracer_count += 1
	}
	if _, pt := physics_pick(ray); pt > 0 && pt < best_t {
		physics_explode(ray.origin + ray.dir * pt, 0.3, 2.5) // knocked by the bullet
		tracer(ray.origin + ray.dir * pt, true)
		return
	}
	if best_ws < 0 {
		tracer(ray.origin + ray.dir * 12, false) // off into the street
		return
	}
	tracer(ray.origin + ray.dir * best_t, true)
	s := &scene.workspaces[best_ws].screen
	k := b.hole_count[best_ws] % MAX_HOLES
	b.holes[best_ws][k] = {
		pos = best_pos, size = 0.2 * rng_range(&b.rng, 0.85, 1.15) * clamp(s.height / 0.42, 0.6, 1),
		seed = rng_range(&b.rng, 0, 100), born = scene.time, angle = rng_range(&b.rng, 0, math.TAU),
	}
	b.hole_count[best_ws] += 1
	scene.hotspots[scene.workspaces[best_ws].hotspot].pulse = 0.6 // the picture jumps
}

// The rounds in flight and the smoke they left: a hot streak racing from the muzzle to
// where the round landed (slowed down to a few frames so you see it), a flash where it
// struck, and a thin line of smoke that widens and fades.
@(private = "file")
gun_tracers_draw :: proc(glow: ^[dynamic]Draw) {
	b := &booth
	for k in 0 ..< min(b.tracer_count, MAX_TRACERS) {
		tr := b.tracers[k]
		age := scene.time - tr.born
		if age < 0 || age > TRACER_LIFE do continue
		d := tr.to - tr.from
		L := linalg.length(d)
		if L < 0.05 do continue
		dir := d / L
		FLY :: f32(0.07)
		if age < FLY {
			p := age / FLY
			head := min(p * 1.3, 1) * L
			tail := max(head - max(L * 0.4, 0.3), 0)
			if head - tail > 0.01 {
				a, z := tr.from + dir * tail, tr.from + dir * head
				append(glow, Draw {
					mesh = &b.tube, model = cylinder(a, z, 0.0011), color = {1.0, 0.85, 0.55, 1},
					effect = .Neon, intensity = 16, opacity = 1, blend = .Additive, no_depth_write = true,
				})
				append(glow, Draw {
					mesh = &b.tube, model = cylinder(a, z, 0.0045), color = {1.0, 0.45, 0.12, 1},
					effect = .Neon, intensity = 1.6 * (1 - p * 0.5), opacity = 1, blend = .Additive, no_depth_write = true,
				})
			}
		}
		// the smoke trail
		sm := 1 - age / TRACER_LIFE
		append(glow, Draw {
			mesh = &b.tube, model = cylinder(tr.from + dir * min(0.06, L * 0.5), tr.to, 0.0007 + age * 0.0035), color = {0.62, 0.62, 0.68, 1},
			effect = .Neon, intensity = 0.28 * sm * sm, opacity = 1, blend = .Additive, no_depth_write = true,
		})
		// the strike: a hot flash and a puff of glass dust
		if tr.hit && age < 0.12 {
			f := 1 - age / 0.12
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(tr.to, Vec2(0.012 + 0.05 * (1 - f))), color = {1.0, 0.9, 0.7, 1},
				effect = .Glow, intensity = 14 * f * f, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
		if tr.hit && age < 0.5 {
			f := 1 - age / 0.5
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(tr.to, Vec2(0.03 + 0.09 * (1 - f))), color = {0.8, 0.85, 0.9, 1},
				effect = .Glow, intensity = 0.6 * f * f, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
	}
}

// The bullet hole textures (themes/booth/textures/bullet_hole_N.png, RGBA with real
// transparency), loaded the first time a hole is drawn: halved to 512 px (they are seen at
// about a quarter of their size, and textures here have no mipmaps), premultiplied.
@(private = "file")
hole_textures_load :: proc() {
	b := &booth
	b.hole_tex_tried = true
	N :: 512
	for k in 0 ..< HOLE_VARIANTS {
		name := fmt.tprintf("bullet_hole_%d.png", k + 1)
		path := ""
		for p in ([]string{data_file(fmt.tprintf("../themes/booth/textures/%s", name)), data_file(fmt.tprintf("../share/weaver/textures/%s", name)), fmt.tprintf("/usr/share/weaver/textures/%s", name)}) {
			if os.exists(p) {
				path = p
				break
			}
		}
		if path == "" do continue
		w, h, ch: i32
		px := stbi.load(strings.clone_to_cstring(path, context.temp_allocator), &w, &h, &ch, 4)
		if px == nil || w <= 0 || h <= 0 do continue
		defer stbi.image_free(px)
		rgba := make([]u8, N * N * 4, context.temp_allocator)
		if stbi.resize_uint8_srgb(px, w, h, 0, raw_data(rgba), N, N, 0, 4, 3, 0) == 0 do continue
		out := make([]u32, N * N, context.temp_allocator)
		for i in 0 ..< N * N {
			q := rgba[i * 4:]
			a := f32(q[3]) / 255
			pm :: proc(v: f32) -> u32 { return u32(clamp(v, 0, 1) * 255 + 0.5) }
			out[i] = pm(a) << 24 | pm(f32(q[0]) / 255 * a) << 16 | pm(f32(q[1]) / 255 * a) << 8 | pm(f32(q[2]) / 255 * a)
		}
		b.hole_tex[k] = texture_create(N, N, opaque = false)
		texture_upload(b.hole_tex[k], raw_data(out), N * 4, N, N)
		log.infof("bullet hole texture: %s", path)
	}
}

// New glass: clears the bullet holes in TV `ws` (-1: every TV).
gun_clear_holes :: proc(ws: int) {
	for i in 0 ..< MAX_WORKSPACES do if ws < 0 || ws == i do booth.hole_count[i] = 0
}

// Mouse buttons while the pistol is in hand: left fires, right puts it down. True if
// taken (nothing else gets the click).
gun_mouse_button :: proc(button: u8, down: bool) -> bool {
	if !booth.gun_held || (button != sdl.BUTTON_LEFT && button != sdl.BUTTON_RIGHT) do return false
	if down {
		if button == sdl.BUTTON_LEFT do gun_fire()
		else do gun_put_down()
	}
	return true
}

// The wheel (or a right click) over a prop that turns both ways: the DOT knobs. Returns
// whether the prop took it.
booth_turn :: proc(i: int, step: int) -> bool {
	b := &booth
	if i < 0 || i >= len(b.props) do return false
	p := &b.props[i]
	#partial switch p.kind {
	case .Tv_Dot:
		screen_step_dot(&scene.workspaces[p.screen].screen, step)
		return true
	case .Tv_Glare:
		screen_step_glare(&scene.workspaces[p.screen].screen, step) // 5% a wheel notch
		b.glare_press[p.screen] = 1
		return true
	}
	return false
}

// Click on a prop. The script's on_prop(name) runs first and may take over.
booth_click :: proc(i: int) {
	b := &booth
	if i < 0 || i >= len(b.props) do return
	p := &b.props[i]
	if script_on_prop(p.name) do return
	booth_activate(i)
}

booth_activate :: proc(i: int) {
	b := &booth
	p := &b.props[i]
	t := scene.time
	switch p.kind {
	case .Monitor_Power:
		b.power[p.index] = !b.power[p.index]
	case .Monitor_Channel:
		s := &scene.workspaces[p.index].screen
		s.style = (s.style + 1) % 9
		b.channel_turn[p.index] += math.PI / 4.5
		scene.hotspots[scene.workspaces[p.index].hotspot].pulse = 0.5
	case .Radio_Power:
		b.radio_on = !b.radio_on
		b.tuned_at = t
		if b.radio_on do b.deck_playing = false
		music_apply()
	case .Radio_Tune:
		b.station = (b.station + 1) % len(STATIONS)
		b.tuned_at = t
		b.radio_on = true
		b.deck_playing = false
		music_apply(tuned = true)
	case .Radio_Volume:
		b.volume = (b.volume + 1) % 3
		music_apply()
	case .Deck:
		// one source at a time: a tape takes over from the radio and the other deck
		b.deck_playing[p.index] = !b.deck_playing[p.index]
		if b.deck_playing[p.index] {
			b.deck_playing[1 - p.index] = false
			b.radio_on = false
		}
		music_click()
		music_apply()
	case .Deck_Next:
		b.next_press[p.index] = 1
		music_next(p.index)
	case .Drawer:
		drawers_click(p.index)
	case .Lights:
		b.palette = (b.palette + 1) % len(PALETTES)
		b.palette_t = t
	case .Rain:
		b.rain_level = (b.rain_level + 1) % 3
	case .Fan:
		b.fan_speed = (b.fan_speed + 1) % 3
	case .Lamp:
		b.lamp_on[p.index] = !b.lamp_on[p.index]
	case .Rack:
		b.rack_boot = 0
	case .Speaker:
		b.thump[p.index] = 1
		music_thump()
	case .Floor_TV:
		b.tv_kick = 1
		b.tv_style = (b.tv_style + 3) % 9
	case .Gun:
		gun_pick_up()
	case .Bt_Unit:
		if bt_view_active() do bt_leave()
		else do bt_zoom()
	case .Bt_Select:
		if !bt_view_active() {
			bt_zoom() // from the booth a click zooms in first; then the controls work
			break
		}
		snap := bt_snapshot()
		if len(snap.devices) > 0 {
			next := 0
			for d, k in snap.devices do if d.mac == b.bt_mac do next = (k + 1) % len(snap.devices)
			delete(b.bt_mac)
			b.bt_mac = strings.clone(snap.devices[next].mac)
		}
		b.bt_turn += math.PI / 5
		music_click()
	case .Bt_Link:
		if !bt_view_active() {
			bt_zoom()
			break
		}
		b.bt_press[0] = 1
		snap := bt_snapshot()
		if d, ok := bt_selected(&snap); ok do bt_command(.Link, d.mac)
		music_click()
	case .Bt_Scan:
		if !bt_view_active() {
			bt_zoom()
			break
		}
		b.bt_press[1] = 1
		bt_command(.Scan)
		music_click()
	case .Tv_Plate:
		scene_go_to(-1 if p.screen == scene.current else p.screen)
	case .Tv_Bulb:
		if p.index < len(scene.workspaces) && p.index != scene.current do scene_go_to(p.index)
	case .Tv_Layout:
		ws := &scene.workspaces[p.screen]
		workspace_set_layout(ws, Layout_Kind(p.index))
		if p.screen == scene.current do osd_show(fmt.tprintf("LAYOUT  %s", strings.to_upper(core.LAYOUT_NAMES[Layout_Kind(p.index)], context.temp_allocator)))
	case .Tv_Mode:
		screen_cycle_effect(&scene.workspaces[p.screen].screen)
	case .Tv_Dot:
		screen_cycle_dot(&scene.workspaces[p.screen].screen)
	case .Tv_Glare:
		sc := &scene.workspaces[p.screen].screen
		screen_step_glare(sc, 2 if sc.glare < 1 else -20) // +10% a click; past 100% back to 0
		b.glare_press[p.screen] = 1
	}
}

// Finds a prop by name (for scripts): exact match, or the first whose name starts with it.
booth_prop_by_name :: proc(name: string) -> int {
	for &p, i in booth.props do if p.name == name do return i
	for &p, i in booth.props do if strings.has_prefix(p.name, name) do return i
	return -1
}

// ---------------------------------------------------------------------------- update

@(private = "file")
rain_spawn :: proc(y: f32) -> Drop {
	b := &booth
	tint := Vec3{0.75, 0.85, 1.0}
	r := rng_float(&b.rng)
	if r < 0.3 do tint = {1.0, 0.45, 0.8}
	else if r < 0.5 do tint = {0.45, 0.9, 1.0}
	return {pos = {rng_range(&b.rng, -3.1, 3.3), y, rng_range(&b.rng, 1.3, 8.5)}, speed = rng_range(&b.rng, 7, 10), tint = tint}
}

@(private = "file")
hash1 :: proc(x: f32) -> f32 {
	v := math.sin(x * 12.9898) * 43758.5453
	return v - math.floor(v)
}

// Neon stutter: steady most of the time with short bursts of flicker, and every tube
// stutters for a moment right after the colour scheme changes.
@(private = "file")
flicker :: proc(seed: f32) -> f32 {
	t := scene.time
	if t - booth.palette_t < 0.6 {
		return 0.05 if hash1(math.floor(t * 30) + seed * 7 + 3) < 0.5 else 1
	}
	if seed == 0 do return 1
	period := 7 + seed * 9
	if math.mod(t + seed * 31, period) > 0.9 do return 1
	return 0.08 if hash1(math.floor(t * 24) + seed * 100) < 0.45 else 1
}

booth_update :: proc(dt: f32) {
	b := &booth
	// the frame bulbs: the one for where you are lit, those with windows glowing; a
	// filament heats up fast and cools slowly
	for k in 0 ..< MAX_WORKSPACES {
		want := f32(0)
		if k < len(scene.workspaces) {
			if k == scene.current do want = 1
			else if ws_window_count(&scene.workspaces[k]) > 0 do want = 0.22
		}
		b.bulb_heat[k] = damp(b.bulb_heat[k], want, 16 if want > b.bulb_heat[k] else 3, dt)
	}
	for &ws, i in scene.workspaces {
		s := &ws.screen
		mode := 1 if s.effect == .CRT else 0
		b.mode_turn[i] = damp(b.mode_turn[i], f32(mode * 2 - 1) * 0.8, 12, dt)
		// 1x fully left, MAX_DOT fully right
		b.dot_turn[i] = damp(b.dot_turn[i], (f32(clamp(s.dot, 1, MAX_DOT) - 1) / f32(MAX_DOT - 1) * 2 - 1) * 2.2, 12, dt)
		b.glare_press[i] = max(b.glare_press[i] - dt * 4, 0)
	}
	t := scene.time

	rain_target := [3]f32{1, 0.35, 0}
	b.rain_amount = damp(b.rain_amount, rain_target[b.rain_level], 2, dt)
	for &d in b.rain {
		d.pos.y -= d.speed * dt
		d.pos.x += 0.6 * dt
		if d.pos.y < 0 || d.pos.x > 3.4 do d = rain_spawn(rng_range(&b.rng, 5.2, 6.0))
	}
	// lightning: wc.lightning() (or the timer) starts a strike, a double flash
	if t >= scene.next_lightning {
		b.strike = 0
		scene.next_lightning = t + rng_range(&b.rng, 14, 38)
	}
	b.strike += dt
	s := b.strike
	b.flash = math.exp(-s * 16) * 0.9 + (math.exp(-(s - 0.16) * 9) * 0.6 if s > 0.16 else 0)
	if s > 3 do b.flash = 0

	// CRTs take a moment to power up or down
	for i in 0 ..< MAX_WORKSPACES {
		target := f32(1) if b.power[i] else 0
		rate := f32(1.6) if b.power[i] else 2.4
		if b.power_anim[i] < target do b.power_anim[i] = min(b.power_anim[i] + dt * rate, 1)
		if b.power_anim[i] > target do b.power_anim[i] = max(b.power_anim[i] - dt * rate, 0)
		if i < len(scene.workspaces) do scene.workspaces[i].screen.power = b.power_anim[i]
	}

	// music: the meters follow the real output (audio.odin)
	station := STATIONS[b.station]
	audio_update(dt)
	b.audio = sound_view.level
	if b.radio_on do b.needle = damp(b.needle, (station.freq - 87.5) / 21, 5, dt)

	for i in 0 ..< 2 {
		if b.deck_playing[i] do b.reel[i] += dt * 2.4
		b.key_press[i] = damp(b.key_press[i], 1 if b.deck_playing[i] else 0, 20, dt)
		b.bt_press[i] = max(b.bt_press[i] - dt * 4, 0)
		if i == 0 && b.bt_view && !scene_looking_at() do b.bt_view = false // flew somewhere else
		if i == 0 {
			snap := bt_snapshot()
			sel, has := bt_selected(&snap)
			b.bt_glow = damp(b.bt_glow, 1 if has && sel.connected else 0, 4, dt)
			b.gun_recoil = max(b.gun_recoil - dt * 7, 0)
			b.gun_flash = max(b.gun_flash - dt * 16, 0)
			gun_apply_look(dt)
		}
		b.next_press[i] = max(b.next_press[i] - dt * 5, 0)
		b.thump[i] = max(b.thump[i] - dt * 3, 0)
		b.lamp_level[i] = damp(b.lamp_level[i], 1 if b.lamp_on[i] else 0, 14, dt)
	}
	for i in 0 ..< 12 do b.drawer_anim[i] = damp(b.drawer_anim[i], 1 if b.drawer_open[i] else 0, 9, dt)
	spins := [3]f32{0, 4, 14}
	b.fan_spin = damp(b.fan_spin, spins[b.fan_speed], 1.5, dt)
	b.fan_angle += b.fan_spin * dt
	b.rack_boot += dt
	b.tv_kick = max(b.tv_kick - dt * 2, 0)
	for &p, i in b.props do p.hover = damp(p.hover, 1 if i == b.hover else 0, 14, dt)

	if t >= b.stats_next do stats_update()
	drawers_update(dt)
}

// Live numbers for the SYS screen, from /proc and /sys, once a second.
@(private = "file")
stats_update :: proc() {
	b := &booth
	b.stats_next = scene.time + 1
	read :: proc(path: string) -> string {
		data, err := os.read_entire_file(path, context.temp_allocator)
		return string(data) if err == nil else ""
	}
	if s := read("/proc/stat"); s != "" {
		nl := strings.index_byte(s, '\n')
		fields := strings.fields(s[:nl] if nl > 0 else s, context.temp_allocator)
		total, idle: u64
		for f, i in fields[1:] {
			v, _ := strconv.parse_u64(f)
			total += v
			if i == 3 || i == 4 do idle += v
		}
		busy := total - idle
		if b.cpu_prev[1] > 0 && total > b.cpu_prev[1] {
			b.stats[0] = f32(busy - b.cpu_prev[0]) / f32(total - b.cpu_prev[1])
		}
		b.cpu_prev = {busy, total}
	}
	if s := read("/proc/meminfo"); s != "" {
		total, avail: f32
		it := s
		for line in strings.split_lines_iterator(&it) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 2 do continue
			v, _ := strconv.parse_f64(f[1])
			if f[0] == "MemTotal:" do total = f32(v)
			if f[0] == "MemAvailable:" do avail = f32(v)
		}
		if total > 0 do b.stats[1] = 1 - avail / total
	}
	temp := f32(0)
	for z in 0 ..< 12 {
		kind := strings.trim_space(read(fmt.tprintf("/sys/class/thermal/thermal_zone%d/type", z)))
		if kind == "" do break
		if kind == "x86_pkg_temp" || temp == 0 {
			v, _ := strconv.parse_f64(strings.trim_space(read(fmt.tprintf("/sys/class/thermal/thermal_zone%d/temp", z))))
			temp = f32(v) / 1000
			if kind == "x86_pkg_temp" do break
		}
	}
	b.stats[2] = clamp((temp - 30) / 70, 0, 1)
	rate := f32(0)
	if s := read("/proc/net/dev"); s != "" {
		bytes: u64
		it := s
		for line in strings.split_lines_iterator(&it) {
			colon := strings.index_byte(line, ':')
			if colon < 0 || strings.trim_space(line[:colon]) == "lo" do continue
			f := strings.fields(line[colon + 1:], context.temp_allocator)
			if len(f) < 9 do continue
			rx, _ := strconv.parse_u64(f[0])
			tx, _ := strconv.parse_u64(f[8])
			bytes += rx + tx
		}
		if b.net_prev > 0 && bytes >= b.net_prev do rate = f32(bytes - b.net_prev)
		b.net_prev = bytes
	}
	b.stats[3] = clamp(math.log10(1 + rate) / 7, 0, 1)
	for &st in b.stats_text do delete(st)
	b.stats_text[0] = fmt.aprintf("CPU %3d%%", int(b.stats[0] * 100))
	b.stats_text[1] = fmt.aprintf("RAM %3d%%", int(b.stats[1] * 100))
	b.stats_text[2] = fmt.aprintf("TMP %3dC", int(temp))
	b.stats_text[3] = fmt.aprintf("NET %s", human_rate(rate))
}

@(private = "file")
human_rate :: proc(r: f32) -> string {
	if r > 1e6 do return fmt.tprintf("%.1fM", r / 1e6)
	if r > 1e3 do return fmt.tprintf("%.0fK", r / 1e3)
	return fmt.tprintf("%.0fB", r)
}

// ---------------------------------------------------------------------------- drawing

MIRROR_Y :: Mat4{1, 0, 0, 0, 0, -1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}

// Emissive text on a plane through `origin` (the anchor at the text's vertical centre).
world_text :: proc(out: ^[dynamic]Draw, id: string, font: ^Font, text: string, px: f32, origin: Vec3, rot: Quat, right: Vec3, height: f32, align: Align, color: Vec3, intensity: f32, mode: f32 = 0, lines: f32 = 0) {
	if text == "" || intensity <= 0.001 do return
	tt := ui_text_texture(id, font, text, px)
	if texture_get(tt.texture) == nil do return
	k := height / px
	w := f32(tt.size.x) * k
	h := f32(tt.size.y) * k
	pad := f32(tt.pad) * k
	cx: f32
	switch align {
	case .Left:   cx = w * 0.5 - pad
	case .Center: cx = 0
	case .Right:  cx = -w * 0.5 + pad
	}
	append(out, Draw {
		mesh = &scene.quad, model = trs(origin + right * cx, rot, {w, h, 1}), color = {color.r, color.g, color.b, 1},
		texture = tt.texture, effect = .Screen_Text, intensity = intensity, opacity = 1, blend = .Additive,
		no_depth_write = true, extra = {mode, lines * h / height, 0},
	})
}

@(private = "file")
cylinder :: proc(a, b: Vec3, radius: f32) -> Mat4 {
	dir := b - a
	l := linalg.length(dir)
	axis := linalg.cross(Vec3{0, 1, 0}, dir / l)
	rot: Quat = 1
	if linalg.length(axis) > 1e-5 {
		rot = quat_axis_angle(axis, math.acos(clamp(linalg.dot(Vec3{0, 1, 0}, dir / l), -1, 1)))
	} else if dir.y < 0 {
		rot = quat_axis_angle({1, 0, 0}, math.PI)
	}
	return trs(a, rot, {radius, l, radius})
}

@(private = "file")
screen_point :: proc(s: ^Screen, x, y: f32) -> Vec3 {
	return s.pos + s.right * x + s.up * y + s.normal * 0.004
}

@(private = "file")
prop_hover :: proc(kind: Prop_Kind, index: int) -> f32 {
	for &p in booth.props do if p.kind == kind && p.index == index do return p.hover
	return 0
}

// One CRT: shell, glass, chin controls and, when it is empty, its idle text.
@(private = "file")
draw_monitor :: proc(solid, trans, glow: ^[dynamic]Draw, ws: ^Workspace, i: int) {
	b := &booth
	s := &ws.screen
	hotspot := &scene.hotspots[ws.hotspot]
	w, h := s.height * s.aspect, s.height
	world := trs(s.pos, s.rot, 1)
	power := b.power_anim[i]

	draw_model(solid, trans, &b.monitor[i], world, hotspot.hover * 0.6)

	// the picture: the workspace's desktop, drawn into its texture (booth_paint_screen and
	// tiling.odin scene_build_windows), on the phosphor inside the tube
	append(solid, screen_surface_draw(ws, i))
	// the faceplate: the screen's own surface (the same size and curve as the picture,
	// running on under the bezel), a few millimetres in front of it, catching the light
	// Docked, the glass's reflections are turned down to a third of the GLARE knob (so the
	// desktop stays readable): at the default 15% that is about 5%, which no one can see, yet
	// it would run every light over the whole screen. Below that it is left out.
	glass_model := screen_surface_model(s) * T({0, 0, 0.003})
	if s.glare * (1 - 0.65 * s.focus) >= 0.06 || hotspot.hover > 0.01 {
		append(trans, Draw {
			mesh = &s.surface, model = glass_model, effect = .Metal, blend = .Screen, opacity = 1,
			color = {1, 1, 1, 1}, extra = {9, s.focus, s.glare}, highlight = hotspot.hover * 0.6, no_depth_write = true,
		})
	}
	// bullet holes in the glass, each laid on the dome where it hit
	if b.hole_count[i] > 0 && !b.hole_tex_tried do hole_textures_load()
	for k in 0 ..< min(b.hole_count[i], MAX_HOLES) {
		hl := b.holes[i][k]
		age := scene.time - hl.born
		if age > HOLE_LIFE do continue
		fade := clamp((HOLE_LIFE - age) / 4, 0, 1)
		dims := s.surface_dims
		bulge := dims.z
		ex, ey := 2 * hl.pos.x / max(dims.x, 1e-4), 2 * hl.pos.y / max(dims.y, 1e-4)
		z := tube_bulge_z(bulge, ex, ey) + 0.0038 // on the glass (the screen surface + 3 mm)
		n := linalg.normalize(Vec3{bulge * ex * 2 / max(dims.x, 1e-4), bulge * ey * 2 / max(dims.y, 1e-4), 1})
		xa := linalg.normalize(linalg.cross(Vec3{0, 1, 0}, n))
		ya := linalg.cross(n, xa)
		sz := hl.size
		// turned by the hole's own angle, so the same texture never looks the same twice
		ca, sa := math.cos(hl.angle), math.sin(hl.angle)
		xa, ya = xa * ca + ya * sa, ya * ca - xa * sa
		local := Mat4 {
			xa.x * sz, ya.x * sz, n.x, hl.pos.x,
			xa.y * sz, ya.y * sz, n.y, hl.pos.y,
			xa.z * sz, ya.z * sz, n.z, z,
			0, 0, 0, 1,
		}
		tex := b.hole_tex[int(hl.seed) % HOLE_VARIANTS]
		append(trans, Draw {
			mesh = &scene.quad, model = screen_surface_model(s) * local, effect = .Metal, blend = .Screen, opacity = 1,
			color = {1, 1, 1, 1}, extra = {13, hl.seed, fade}, no_depth_write = true,
			texture = tex, uv_rect = {1 if texture_get(tex) != nil else 0, 0, 0, 0},
		})
	}

	// chin: power button (sunk in when off), LED, channel knob
	cy := -h * 0.5 - (BEZEL + CHIN) * 0.5 - 0.006
	draw_model(solid, trans, &b.button, world * T({w * 0.5 - 0.02, cy, 0.019 + (0 if b.power[i] else -0.003)}), prop_hover(.Monitor_Power, i))
	led_col := Vec3{0.15, 1.0, 0.35} if b.power[i] else Vec3{1.0, 0.08, 0.05}
	append(solid, Draw {
		mesh = &b.led, model = world * T({w * 0.5 - 0.05, cy, 0.016}) * Y2Z(), color = {led_col.r, led_col.g, led_col.b, 1},
		effect = .Neon, intensity = 5 if b.power[i] else 1.5, opacity = 1,
	})
	draw_model(solid, trans, &b.knob_s, world * T({w * 0.5 - 0.1, cy, 0.016}) * R({0, 0, 1}, -b.channel_turn[i]), prop_hover(.Monitor_Channel, i))
	tv_controls_draw(solid, trans, glow, ws, i, world, power)
}

// A CRT's own picture, painted into its screen texture under the windows: its idle
// animation (booth.slang crt_* scenes), and with no windows the workspace's label and,
// on the workspace you are on, a hint.
booth_paint_screen :: proc(ws: ^Workspace, i: int, out: ^[dynamic]Draw) {
	b := &booth
	s := &ws.screen
	D := desk_size(s)
	has_window := ws_window_count(ws) > 0
	data: [4]f32
	if s.style == 7 do data = b.stats
	dim := f32(1) if has_window else s.focus * 0.7
	append(out, Draw {
		mesh = &scene.quad, model = target_quad(D, 0, 0, D.x, D.y), clip_space = true, effect = .Wallpaper,
		color = data, uv_rect = {D.x, D.y, 0, 0}, extra = {f32(s.style), dim, 0}, opacity = 1,
	})
	if has_window do return

	text :: proc(out: ^[dynamic]Draw, D: Vec2, id: string, font: ^Font, t: string, height, x, y: f32, align: Align, color: Vec3, a: f32) {
		tt := ui_text_texture(id, font, t, math.round(height))
		if texture_get(tt.texture) == nil do return
		w, h := f32(tt.size.x), f32(tt.size.y)
		pad := f32(tt.pad)
		tx := x - pad
		switch align {
		case .Left:
		case .Center: tx = x - w * 0.5
		case .Right:  tx = x - (w - pad)
		}
		append(out, Draw {
			mesh = &scene.quad, model = target_quad(D, math.round(tx), math.round(y - h * 0.5), w, h), clip_space = true,
			color = {color.r, color.g, color.b, 1}, texture = tt.texture, effect = .UI_Text, opacity = a,
		})
	}
	// Lay the text out inside what the bezel leaves visible from the docked camera
	// (tiling.odin visible_area): the picture runs on under the lip, so a fixed fraction
	// of the desktop puts the label half under the frame. The margin also clears the
	// tube's rounded corners.
	area := screen_text_area(s)
	tint := linalg.lerp(s.tint, Vec3{1, 1, 1}, 0.35)
	lh := D.y * 0.055
	label := fmt.tprintf("%02d %s", i + 1, ws.name)
	lx, ly := area[0], area[1] + lh * 0.5
	text(out, D, fmt.tprintf("mon.label.%d", i), &ui.font_mono_bold, label, lh, lx, ly, .Left, tint, 1)
	if s.style == 7 {
		for k in 0 ..< 4 {
			text(out, D, fmt.tprintf("mon.stat.%d.%d", i, k), &ui.font_mono_bold, b.stats_text[k], D.y * 0.085, lx, area[1] + area[3] * (0.25 + f32(k) * 0.2), .Left, {0.4, 0.95, 1.0}, 1)
		}
	}
	if s.focus > 0.01 {
		a := s.focus
		hint := fmt.tprintf("[ %s+Q ]  OPEN A TERMINAL", strings.to_upper(scene.mod_name, context.temp_allocator))
		blink := 0.75 + 0.25 * math.sin(scene.time * 3)
		hh := D.y * 0.034
		hx, hy := area[0] + area[2] * 0.5, area[1] + area[3] - hh * 1.5
		text(out, D, fmt.tprintf("mon.hint.%d", i), &ui.font_mono_bold, hint, hh, hx, hy, .Center, {0.4, 0.95, 1.0}, a * blink)
	}
}

booth_build_draws :: proc(draws, refl: ^[dynamic]Draw) {
	b := &booth
	cam := &scene.camera
	t := scene.time

	// (the sky goes into the scene after the opaque surfaces: see the draw order below)
	sky := Draw{mesh = &scene.sky, model = trs(cam.eye, 1, 10), effect = .Booth_Sky, opacity = 1, no_depth_write = true}
	append(refl, sky)

	// Everything that has a reflection in the street: opaque, transparent, glowing.
	solid := make([dynamic]Draw, context.temp_allocator)
	trans := make([dynamic]Draw, context.temp_allocator)
	glow := make([dynamic]Draw, context.temp_allocator)

	for &ws, i in scene.workspaces do draw_monitor(&solid, &trans, &glow, &ws, i)

	// interactive parts first (they are in front), then the baked structure
	// radio knobs and power button
	draw_model(&solid, &trans, &b.button, b.radio * T({0.245, -0.11, 0.003 if b.radio_on else 0}), prop_hover(.Radio_Power, 0))
	draw_model(&solid, &trans, &b.knob_l, b.radio * T({0.18, 0.04, 0}) * R({0, 0, 1}, -b.needle * 5), prop_hover(.Radio_Tune, 0))
	draw_model(&solid, &trans, &b.knob_s, b.radio * T({0.18, -0.075, 0}) * R({0, 0, 1}, 1.2 - f32(b.volume) * 1.2), prop_hover(.Radio_Volume, 0))
	// tape deck piano keys: PLAY stays down while playing, with a green LED above it
	for i in 0 ..< 2 {
		hd := prop_hover(.Deck, i)
		for k in 0 ..< 6 {
			x := -0.21 + f32(k) * 0.084
			down := b.key_press[i] * 0.008 if k == 1 else 0
			if k == 3 do down = math.sin(b.next_press[i] * math.PI) * 0.008
			draw_model(&solid, &trans, &b.key, b.decks[i] * T({x, -0.09 - down * 0.3, 0.012 - down}), hd)
		}
		if b.deck_playing[i] {
			append(&solid, Draw {
				mesh = &b.led, model = b.decks[i] * T({-0.126, -0.052, 0.0}) * Y2Z(), color = {0.2, 1.0, 0.4, 1},
				effect = .Neon, intensity = 5, opacity = 1,
			})
		}
	}
	// BT LINK: knob, buttons, LEDs and the neon headphones
	{
		fr := b.bt_frame
		snap := bt_snapshot()
		sel, has := bt_selected(&snap)
		linked := has && sel.connected
		draw_model(&solid, &trans, &b.knob_s, fr * T({BT_KNOB_X, BT_CONTROL_Y, 0}) * R({0, 0, 1}, -b.bt_turn), prop_hover(.Bt_Select, 0))
		for k in 0 ..< 2 {
			x := BT_LINK_X if k == 0 else BT_SCAN_X
			down := math.sin(b.bt_press[k] * math.PI) * 0.004
			draw_model(&solid, &trans, &b.button, fr * T({x, BT_CONTROL_Y, -down}), prop_hover(.Bt_Link if k == 0 else .Bt_Scan, 0))
		}
		// LEDs over the buttons: LINK is lit while connected and blinks while linking;
		// SCAN blinks while searching
		blink := f32(1) if math.mod(t * 3, 1) < 0.5 else 0.15
		link_led := f32(1) if linked else 0.0
		if snap.busy == "CONNECTING" || snap.busy == "PAIRING" || snap.busy == "DISCONNECTING" do link_led = blink
		scan_led := blink if snap.busy == "SCANNING" else 0
		for led, k in ([2]f32{link_led, scan_led}) {
			x := BT_LINK_X if k == 0 else BT_SCAN_X
			append(&solid, Draw {
				mesh = &b.led, model = fr * T({x, BT_CONTROL_Y + 0.028, 0}) * Y2Z(), color = {BT_BLUE.r, BT_BLUE.g, BT_BLUE.b, 1},
				effect = .Neon, intensity = 0.3 + 5 * led, opacity = 1,
			})
		}
		// the neon headphones, top right: a dim tube when idle, bright blue when linked
		append(&glow, Draw {
			mesh = &b.headphones, model = fr * T({0.17, 0.118, 0.006}) * S({0.017, 0.017, 0.017}), color = {BT_BLUE.r, BT_BLUE.g, BT_BLUE.b, 1},
			effect = .Neon, intensity = 0.4 + 6 * b.bt_glow, opacity = 1,
		})
	}

	// the pistol: on the counter, or in your hand, first-person: low on the right, pointing
	// at the crosshair, swinging a little behind as you turn, breathing, kicking up on a shot
	if b.gun_held {
		gc := &scene.camera
		fwd := linalg.normalize(gc.target - gc.eye)
		right := linalg.normalize(linalg.cross(fwd, gc.up))
		up := linalg.cross(right, fwd)
		// drawn at half size and half the distance: it looks the same, and it stays clear
		// of a TV the camera is docked close to
		breath := Vec2{math.sin(scene.time * 1.1) * 0.0007, math.sin(scene.time * 2.2) * 0.0005}
		base := gc.eye + fwd * 0.15 + right * (0.06 - b.gun_sway.x * 0.05 + breath.x) - up * (0.045 - b.gun_sway.y * 0.05 - breath.y)
		aim := linalg.normalize(gc.eye + fwd * 3 - base)
		aim = linalg.normalize(aim - right * b.gun_sway.x * 0.6 + up * b.gun_sway.y * 0.6)
		base -= aim * 0.012 * b.gun_recoil
		aim = linalg.normalize(aim + up * 0.35 * b.gun_recoil)
		zx := -aim
		xx := linalg.normalize(linalg.cross(up, zx))
		yx := linalg.cross(zx, xx)
		k := f32(0.5)
		m := Mat4 {
			xx.x * k, yx.x * k, zx.x * k, base.x,
			xx.y * k, yx.y * k, zx.y * k, base.y,
			xx.z * k, yx.z * k, zx.z * k, base.z,
			0, 0, 0, 1,
		}
		m = m * R({0, 1, 0}, 0.3) * R({0, 0, 1}, -0.18) // turned a little: you see its side
		draw_model(&solid, &trans, &b.gun, m)
		gun_neon(&solid, m)
		b.gun_muzzle = xf_point(m, {0, 0.026, -0.178})
		if b.gun_flash > 0 {
			append(&glow, Draw {
				mesh = &scene.quad, model = billboard(b.gun_muzzle, Vec2(0.05 * b.gun_flash + 0.01)), color = {1.0, 0.7, 0.3, 1},
				effect = .Glow, intensity = 12 * b.gun_flash, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
	} else {
		draw_model(&solid, &trans, &b.gun, b.gun_frame, prop_hover(.Gun, 0))
		gun_neon(&solid, b.gun_frame)
	}
	gun_tracers_draw(&glow)

	// Speakers move with what is really playing (audio.odin): the woofer follows the bass
	// and punches out on every kick, its surround bulges with it, the tweeter shivers with
	// the treble and the ports glow and breathe with the low end.
	sv := &sound_view
	loud := 0.35 + 0.65 * f32(b.volume) / 2
	port_col := PALETTES[b.palette][1]
	for i in 0 ..< 2 {
		hv := prop_hover(.Speaker, i)
		exc := (sv.low * 0.006 + sv.punch * sv.punch * 0.014) * loud + math.sin(b.thump[i] * math.PI) * 0.014
		wf := b.speakers[i] * T(SPEAKER_WOOFER) * S(SPEAKER_WOOFER_SCALE)
		draw_model(&solid, &trans, &b.cone, wf * T({0, 0, exc}), hv)
		draw_model(&solid, &trans, &b.surround, wf * T({0, 0, exc * 0.3}) * S({1, 1, 1 + exc * 60}), hv)
		shiver := sv.high * loud * 0.0012 * (hash1(t * 61 + f32(i) * 7) - 0.5)
		draw_model(&solid, &trans, &b.tweeter, b.speakers[i] * T(SPEAKER_TWEETER + {0, 0, shiver}), hv)
		glow := 0.25 + 7 * (sv.low * 0.5 + sv.punch * 0.6) * loud
		for pc in SPEAKER_PORTS {
			append(&solid, Draw {
				mesh = &b.port_ring, model = b.speakers[i] * T(pc + {0, 0, -0.007}) * S(1 + exc * 2), color = {port_col.r, port_col.g, port_col.b, 1},
				effect = .Neon, intensity = glow, opacity = 1,
			})
		}
	}
	draw_model(&solid, &trans, &b.fan, b.fan_frame * T({0, 0, -0.1}) * R({0, 0, 1}, b.fan_angle), prop_hover(.Fan, 0))
	// drawers slide out on their trays
	for i in 0 ..< 12 {
		k := ease_in_out_cubic(b.drawer_anim[i])
		m := b.drawers[i] * T({0, 0, k * 0.32})
		draw_model(&solid, &trans, &b.drawer, m, prop_hover(.Drawer, i))
		if k > 0.01 {
			draw_model(&solid, &trans, &b.tray, m)
			if !drawers_has_apps(i) do draw_model(&solid, &trans, &b.drawer_items[i], m)
		}
	}
	drawers_build_draws(&solid, &glow)
	// the LIGHTS selector with an LED per colour scheme, and the RAIN switch
	{
		p := &b.props[b.lights_prop]
		c, r := prop_box(p)
		fr := trs(c, r, 1) * T({0, 0, -0.02})
		draw_model(&solid, &trans, &b.knob_l, fr * R({0, 0, 1}, 1.2 - f32(b.palette) * 0.8), p.hover)
		for k in 0 ..< len(PALETTES) {
			a := 1.2 - f32(k) * 0.8
			col := PALETTES[k][0]
			append(&solid, Draw {
				mesh = &b.led, model = fr * T({-math.sin(a) * 0.065, math.cos(a) * 0.065, 0}) * Y2Z(), color = {col.r, col.g, col.b, 1},
				effect = .Neon, intensity = 6 if k == b.palette else 0.6, opacity = 1,
			})
		}
		q := &b.props[b.rain_prop]
		c, r = prop_box(q)
		draw_model(&solid, &trans, &b.knob_l, trs(c, r, 1) * T({0, 0, -0.03}) * R({0, 0, 1}, f32(b.rain_level) * 1.0 - 1.0), q.hover)
	}
	// loose objects at their simulated poses
	for o, i in physics.objects do if o.kind < len(Loose_Kind) do draw_model(&solid, &trans, &loose_models[Loose_Kind(o.kind)], physics_object_matrix(i), o.hover)
	// the floor TV
	draw_model(&solid, &trans, &b.tv, b.tv_frame, prop_hover(.Floor_TV, 0))
	append(&solid, Draw {
		mesh = &b.tv_glass, model = b.tv_frame, effect = .Monitor, opacity = 1,
		uv_rect = {0.3, 0.23, 0, 0}, highlight = 1, extra = {f32(b.tv_style), b.tv_kick + 0.12, 0.7},
	})

	// baked structure: full detail in the scene, low-poly stand-ins in the reflection
	scene_static := make([dynamic]Draw, context.temp_allocator)
	refl_static := make([dynamic]Draw, context.temp_allocator)
	for &p in b.statics do append(&scene_static if p.key.kind != 6 else &trans, key_draw(p.key, &p.mesh, 1))
	for &p in b.refl_statics do append(&refl_static, key_draw(p.key, &p.mesh, 1))

	// device faces with live parameters
	b.faces[b.vu_faces[0]].uv_rect.x = sound_view.low
	b.faces[b.vu_faces[1]].uv_rect.x = sound_view.high
	for i in 0 ..< 2 do b.faces[b.cassettes[i]].uv_rect = {b.reel[i], f32(i), 0, 0}
	// The decks' level displays show whatever is playing, like a deck's meters monitoring
	// its input: brightest on the deck that is playing, dimmer for the radio or the other
	// deck, and only the faint unlit segments when everything is quiet.
	{
		eq := audio_eq_data()
		any_playing := b.radio_on || b.deck_playing[0] || b.deck_playing[1]
		for i in 0 ..< 2 {
			lit := f32(1) if b.deck_playing[i] else 0.45 if any_playing else 0
			b.faces[b.deck_levels[i]].uv_rect = eq if any_playing else {}
			b.faces[b.deck_levels[i]].extra[2] = lit
		}
	}
	// the cassette labels name the track on each tape
	for i in 0 ..< 2 {
		tt := ui_text_texture(fmt.tprintf("deck.label.%d", i), &ui.font_cjk, music_tape_label(i), 48)
		if texture_get(tt.texture) == nil do continue
		lh := f32(0.017)
		lw := min(lh * f32(tt.size.x) / f32(tt.size.y), 0.29)
		append(&solid, Draw {
			mesh = &scene.quad, model = b.decks[i] * T({DECK_DOOR_X, 0.0785, 0.0036}) * S({lw, lh, 1}), color = {1, 1, 1, 1},
			texture = tt.texture, effect = .Metal, opacity = 1, extra = {3, 0, 0},
		})
	}
	b.faces[b.band_face].uv_rect = {b.needle, 1 if b.radio_on else 0, 0, 0}
	b.faces[b.lcd_face].uv_rect = {1 if b.radio_on else 0, 0, 0, 0}
	for k in 0 ..< 4 do b.faces[b.rack_faces[k]].uv_rect = {clamp(b.rack_boot * 0.6 - f32(k) * 0.25, 0, 1), 0, 0, 0}
	fan_glows := [3]f32{0.15, 0.7, 1.0}
	for gi in b.glow_faces {
		c := PALETTES[b.palette][0]
		b.faces[gi].color = {c.r, c.g, c.b, 1}
		b.faces[gi].extra[2] = fan_glows[b.fan_speed]
	}
	for f in b.faces do append(&solid, f)

	// neon
	for n in b.neon {
		col := n.color if n.role < 0 else PALETTES[b.palette][n.role]
		append(&solid, Draw {
			mesh = &b.tube, model = cylinder(n.a, n.b, n.radius), color = {col.r, col.g, col.b, 1},
			effect = .Neon, intensity = n.intensity * flicker(n.flicker), opacity = 1,
		})
	}
	for p, i in b.lamps {
		lv := b.lamp_level[i]
		append(&solid, Draw {
			mesh = &b.bulb, model = trs(p, 1, 1), color = {WARM.r, WARM.g, WARM.b, 1},
			effect = .Neon, intensity = 0.12 + 3.3 * lv, opacity = 1, highlight = prop_hover(.Lamp, i),
		})
		if lv > 0.02 {
			append(&glow, Draw {
				mesh = &scene.quad, model = billboard(p, 0.9), color = {1.0, 0.5, 0.2, 1},
				effect = .Glow, intensity = 0.35 * lv, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
	}
	for p in b.string_bulbs {
		append(&solid, Draw{mesh = &b.bulb, model = trs(p, 1, 0.35), color = {WARM.r, WARM.g, WARM.b, 1}, effect = .Neon, intensity = 3, opacity = 1})
		append(&glow, Draw {
			mesh = &scene.quad, model = billboard(p, 0.35), color = {1.0, 0.55, 0.25, 1},
			effect = .Glow, intensity = 0.3, opacity = 1, blend = .Additive, no_depth_write = true,
		})
	}
	for sg in b.signs {
		world_text(&glow, sg.id, sg.font, sg.text, 96, sg.pos, sg.rot, sg.right, sg.height, .Center, sg.color, sg.intensity * flicker(sg.flicker), 1)
	}
	// the radio's LCD: the station for a few seconds after tuning, otherwise the clock
	if b.radio_on {
		pulse := scene.hotspots[scene.clock_hotspot].pulse if scene.clock_hotspot >= 0 else 0
		text: string
		if t - b.tuned_at < 3 {
			st := STATIONS[b.station]
			text = fmt.tprintf("%.1f %s", st.freq, st.name) if st.style != .Static else st.name
		} else {
			text = local_time_string(strings.clone_to_cstring(scene.clock_format, context.temp_allocator))
		}
		lcd_h := min(0.05, 0.285 / (f32(len(text)) * 0.443)) // long names shrink to fit the glass
		world_text(&glow, "radio.lcd", &ui.font_mono_bold, text, 64, xf_point(b.radio, {-0.08, 0.05, 0.0045}), frame_rot(b.radio), xf_dir(b.radio, {1, 0, 0}), lcd_h, .Center, {1.0, 0.42, 0.08}, 4 * (1 + pulse * 2), 2, 14)
	}

	// BT LINK's display: the selected device on top, what it is doing underneath
	{
		fr := b.bt_frame
		snap := bt_snapshot()
		sel, has := bt_selected(&snap)
		top, bottom, count := "BLUETOOTH", "", ""
		switch {
		case snap.status == .Starting:   bottom = "STARTING"
		case snap.status == .No_Tool:    bottom = "INSTALL BLUEZ-UTILS"
		case snap.status == .No_Adapter: bottom = "NO ADAPTER"
		case !has:
			top = "NO HEADPHONES"
			bottom = "PAIRING MODE + SCAN" if snap.status == .Ready else "OFF  SCAN TURNS IT ON"
		case:
			top = strings.to_upper(sel.name, context.temp_allocator)
			count = fmt.tprintf("%d/%d", index_of_device(&snap, sel.mac) + 1, len(snap.devices))
			bottom = "CONNECTED" if sel.connected else "PAIRED  LINK TO CONNECT" if sel.paired else "NEW  LINK TO PAIR"
		}
		if snap.busy != "" do bottom = fmt.tprintf("%s...", snap.busy)
		else if snap.failed != "" && time.duration_seconds(time.tick_since(snap.fail_at)) < 5 do bottom = snap.failed
		xr := xf_dir(fr, {1, 0, 0})
		rot := frame_rot(fr)
		top_h := min(f32(0.026), 0.30 / (f32(max(len(top), 1)) * 0.6))
		world_text(&glow, "bt.top", &ui.font_mono_bold, top, 64, xf_point(fr, {-BT_DISPLAY_W * 0.5 + 0.015, BT_DISPLAY_Y + 0.022, 0.0045}), rot, xr, top_h, .Left, VFD_CYAN, 2.2, 2, 12)
		world_text(&glow, "bt.count", &ui.font_mono_bold, count, 64, xf_point(fr, {BT_DISPLAY_W * 0.5 - 0.015, BT_DISPLAY_Y + 0.022, 0.0045}), rot, xr, 0.018, .Right, VFD_CYAN, 1.4, 2, 12)
		bottom_h := min(f32(0.017), 0.36 / (f32(max(len(bottom), 1)) * 0.6))
		color := BT_BLUE * 1.4 if has && sel.connected && snap.busy == "" else VFD_CYAN
		world_text(&glow, "bt.bottom", &ui.font_mono_bold, bottom, 64, xf_point(fr, {-BT_DISPLAY_W * 0.5 + 0.015, BT_DISPLAY_Y - 0.024, 0.0045}), rot, xr, bottom_h, .Left, color, 1.8, 2, 12)
	}

	// The mirrored scene goes to the reflection pass; the street samples it.
	view, proj := camera_view_proj()
	planes := frustum_planes(proj * view)
	emit :: proc(draws: ^[dynamic]Draw, list: []Draw, mirror: bool, planes: ^[6]Vec4) {
		for d in list {
			md := d
			if mirror {
				md.model = MIRROR_Y * d.model
				// tiny parts are sub-pixel in the low-resolution reflection
				ext := (d.mesh.bounds_max - d.mesh.bounds_min) * linalg.length(d.model[0].xyz)
				if max(ext[0], max(ext[1], ext[2])) < 0.08 do continue
			}
			if !draw_visible(&md, planes) do continue
			append(draws, md)
		}
	}
	emit(refl, solid[:], true, &planes)
	emit(refl, refl_static[:], true, &planes)
	emit(refl, trans[:], true, &planes)
	emit(refl, glow[:], true, &planes)
	// Draw order, nearest and biggest first. The GPU tests depth *before* running a pixel's
	// shader (no shader here discards or writes depth), so whatever is drawn first hides what
	// is behind it for free, and the booth's noise-heavy materials are expensive to shade.
	// The TV screens first: docked, one fills nine tenths of the view, and drawn last (as it
	// was) every booth pixel behind it was shaded and then painted over. The street, then the
	// sky (pinned to the far plane: it only fills what nothing else covered) after everything
	// opaque; then the transparent and glowing things, which must come after what they cover.
	screens := make([dynamic]Draw, context.temp_allocator)
	rest := make([dynamic]Draw, context.temp_allocator)
	for d in solid do append(&screens if d.effect == .Tube else &rest, d)
	emit(draws, screens[:], false, &planes)
	emit(draws, rest[:], false, &planes)
	emit(draws, scene_static[:], false, &planes)
	append(draws, Draw {
		mesh = &scene.quad, model = trs({0, 0, 2}, quat_axis_angle({1, 0, 0}, -math.PI / 2), {60, 60, 1}),
		effect = .Floor, opacity = 1, reflection = true,
	})
	append(draws, sky)
	emit(draws, trans[:], false, &planes)
	emit(draws, glow[:], false, &planes)

	// Docked on a workspace the screen fills the view: no rain or haze in front of it.
	if camera_settled() do return

	// Rain: streaks lit by the booth, thinning out with distance from it.
	fwd := linalg.normalize(cam.target - cam.eye)
	active := int(f32(RAIN_COUNT) * b.rain_amount)
	for d, i in b.rain {
		if i >= active do break
		rel := d.pos - cam.eye
		if linalg.dot(rel, fwd) < 0.4 do continue
		dir := linalg.normalize(Vec3{0.6, -d.speed, 0})
		view := linalg.normalize(rel)
		x := linalg.normalize(dir - view * linalg.dot(dir, view))
		y := linalg.cross(view, x)
		l, wdt := f32(0.22), f32(0.006)
		lit := 0.25 + 1.6 * math.exp(-linalg.length(d.pos - Vec3{0, 1.8, 0.8}) / 1.6)
		append(draws, Draw {
			mesh = &scene.quad, model = Mat4 {
				x.x * l, y.x * wdt, view.x, d.pos.x,
				x.y * l, y.y * wdt, view.y, d.pos.y,
				x.z * l, y.z * wdt, view.z, d.pos.z,
				0, 0, 0, 1,
			},
			color = {d.tint.r, d.tint.g, d.tint.b, 1}, effect = .Glow, intensity = lit * (1 + b.flash * 2),
			opacity = 1, blend = .Additive, no_depth_write = true,
		})
	}

	// Low haze drifting in the alley, tinted by the neon.
	pa, pb := PALETTES[b.palette][0], PALETTES[b.palette][1]
	Haze_Sprite :: struct {
		p: Vec3,
		s: f32,
		c: Vec3,
	}
	haze := [?]Haze_Sprite {
		{{-2.9, 0.6, 1.6}, 3.2, pa * 0.8},
		{{3.0, 0.8, 1.9}, 3.4, pb * 0.8},
		{{0.0, 0.3, 2.4}, 4.0, (pa + pb) * 0.4},
		{{-1.2, 3.4, 1.2}, 3.0, pa},
		{{1.6, 3.6, 1.4}, 3.0, pb * 0.7},
	}
	for hz, i in haze {
		p := hz.p + Vec3{math.sin(t * 0.07 + f32(i)) * 0.4, 0, 0}
		append(draws, Draw {
			mesh = &scene.quad, model = billboard(p, hz.s), color = {hz.c.r, hz.c.g, hz.c.b, 1},
			effect = .Glow, intensity = 0.05, opacity = 1, blend = .Additive, no_depth_write = true,
		})
	}
}

booth_uniforms :: proc(u: ^Frame_Uniforms) {
	b := &booth
	n := 0
	push :: proc(u: ^Frame_Uniforms, n: ^int, a, bb: Vec3, range: f32, c: Vec3) {
		if n^ >= MAX_LIGHTS do return
		u.lights_a[n^] = {a.x, a.y, a.z, range}
		u.lights_b[n^] = {bb.x, bb.y, bb.z, 0}
		u.lights_c[n^] = {c.r, c.g, c.b, 0}
		n^ += 1
	}
	// the pistol's muzzle flash lights up the booth for a moment
	if b.gun_flash > 0 do push(u, &n, b.gun_muzzle, b.gun_muzzle, 3.5, Vec3{1.0, 0.65, 0.3} * 9 * b.gun_flash)
	// Monitor glow: the main screen on its own, the others in groups.
	groups := [4][]int{{0}, {1, 7}, {2, 3}, {4, 5, 6, 8}}
	for g in groups {
		sum: Vec3
		lo, hi := Vec3{1e9, 1e9, 1e9}, Vec3{-1e9, -1e9, -1e9}
		for i in g {
			if i >= len(scene.workspaces) do continue
			ws := &scene.workspaces[i]
			s := &ws.screen
			c := s.tint if ws_window_count(ws) == 0 else Vec3{0.6, 0.68, 0.9}
			sum += c * s.height * s.height * s.aspect * (0.55 + 0.45 * scene.hotspots[ws.hotspot].veins) * b.power_anim[i]
			p := s.pos + s.normal * 0.6
			lo = linalg.min(lo, p)
			hi = linalg.max(hi, p)
		}
		if lo.x > hi.x do continue
		mid := (lo + hi) * 0.5
		push(u, &n, {lo.x, mid.y, mid.z}, {hi.x, mid.y, mid.z}, 2.6, sum * 2.6)
	}
	fan_glows := [3]f32{0.15, 0.7, 1.0}
	for l in b.lights {
		c := l.color if l.role < 0 else PALETTES[b.palette][l.role] * l.color.r
		scale := flicker(l.flicker)
		#partial switch l.group {
		case .Lamp_L: scale *= b.lamp_level[0]
		case .Lamp_R: scale *= b.lamp_level[1]
		case .Fan:    scale *= fan_glows[b.fan_speed]
		}
		push(u, &n, l.a, l.b, l.range, c * scale)
	}
	u.world = {f32(n), BOOTH_FOG, 1, b.flash}
	u.booth_params = {b.rain_amount, b.audio, 0, 0}
	drawers_uniforms(u)
}

booth_shutdown :: proc() {
	b := &booth
	audio_shutdown()
	drawers_shutdown()
	free_model :: proc(m: ^Model) {
		for &p in m.parts do mesh_free_now(&p.mesh)
		delete(m.parts)
	}
	for &p in b.statics do mesh_free_now(&p.mesh)
	delete(b.statics)
	for &p in b.refl_statics do mesh_free_now(&p.mesh)
	delete(b.refl_statics)
	for m in ([]^Mesh{&b.box, &b.tube, &b.bulb, &b.led, &b.globe, &b.filament, &b.headphones, &b.tv_glass, &b.port_ring}) do mesh_free_now(m)
	delete(b.bt_mac)
	for m in ([]^Model{&b.gun, &b.knob_s, &b.knob_l, &b.button, &b.key, &b.fan, &b.cone, &b.surround, &b.tweeter, &b.drawer, &b.tray, &b.tv}) do free_model(m)
	for t in b.hole_tex do texture_release(t)
	for &m in b.drawer_items do free_model(&m)
	for &m in loose_models do free_model(&m)
	for &ls in LOOSE_SHAPES {
		if h, ok := ls.shape.(Phys_Hull); ok do delete(h.points)
	}
	LOOSE_SHAPES = {}
	physics_shutdown()
	for &m in b.monitor do free_model(&m)
	for &g in b.glass do mesh_free_now(&g)
	delete(b.faces)
	delete(b.neon)
	delete(b.lights)
	delete(b.occluders)
	for p in b.props do if p.screen >= 0 do delete(p.name)
	delete(b.props)
	delete(b.glow_faces)
	delete(b.string_bulbs)
	for &st in b.stats_text do delete(st)
	for s in b.signs {
		if strings.has_prefix(s.id, "sign.l.") || strings.has_prefix(s.id, "sign.r.") do delete(s.id)
	}
	delete(b.signs)
}

@(private = "file")
ao_cache_path :: proc() -> string {
	base := os.get_env("XDG_CACHE_HOME", context.temp_allocator)
	if base == "" do base = fmt.tprintf("%s/.cache", os.get_env("HOME", context.temp_allocator))
	return fmt.tprintf("%s/wc/booth-ao.bin", base)
}

@(private = "file")
sorted_keys :: proc(m: map[Mat_Key]Builder) -> []Mat_Key {
	keys := make([dynamic]Mat_Key, context.temp_allocator)
	for k in m do append(&keys, k)
	slice.sort_by(keys[:], proc(a, b: Mat_Key) -> bool {
		if a.effect != b.effect do return a.effect < b.effect
		if a.kind != b.kind do return a.kind < b.kind
		for i in 0 ..< 3 do if a.color[i] != b.color[i] do return a.color[i] < b.color[i]
		return !a.detail && b.detail
	})
	return keys[:]
}

// ---------------------------------------------------------------------------- physics

// The booth's physics world: every occluder box (the console, shelves, monitors, the
// buildings) is a static collider, plus the street, and the loose objects: the crates beside the booth, cans and
// bottles on the counters, a ball and a traffic cone in the street.
@(private = "file")
booth_physics_init :: proc() {
	physics_init()
	if !physics.ok do return
	build_loose_models()
	for o in booth.occluders do physics_add_static_box(o.center, o.axes, o.half)
	X :: Vec3{1, 0, 0}
	Y :: Vec3{0, 1, 0}
	Z :: Vec3{0, 0, 1}
	physics_add_static_box({0, -0.5, 2}, {X, Y, Z}, {30, 0.5, 30}, friction = 0.8) // the street
	// (nothing in front of the camera: a wall there would also catch the pointer's rays;
	// objects thrown out of the alley are put back instead, see physics_update)

	crate :: proc(pos, size: Vec3, yaw: f32, kind: Loose_Kind) {
		physics_add_object(Phys_Box{size * 0.5}, {density = 180, friction = 0.7, restitution = 0.05}, pos, quat_axis_angle({0, 1, 0}, yaw), int(kind), size)
	}
	crate({2.78, 0.22, 2.0}, {0.5, 0.44, 0.45}, 0.2, .Crate_Green)
	crate({2.81, 0.66, 1.95}, {0.42, 0.36, 0.4}, -0.15, .Crate_Wood)
	crate({2.35, 0.18, 2.45}, {0.36, 0.36, 0.36}, 0.6, .Crate_Green)
	// on the counter (top at y 0.96), in the free strip between the devices (their fronts
	// are about 0.64 m out) and the counter's edge (0.86 m), in front of the server rack
	// (not the BT LINK unit, whose buttons they would hide)
	for k in 0 ..< 3 {
		x := 0.40 + f32(k) * 0.16
		p, _, _, _ := arc(x, 0.96 + 0.062, 0.76)
		booth_spawn_at(.Can_Red if k != 1 else .Can_Blue, p, 0)
	}
	{
		p, _, _, _ := arc(1.6, 0.96 + 0.13, 0.75)
		booth_spawn_at(.Bottle, p, 0)
		p, _, _, _ = arc(1.76, 0.96 + 0.13, 0.77)
		booth_spawn_at(.Bottle, p, 0)
	}
	booth_spawn_at(.Ball, {-1.2, 0.12, 2.3}, 0)
	booth_spawn_at(.Cone, {-2.4, 0.24, 1.9}, 0)
}

@(private = "file")
LOOSE_SHAPES: [Loose_Kind]struct {
	shape: Phys_Shape,
	mat:   Phys_Material,
}

// Models and collision shapes. Lathe profiles are {radius, height}, revolved around +y;
// each object's origin is its middle.
@(private = "file")
build_loose_models :: proc() {
	revolve :: proc(profile: []Vec2, sides: int) -> []Vec3 {
		pts := make([dynamic]Vec3, context.allocator)
		for p in profile {
			if p.x <= 0 {
				append(&pts, Vec3{0, p.y, 0})
				continue
			}
			for k in 0 ..< sides {
				a := f32(k) / f32(sides) * 2 * math.PI
				append(&pts, Vec3{math.cos(a) * p.x, p.y, math.sin(a) * p.x})
			}
		}
		return pts[:]
	}
	crate_model :: proc(col: Vec3) -> Model {
		mb: Model_Builder
		mb_add(&mb, paint(col), prim_box({1, 1, 1}, 0.03))
		for k in 0 ..< 3 do mb_add(&mb, paint(col * 0.75), prim_box({1.02, 0.06, 1.02}, 0.01), T({0, (f32(k) - 1) * 0.35, 0}))
		return mb_finish(&mb)
	}
	loose_models[.Crate_Green] = crate_model({0.09, 0.12, 0.10})
	loose_models[.Crate_Wood] = crate_model({0.16, 0.09, 0.05})
	LOOSE_SHAPES[.Crate_Green] = {Phys_Box{0.5}, {}} // sized per object in crate()
	LOOSE_SHAPES[.Crate_Wood] = {Phys_Box{0.5}, {}}

	// a 330 ml can: 6.6 cm wide, 12.2 cm tall, chrome rims
	can_profile := []Vec2{{0, -0.061}, {0.026, -0.061}, {0.033, -0.052}, {0.033, 0.05}, {0.027, 0.061}, {0, 0.061}}
	can_model :: proc(profile: []Vec2, col: Vec3) -> Model {
		mb: Model_Builder
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 5, color = col}, prim_lathe(profile[2:4], 24))
		mb_add(&mb, K_CHROME, prim_lathe(profile[:3], 24))
		mb_add(&mb, K_CHROME, prim_lathe(profile[3:], 24))
		return mb_finish(&mb)
	}
	loose_models[.Can_Red] = can_model(can_profile, {0.55, 0.04, 0.05})
	loose_models[.Can_Blue] = can_model(can_profile, {0.04, 0.12, 0.45})
	can_mat := Phys_Material{density = 400, friction = 0.4, restitution = 0.2}
	LOOSE_SHAPES[.Can_Red] = {Phys_Hull{revolve(can_profile, 12)}, can_mat}
	LOOSE_SHAPES[.Can_Blue] = {Phys_Hull{revolve(can_profile, 12)}, can_mat} // own points: freed separately

	// a green glass bottle, 26 cm
	bottle := []Vec2{{0, -0.13}, {0.034, -0.13}, {0.036, -0.12}, {0.036, 0.02}, {0.03, 0.05}, {0.013, 0.08}, {0.012, 0.12}, {0.014, 0.125}, {0.014, 0.13}, {0, 0.13}}
	{
		mb: Model_Builder
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 6, color = {0.08, 0.32, 0.12}}, prim_lathe(bottle, 24))
		mb_add(&mb, paint({0.5, 0.45, 0.3}), prim_lathe({{0.0362, -0.06}, {0.0362, 0.0}}, 24)) // label
		loose_models[.Bottle] = mb_finish(&mb)
	}
	LOOSE_SHAPES[.Bottle] = {Phys_Hull{revolve(bottle, 10)}, {density = 600, friction = 0.35, restitution = 0.15}}

	// a rubber ball, 24 cm
	{
		prof := make([dynamic]Vec2, context.temp_allocator)
		for k in 0 ..= 16 {
			a := -math.PI / 2 + f32(k) / 16 * math.PI
			append(&prof, Vec2{math.cos(a) * 0.12, math.sin(a) * 0.12})
		}
		mb: Model_Builder
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.45, 0.12, 0.03}}, prim_lathe(prof[:], 32))
		loose_models[.Ball] = mb_finish(&mb)
	}
	LOOSE_SHAPES[.Ball] = {Phys_Sphere{0.12}, {density = 80, friction = 0.6, restitution = 0.7}}

	// a traffic cone with a square foot and a reflective band, 48 cm
	cone := []Vec2{{0, -0.2}, {0.15, -0.2}, {0.15, -0.21}, {0.13, -0.2}, {0.03, 0.26}, {0.022, 0.27}, {0, 0.27}}
	{
		mb: Model_Builder
		orange := Mat_Key{effect = .Metal, kind = 5, color = {0.6, 0.12, 0.01}}
		mb_add(&mb, orange, prim_lathe(cone[3:], 24))
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 4, color = {0.7, 0.7, 0.7}}, prim_lathe({{0.093, 0.0}, {0.077, 0.08}}, 24))
		mb_add(&mb, Mat_Key{effect = .Metal, kind = 2, color = {0.04, 0.04, 0.04}}, prim_box({0.36, 0.03, 0.36}, 0.01), T({0, -0.225, 0}))
		loose_models[.Cone] = mb_finish(&mb)
	}
	foot := []Vec3{{-0.18, -0.24, -0.18}, {0.18, -0.24, -0.18}, {0.18, -0.24, 0.18}, {-0.18, -0.24, 0.18}, {-0.18, -0.21, -0.18}, {0.18, -0.21, -0.18}, {0.18, -0.21, 0.18}, {-0.18, -0.21, 0.18}}
	cone_pts := make([dynamic]Vec3)
	append(&cone_pts, ..foot)
	tip := revolve({{0.022, 0.27}}, 8)
	append(&cone_pts, ..tip)
	delete(tip) // copied into cone_pts
	LOOSE_SHAPES[.Cone] = {Phys_Hull{cone_pts[:]}, {density = 250, friction = 0.8, restitution = 0.1}}
}

// Adds a loose object of a kind at a position (crates get a default size).
booth_spawn_at :: proc(kind: Loose_Kind, pos: Vec3, yaw: f32, spawned := false) -> int {
	if !physics.ok do return -1
	rot := quat_axis_angle({0, 1, 0}, yaw)
	#partial switch kind {
	case .Crate_Green, .Crate_Wood:
		size := Vec3{0.4, 0.36, 0.38}
		return physics_add_object(Phys_Box{size * 0.5}, {density = 180, friction = 0.7, restitution = 0.05}, pos, rot, int(kind), size, spawned)
	}
	ls := LOOSE_SHAPES[kind]
	return physics_add_object(ls.shape, ls.mat, pos, rot, int(kind), 1, spawned)
}

// Drops a random (or named) object from above the street in front of the booth.
booth_spawn :: proc(kind: Maybe(Loose_Kind) = nil) -> bool {
	if !physics.ok do return false
	k := kind.? or_else Loose_Kind(rng_next(&booth.rng) % len(Loose_Kind))
	x := rng_range(&booth.rng, -2.0, 2.0)
	z := rng_range(&booth.rng, 1.2, 2.6)
	i := booth_spawn_at(k, {x, 3.2, z}, rng_range(&booth.rng, 0, 6.28), spawned = true)
	if i >= 0 {
		b3_spin(i)
	}
	return i >= 0
}

@(private = "file")
b3_spin :: proc(i: int) {
	physics_set_velocity(i, {0, -1, 0}, {rng_range(&booth.rng, -3, 3), rng_range(&booth.rng, -3, 3), rng_range(&booth.rng, -3, 3)})
}

booth_loose_kind :: proc(name: string) -> (Loose_Kind, bool) {
	switch name {
	case "crate": return .Crate_Wood, true
	case "can": return .Can_Red, true
	case "bottle": return .Bottle, true
	case "ball": return .Ball, true
	case "cone": return .Cone, true
	}
	return {}, false
}
