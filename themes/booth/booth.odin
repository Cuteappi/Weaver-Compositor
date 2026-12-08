// The neon terminal booth (default theme): a rusted, curved console of CRT monitors in a
// rainy alley. Every monitor is a workspace; flying to one frames its screen at exactly
// 1:1 so the window on it is pixel-perfect. Materials live in themes/booth/shaders/booth.slang and the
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

import "core:fmt"
import "wc:core"
import "core:math"
import "core:math/linalg"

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
	far:   [dynamic]Part, // the same parts, coarser (builder_decimate): drawn from afar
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
	far_statics:  [dynamic]Part, // the same, coarser (builder_decimate): drawn from the overview
	far_cell:     f32,           // its grid (booth_init)
	far:          bool,          // this frame is seen from afar: the coarse copies are drawn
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

@(private)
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

@(private)
arc_point :: proc(x, y, depth: f32) -> Vec3 {
	p, _, _, _ := arc(x, y, depth)
	return p
}

// Local frame at an arc position: x right along the curve, y up, z towards the viewer.
@(private)
F :: proc(x, y, depth: f32) -> Mat4 {
	p, r, _, _ := arc(x, y, depth)
	return trs(p, r, 1)
}

@(private)
T :: proc(v: Vec3) -> Mat4 { return linalg.matrix4_translate_f32(v) }

@(private)
R :: proc(axis: Vec3, angle: f32) -> Mat4 { return linalg.matrix4_from_quaternion_f32(quat_axis_angle(axis, angle)) }

@(private)
S :: proc(v: Vec3) -> Mat4 { return linalg.matrix4_scale_f32(v) }

// Lathes spin around +Y; this stands them up on a face (+Y -> +Z).
@(private)
Y2Z :: proc() -> Mat4 { return R({1, 0, 0}, math.PI / 2) }

@(private)
frame_rot :: proc(m: Mat4) -> Quat { return linalg.quaternion_from_matrix4_f32(m) }

@(private)
xf_point :: proc(m: Mat4, p: Vec3) -> Vec3 { return (m * Vec4{p.x, p.y, p.z, 1}).xyz }

@(private)
xf_dir :: proc(m: Mat4, d: Vec3) -> Vec3 { return (m * Vec4{d.x, d.y, d.z, 0}).xyz }

@(private)
rnd :: proc(lo, hi: f32) -> f32 { return rng_range(&booth.rng, lo, hi) }

// Adds static geometry to its material batch; `occ` registers a box occluder for AO.
@(private)
add :: proc(key: Mat_Key, part: Builder, xf: Mat4, occ: Vec3 = {}) {
	if key not_in booth.batches do booth.batches[key] = builder_make()
	builder_merge(&booth.batches[key], part, xf)
	if occ != {} do append(&booth.occluders, occluder_make(xf, occ))
}

// Small decorative geometry (rivets, knobs, trims, clips, wires).
@(private)
add_detail :: proc(key: Mat_Key, part: Builder, xf: Mat4) {
	k := key
	k.detail = true
	add(k, part, xf)
}

// A bevelled box centred at `xf` (static). Boxes big enough to matter also get a plain
// 24-vertex stand-in for the low-resolution reflection pass.
@(private)
add_box :: proc(key: Mat_Key, xf: Mat4, size: Vec3, r: f32 = 0.006, occlude := true) {
	add(key, prim_box(size, r), xf, size if occlude else {})
	if max(size.x, max(size.y, size.z)) > 0.1 && min(size.x, min(size.y, size.z)) > 0.004 {
		if key not_in booth.refl_batches do booth.refl_batches[key] = builder_make()
		builder_merge(&booth.refl_batches[key], prim_box(size, 0, 1, 100), xf)
	}
}

// Collects the parts of a movable model per material.
@(private)
Model_Builder :: struct {
	parts: map[Mat_Key]Builder,
}

@(private)
mb_add :: proc(mb: ^Model_Builder, key: Mat_Key, part: Builder, xf: Mat4 = 1) {
	if mb.parts == nil do mb.parts = make(map[Mat_Key]Builder, context.temp_allocator)
	if key not_in mb.parts do mb.parts[key] = builder_make()
	builder_merge(&mb.parts[key], part, xf)
}

// Uploads a model without ambient occlusion (small moving parts).
@(private)
mb_finish :: proc(mb: ^Model_Builder, world: Mat4 = 1, ao := false) -> Model {
	m: Model
	for key, &b in mb.parts do model_add_part(&m, &b, key)
	return m
}

// A part of a model, at full detail and in the coarse copy drawn from afar.
@(private)
model_add_part :: proc(m: ^Model, b: ^Builder, key: Mat_Key) {
	append(&m.parts, Part{builder_mesh(b), key})
	append(&m.far, Part{builder_mesh_far(b, key), key})
}

// The coarse copy of a mesh for viewing from afar (booth.far_cell): only for the materials
// that work from the world position (textured ones would smear their UVs).
@(private)
builder_mesh_far :: proc(b: ^Builder, key: Mat_Key) -> Mesh {
	if key.effect != .Metal || key.kind == 3 || key.kind == 6 || key.kind == 8 do return builder_mesh(b)
	far := builder_decimate(b, booth.far_cell, context.temp_allocator)
	return builder_mesh(&far)
}

// A model whose AO is baked together with the static geometry at the end of booth_init;
// `world` places it among the occluders. Its meshes are uploaded into `dst` then.
Pending_Model :: struct {
	parts: map[Mat_Key]Builder,
	world: Mat4,
	dst:   ^Model,
}

@(private)
mb_finish_baked :: proc(mb: ^Model_Builder, world: Mat4, dst: ^Model) {
	append(&booth.pending, Pending_Model{mb.parts, world, dst})
}

@(private)
key_draw :: proc(k: Mat_Key, mesh: ^Mesh, model: Mat4, highlight: f32 = 0) -> Draw {
	return Draw {
		mesh = mesh, model = model, color = {k.color[0], k.color[1], k.color[2], 1}, effect = k.effect,
		opacity = 1, highlight = highlight, extra = {k.kind, 0, 0}, no_depth_write = k.kind == 6,
	}
}

@(private)
draw_model :: proc(solid, trans: ^[dynamic]Draw, m: ^Model, model: Mat4, highlight: f32 = 0) {
	for &p in (m.far if booth.far && len(m.far) == len(m.parts) else m.parts) {
		append(trans if p.key.kind == 6 else solid, key_draw(p.key, &p.mesh, model, highlight))
	}
}

// A device face: a quad drawn with the Device effect (kind = face design).
@(private)
face :: proc(frame: Mat4, center: Vec2, w, h: f32, kind: f32, color := PAINT_DEVICE, z: f32 = 0.0012, param: [4]f32 = {}, extra_w: f32 = 0) -> int {
	append(&booth.faces, Draw {
		mesh = &scene.quad, model = frame * T({center.x, center.y, z}) * S({w, h, 1}),
		color = {color.r, color.g, color.b, 1}, effect = .Device, opacity = 1,
		extra = {kind, f32(rng_next(&booth.rng) % 97), extra_w}, uv_rect = param,
	})
	return len(booth.faces) - 1
}

// A paper sticker (design: 0 text, 1 hazard, 2 barcode, 3 stripes).
@(private)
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

@(private)
add_prop :: proc(kind: Prop_Kind, index: int, name: string, frame: Mat4, center, half: Vec3, screen := -1) -> int {
	if screen >= 0 {
		append(&booth.props, Prop{kind = kind, index = index, name = name, screen = screen, center = center, rot = 1, half = half})
	} else {
		append(&booth.props, Prop{kind = kind, index = index, name = name, screen = -1, center = xf_point(frame, center), rot = frame_rot(frame), half = half})
	}
	return len(booth.props) - 1
}

@(private)
rivets :: proc(frame: Mat4, pts: []Vec2, z: f32, r: f32 = 0.006) {
	dome := prim_lathe({{r, -0.001}, {r, 0.0}, {r * 0.85, r * 0.45}, {r * 0.5, r * 0.62}, {0, r * 0.68}}, 10)
	for p in pts do add_detail(K_DARKMET, dome, frame * T({p.x, p.y, z}) * Y2Z())
}

// A small knob baked into the static geometry (decoration).
@(private)
static_knob :: proc(xf: Mat4) {
	r, h := f32(0.014), f32(0.016)
	add_detail(K_BLACK, prim_lathe({{r * 1.15, -0.001}, {r * 1.15, h * 0.12}, {r, h * 0.16}, {r, h * 0.85}, {r * 0.94, h * 0.98}, {r * 0.8, h}, {0, h}}, 24), xf * Y2Z())
	add_detail(K_CHROME, prim_lathe({{r * 0.62, h - 0.0005}, {r * 0.6, h + 0.0012}, {0, h + 0.0016}}, 16), xf * Y2Z())
	add_detail(K_CHROME, prim_box({r * 0.16, r * 0.75, 0.002}, 0.0005), xf * T({0, r * 0.45, h + 0.001}))
}

@(private)
add_neon :: proc(a, b: Vec3, radius, intensity: f32, role: int, flicker: f32 = 0, color := Vec3{}) {
	append(&booth.neon, Neon{a = a, b = b, radius = radius, intensity = intensity, flicker = flicker, role = role, color = color})
}

@(private)
add_light :: proc(a, b: Vec3, range: f32, color: Vec3, role := -1, flicker: f32 = 0, group := Light_Group.None) {
	append(&booth.lights, Light{a = a, b = b, range = range, color = color, flicker = flicker, role = role, group = group})
}

// A neon tube with rubber electrode caps and mounting clips.
@(private)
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

