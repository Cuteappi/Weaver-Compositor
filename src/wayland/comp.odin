// Wayland compositor core: display, globals, wl_surface and friends.
//
// Ownership rules (the source of most compositor crashes):
//   * Every protocol object we track is heap-allocated and freed in its resource's
//     destroy handler. Destroy handlers also run when a client disconnects, in an order we
//     do not control, so every cross-link between two objects is cleared from BOTH sides.
//   * The engine never sees these structs; it gets generational `Window` handles.
package wayland

import "wc:base"

import "core:log"
import "core:strings"
import "packages:wl"

Window_Event_Kind :: enum {
	Created,   // toplevel did its initial commit and waits for a configure (size)
	Mapped,    // first buffer arrived
	Unmapped,  // client attached a null buffer
	Destroyed,
	Title_Changed,
	// requests the engine decides on (see window_request)
	Request_Fullscreen,
	Request_Maximize,
	Request_Move,
	Request_Resize,
	Request_Activate, // xdg-activation: bring this window to the front
}

Window_Event :: struct {
	kind:   Window_Event_Kind,
	window: Window,
}

Window_Slot :: struct {
	toplevel: ^Toplevel,
	gen:      u32,
}

Compositor :: struct {
	display:      ^wl.Display,
	loop:         ^wl.Event_Loop,
	socket:       string,
	surfaces:     [dynamic]^Surface,
	windows:      [dynamic]Window_Slot,
	windows_opened: u64, // toplevels ever created (spawn checks whether a launch made one)
	window_free:  [dynamic]u32,
	events:       [dynamic]Window_Event,
	outputs:      [dynamic]^wl.Resource,
	output_size:  [2]i32,
	seat:         Seat,
	start_ns:     u64,
	selection:    [Selection_Kind]^Data_Source, // clipboard / primary selection (comp_data.odin)
	drag:         ^Dnd_Drag,                      // drag and drop in progress
	data_devices: [dynamic]^Data_Device,
	data_offers:  [dynamic]^Data_Offer,
	layers:       [dynamic]^Layer_Surface, // layer-shell surfaces (comp_layer.odin)
	exclusive:    [4]i32,                  // space bars reserve: top, right, bottom, left
	last_commit_ns: u64,                   // when a client last committed (idle throttling)
}

comp: Compositor

// ---------------------------------------------------------------------------- surfaces

Surface_Role :: enum {
	None,
	Toplevel,
	Popup,
	Subsurface,
	Cursor,
	Layer,
	Drag_Icon,
}

Surface :: struct {
	resource:        ^wl.Resource,
	client:          ^wl.Client,
	role:            Surface_Role,

	// Double-buffered state (comp_state.odin): requests change `pending`, a commit applies
	// it, possibly later: synchronized subsurfaces collect commits in `cached`, and states
	// whose buffer is still being rendered wait in `queue`.
	pending:         Surface_State,
	cached:          Surface_State,
	has_cached:      bool,
	queue:           [dynamic]^Surface_State,

	// Current state.
	frame_current:   [dynamic]^wl.Resource,
	scale:           i32,
	// on a workspace's screen this frame (scene.build_seq), and actually drawn there: an app
	// whose screen was not redrawn gets no frame callback (but one a second), so it stops
	// drawing frames nobody sees (comp_frame_done)
	on_screen_seq:   u64,
	shown_seq:       u64,
	callback_ns:     u64,
	size:            [2]i32, // surface-local size (buffer size / scale)
	has_buffer:      bool,
	texture:         Texture_Handle,
	entered_output:  bool,
	input_region:    Region,  // where the surface accepts pointer input
	has_input_region: bool,   // false = infinite (the default)

	xdg:             ^Xdg_Surface,
	subsurface:      ^Subsurface,   // set when role == .Subsurface
	children:        [dynamic]^Subsurface,
	// Stacking order of this surface (nil) and its children, bottom to top. Changes
	// (new subsurfaces, place_above/below) are parent state: they wait in `stack_pending`
	// until this surface's next commit is applied.
	stack:           [dynamic]^Subsurface,
	stack_pending:   [dynamic]^Subsurface,
	stack_dirty:     bool,

	// wp_viewporter (comp_extras.odin): the buffer part shown and the size it is shown at
	buffer_size:     [2]i32,  // in buffer pixels
	uv_base:         [4]f32,  // shown part of the buffer: offset.xy, scale.zw (0..1)
	viewport:        ^wl.Resource,
	fractional:      ^wl.Resource,
	vp_src:          [4]f32,
	vp_dst:          [2]i32,
	vp_has_src, vp_has_dst: bool,
	y_invert:        bool, // the buffer's rows are bottom to top (dma-buf flag)

	// GPU buffers (comp_dmabuf.odin): the dma-buf being shown is the client's memory, so
	// it is held until a newer buffer replaces it, then released.
	syncobj:         ^Syncobj_Surface,
	held_buffer:     ^wl.Resource,
	held_listener:   wl.Listener,
	held_release:    Sync_Point, // explicit sync: signalled when held_buffer is released
}

// A wl_region as the sequence of add/subtract operations that built it. A point is inside
// if the last operation whose rectangle contains it was an add.
Region_Op :: struct {
	rect: [4]i32,
	add:  bool,
}

Region :: struct {
	ops: [dynamic]Region_Op,
}

region_contains :: proc(r: ^Region, p: [2]f64) -> bool {
	inside := false
	for op in r.ops {
		x, y, w, h := f64(op.rect.x), f64(op.rect.y), f64(op.rect.z), f64(op.rect.w)
		if p.x >= x && p.y >= y && p.x < x + w && p.y < y + h do inside = op.add
	}
	return inside
}

// Does the surface accept pointer input at surface-local point p?
surface_accepts_input :: proc(s: ^Surface, p: [2]f64) -> bool {
	if p.x < 0 || p.y < 0 || p.x >= f64(s.size.x) || p.y >= f64(s.size.y) do return false
	return !s.has_input_region || region_contains(&s.input_region, p)
}

Subsurface :: struct {
	resource: ^wl.Resource,
	surface:  ^Surface,
	parent:   ^Surface,
	position: [2]i32,
	pending_position: [2]i32, // applied with the parent's next state
	position_set: bool,
	sync:     bool, // synchronized mode (the default): commits wait for the parent's
}

@(private = "file")
surface_impl := wl.Wl_Surface_Requests {
	destroy              = req_destroy,
	attach               = surface_attach,
	damage               = surface_damage,
	frame                = surface_frame,
	set_opaque_region    = surface_set_opaque_region,
	set_input_region     = surface_set_input_region,
	commit               = surface_commit,
	set_buffer_transform = surface_set_buffer_transform,
	set_buffer_scale     = surface_set_buffer_scale,
	damage_buffer        = surface_damage,
	offset               = surface_offset,
	get_release          = surface_get_release,
}

// Generic `destroy` request handler: destroying the resource runs its destroy handler.
req_destroy :: proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
	wl.resource_destroy(resource)
}

surface_from :: proc "contextless" (resource: ^wl.Resource) -> ^Surface {
	if resource == nil do return nil
	return cast(^Surface)wl.resource_get_user_data(resource)
}

@(private = "file")
surface_attach :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, buffer: ^wl.Resource, x, y: i32) {
	context = base.g_context
	s := surface_from(resource)
	state_set_buffer(&s.pending, buffer)
	s.pending.attached = true
}

@(private = "file")
surface_damage :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, w, h: i32) {
	// We re-upload the whole buffer on every commit for now; damage tracking is an
	// optimisation for later (copy only the damaged rows).
}

@(private = "file")
callback_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	s := cast(^Surface)wl.resource_get_user_data(resource)
	if s != nil do surface_forget_callback(s, resource)
}

@(private = "file")
surface_frame :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, callback: u32) {
	context = base.g_context
	s := surface_from(resource)
	cb := wl.resource_create(client, &wl.wl_callback_interface, 1, callback)
	if cb == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(cb, nil, s, callback_destroyed)
	append(&s.pending.frames, cb)
}

@(private = "file")
surface_set_opaque_region :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, region: ^wl.Resource) {}

@(private = "file")
surface_set_input_region :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, region: ^wl.Resource) {
	context = base.g_context
	s := surface_from(resource)
	clear(&s.pending.input.ops)
	s.pending.input_set = true
	s.pending.input_infinite = region == nil // NULL: the whole surface, the default
	if region == nil do return
	r := cast(^Region)wl.resource_get_user_data(region)
	append(&s.pending.input.ops, ..r.ops[:])
}

@(private = "file")
surface_set_buffer_transform :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, transform: i32) {}

@(private = "file")
surface_set_buffer_scale :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, scale: i32) {
	if scale < 1 {
		wl.post_error(resource, u32(wl.Wl_Surface_Error.Invalid_Scale), "buffer scale must be >= 1")
		return
	}
	surface_from(resource).pending.scale = scale
}

@(private = "file")
surface_offset :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y: i32) {}

@(private = "file")
surface_get_release :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, callback: u32) {
	// Not advertised (we expose wl_compositor v6), but every vtable slot must be valid.
}

// A dma-buf is sampled in place (comp_dmabuf.odin). A wl_shm buffer is copied into the
// surface's own texture and released right away, so the client can reuse it immediately.
surface_import_buffer :: proc(s: ^Surface, buffer: ^wl.Resource, st: ^Surface_State) {
	if b := dmabuf_buffer_get(buffer); b != nil {
		surface_attach_dmabuf(s, buffer, b, st)
		return
	}
	shmem := wl.shmem_buffer_get(buffer)
	if shmem == nil {
		log.warnf("surface %d: unsupported buffer type", wl.resource_get_id(s.resource))
		wl.wl_buffer_send_release(buffer)
		return
	}
	surface_release_held(s) // switching from a dma-buf
	s.y_invert = false
	w := wl.shmem_buffer_get_width(shmem)
	h := wl.shmem_buffer_get_height(shmem)
	stride := wl.shmem_buffer_get_stride(shmem)
	format := wl.shmem_buffer_get_format(shmem)
	opaque := format == wl.SHMEM_FORMAT_XRGB8888
	if format != wl.SHMEM_FORMAT_ARGB8888 && format != wl.SHMEM_FORMAT_XRGB8888 {
		log.warnf("unsupported shmem format %x", format)
		wl.wl_buffer_send_release(buffer)
		return
	}
	if w <= 0 || h <= 0 || w > 16384 || h > 16384 || stride < w * 4 {
		wl.wl_buffer_send_release(buffer)
		return
	}

	tw, th := texture_size(s.texture)
	tex := texture_get(s.texture)
	if tex == nil || tex.client_buf || tw != u32(w) || th != u32(h) || tex.opaque != opaque {
		texture_release(s.texture)
		s.texture = texture_create(u32(w), u32(h), opaque)
		if s.texture == {} {
			// out of GPU memory or descriptors: this client's buffers are too much
			wl.wl_buffer_send_release(buffer)
			wl.client_post_no_memory(s.client)
			return
		}
	}

	// begin/end_access installs a SIGBUS handler, so a client that shrinks its memfd
	// under us cannot crash the compositor.
	wl.shmem_buffer_begin_access(shmem)
	texture_upload(s.texture, wl.shmem_buffer_get_data(shmem), int(stride), u32(w), u32(h))
	wl.shmem_buffer_end_access(shmem)
	wl.wl_buffer_send_release(buffer)

	scale := max(s.scale, 1)
	s.size = {w / scale, h / scale}
	s.buffer_size = {w, h}
	s.has_buffer = true
}

@(private = "file")
surface_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	s := surface_from(resource)
	if s.role == .Layer do layer_surface_gone(s)
	viewport_surface_gone(s)
	// A window's main surface is going: let the scene keep its last picture for the close
	// animation before the texture is released.
	if s.xdg != nil && s.xdg.toplevel != nil do hooks.window_closing(s.xdg.toplevel.window)

	surface_states_destroy(s)
	for cb in s.frame_current do wl.resource_set_user_data(cb, nil)
	delete(s.frame_current)

	if s.xdg != nil do s.xdg.surface = nil
	if s.subsurface != nil {
		subsurface_unlink(s.subsurface)
		s.subsurface.surface = nil
	}
	for child in s.children do child.parent = nil
	delete(s.children)
	delete(s.stack)
	delete(s.stack_pending)

	seat_surface_destroyed(s)
	surface_release_held(s)
	if s.syncobj != nil do s.syncobj.surface = nil
	texture_release(s.texture)
	delete(s.input_region.ops)

	for x, i in comp.surfaces {
		if x == s { ordered_remove(&comp.surfaces, i); break }
	}
	free(s)
}

// ---------------------------------------------------------------------------- wl_compositor

@(private = "file")
compositor_impl := wl.Wl_Compositor_Requests {
	create_surface = compositor_create_surface,
	create_region  = compositor_create_region,
	release        = req_destroy,
}

@(private = "file")
compositor_create_surface :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = base.g_context
	res := wl.resource_create(client, &wl.wl_surface_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	s := new(Surface)
	s.resource = res
	s.client = client
	s.scale = 1
	s.pending.fence, s.cached.fence = -1, -1
	wl.resource_set_implementation(res, &surface_impl, s, surface_destroyed)
	append(&comp.surfaces, s)
}

@(private = "file")
region_impl := wl.Wl_Region_Requests {
	destroy  = req_destroy,
	add      = proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, w, h: i32) { region_op(resource, {x, y, w, h}, true) },
	subtract = proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, w, h: i32) { region_op(resource, {x, y, w, h}, false) },
}

@(private = "file")
region_op :: proc "contextless" (resource: ^wl.Resource, rect: [4]i32, add: bool) {
	context = base.g_context
	r := cast(^Region)wl.resource_get_user_data(resource)
	if len(r.ops) >= 4096 do return // a client building an absurd region gets the first 4096 ops
	append(&r.ops, Region_Op{rect, add})
}

@(private = "file")
compositor_create_region :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	context = base.g_context
	res := wl.resource_create(client, &wl.wl_region_interface, 1, id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &region_impl, new(Region), proc "c" (r: ^wl.Resource) {
		context = base.g_context
		region := cast(^Region)wl.resource_get_user_data(r)
		delete(region.ops)
		free(region)
	})
}

@(private = "file")
bind_compositor :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.wl_compositor_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &compositor_impl, nil, nil)
}

// ---------------------------------------------------------------------------- subsurfaces

@(private = "file")
subcompositor_impl := wl.Wl_Subcompositor_Requests {
	destroy        = req_destroy,
	get_subsurface = subcompositor_get_subsurface,
}

@(private = "file")
subsurface_impl := wl.Wl_Subsurface_Requests {
	destroy      = req_destroy,
	set_position = subsurface_set_position,
	place_above  = proc "c" (client: ^wl.Client, resource: ^wl.Resource, sibling: ^wl.Resource) { subsurface_place(resource, sibling, true) },
	place_below  = proc "c" (client: ^wl.Client, resource: ^wl.Resource, sibling: ^wl.Resource) { subsurface_place(resource, sibling, false) },
	set_sync     = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
		(^Subsurface)(wl.resource_get_user_data(resource)).sync = true
	},
	// What was cached is applied with the surface's next commit (comp_state.odin).
	set_desync   = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
		(^Subsurface)(wl.resource_get_user_data(resource)).sync = false
	},
}

@(private = "file")
subcompositor_get_subsurface :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface, parent: ^wl.Resource) {
	context = base.g_context
	s := surface_from(surface)
	p := surface_from(parent)
	if s.role != .None && s.role != .Subsurface || s.subsurface != nil {
		wl.post_error(resource, u32(wl.Wl_Subcompositor_Error.Bad_Surface), "surface already has a role or is a subsurface")
		return
	}
	// the parent must not be the surface itself or one of its descendants
	for cur := p; cur != nil; cur = cur.subsurface.parent if cur.subsurface != nil else nil {
		if cur == s {
			wl.post_error(resource, u32(wl.Wl_Subcompositor_Error.Bad_Parent), "a subsurface cannot be its own ancestor")
			return
		}
	}
	res := wl.resource_create(client, &wl.wl_subsurface_interface, 1, id)
	if res == nil { wl.client_post_no_memory(client); return }
	sub := new(Subsurface)
	sub.resource = res
	sub.surface = s
	sub.parent = p
	sub.sync = true // the protocol's default
	s.role = .Subsurface
	s.subsurface = sub
	append(&p.children, sub)
	// shown on top of its siblings from the parent's next commit
	stack_init(p)
	append(&p.stack_pending, sub)
	p.stack_dirty = true
	wl.resource_set_implementation(res, &subsurface_impl, sub, subsurface_destroyed)
}

// The position is parent state: it applies with the parent's next commit.
@(private = "file")
subsurface_set_position :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y: i32) {
	sub := cast(^Subsurface)wl.resource_get_user_data(resource)
	sub.pending_position = {x, y}
	sub.position_set = true
}

// A surface's stacking lists start as just the surface itself.
@(private = "file")
stack_init :: proc(s: ^Surface) {
	if len(s.stack) == 0 do append(&s.stack, nil)
	if len(s.stack_pending) == 0 do append(&s.stack_pending, nil)
}

@(private = "file")
stack_remove :: proc(list: ^[dynamic]^Subsurface, sub: ^Subsurface) {
	for c, i in list {
		if c == sub { ordered_remove(list, i); return }
	}
}

// place_above / place_below: restack next to a sibling or the parent itself, from the
// parent's next commit.
@(private = "file")
subsurface_place :: proc "contextless" (resource, sibling: ^wl.Resource, above: bool) {
	context = base.g_context
	sub := cast(^Subsurface)wl.resource_get_user_data(resource)
	p := sub.parent
	other := surface_from(sibling)
	if p == nil || sub.surface == nil do return // inert: its surface or parent is gone
	ref: ^Subsurface // nil = the parent
	if other != p {
		if other.subsurface == nil || other.subsurface.parent != p || other == sub.surface {
			wl.post_error(resource, u32(wl.Wl_Subsurface_Error.Bad_Surface), "not a sibling or the parent")
			return
		}
		ref = other.subsurface
	}
	stack_init(p)
	stack_remove(&p.stack_pending, sub)
	for c, i in p.stack_pending {
		if c == ref {
			inject_at(&p.stack_pending, i + 1 if above else i, sub)
			break
		}
	}
	p.stack_dirty = true
}

// Applying a surface's state: its pending stacking order becomes current.
surface_apply_stack :: proc(s: ^Surface) {
	if !s.stack_dirty do return
	s.stack_dirty = false
	clear(&s.stack)
	append(&s.stack, ..s.stack_pending[:])
}

subsurface_unlink :: proc(sub: ^Subsurface) {
	p := sub.parent
	if p == nil do return
	for c, i in p.children {
		if c == sub { ordered_remove(&p.children, i); break }
	}
	stack_remove(&p.stack, sub)
	stack_remove(&p.stack_pending, sub)
	sub.parent = nil
}

@(private = "file")
subsurface_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	sub := cast(^Subsurface)wl.resource_get_user_data(resource)
	subsurface_unlink(sub)
	if sub.surface != nil {
		sub.surface.subsurface = nil
		// The role stays assigned (per spec), but the surface is no longer shown.
	}
	free(sub)
}

@(private = "file")
bind_subcompositor :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.wl_subcompositor_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &subcompositor_impl, nil, nil)
}

// ---------------------------------------------------------------------------- wl_output

@(private = "file")
output_impl := wl.Wl_Output_Requests {
	release = req_destroy,
}

@(private = "file")
output_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	for o, i in comp.outputs {
		if o == resource { unordered_remove(&comp.outputs, i); break }
	}
}

@(private = "file")
output_send_state :: proc(res: ^wl.Resource) {
	version := wl.resource_get_version(res)
	wl.wl_output_send_geometry(res, 0, 0, 600, 340, i32(wl.Wl_Output_Subpixel.Unknown), "WC", "Virtual 3D", i32(wl.Wl_Output_Transform.Normal))
	wl.wl_output_send_mode(res, u32(wl.Wl_Output_Mode.Current) | u32(wl.Wl_Output_Mode.Preferred), comp.output_size.x, comp.output_size.y, 60000)
	if version >= wl.WL_OUTPUT_SCALE_SINCE do wl.wl_output_send_scale(res, 1)
	if version >= wl.WL_OUTPUT_NAME_SINCE {
		wl.wl_output_send_name(res, "WC-1")
		wl.wl_output_send_description(res, "WC 3D scene")
	}
	if version >= wl.WL_OUTPUT_DONE_SINCE do wl.wl_output_send_done(res)
}

@(private = "file")
bind_output :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	context = base.g_context
	res := wl.resource_create(client, &wl.wl_output_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &output_impl, nil, output_destroyed)
	append(&comp.outputs, res)
	output_send_state(res)
}

comp_set_output_size :: proc(w, h: i32) {
	if comp.output_size == {w, h} do return
	comp.output_size = {w, h}
	for o in comp.outputs do output_send_state(o)
	layers_arrange()
}

// ---------------------------------------------------------------------------- lifecycle

comp_init :: proc(output_w, output_h: i32) -> bool {
	base.g_context = context
	comp.output_size = {output_w, output_h}
	comp.display = wl.display_create()
	if comp.display == nil do return false
	comp.loop = wl.display_get_event_loop(comp.display)

	socket := wl.display_add_socket_auto(comp.display)
	if socket == nil {
		log.error("failed to create a Wayland socket")
		return false
	}
	comp.socket = strings.clone(string(socket))

	wl.display_init_shmem(comp.display) // wl_shm with ARGB8888 + XRGB8888

	wl.global_create(comp.display, &wl.wl_compositor_interface, 6, nil, bind_compositor)
	wl.global_create(comp.display, &wl.wl_subcompositor_interface, 1, nil, bind_subcompositor)
	wl.global_create(comp.display, &wl.wl_output_interface, 4, nil, bind_output)
	data_init()  // clipboard and primary selection
	layer_init() // bars, launchers, notifications
	screencopy_init() // recorders and screenshot tools (OBS through the portal, grim)
	extras_init() // viewporter, fractional scale, cursor shapes
	dmabuf_protocol_init() // GPU buffers + explicit sync
	activation_init()
	xdg_init()
	seat_init()

	log.infof("Wayland socket: %s  (run clients with WAYLAND_DISPLAY=%s)", comp.socket, comp.socket)
	return true
}

comp_shutdown :: proc() {
	wl.display_destroy_clients(comp.display)
	wl.display_destroy(comp.display)
	dmabuf_protocol_shutdown()
	seat_shutdown()
	data_shutdown()
	layer_shutdown()
	screencopy_shutdown()
	activation_shutdown()
}

// Non-blocking: handles every request that has arrived since the last frame.
comp_dispatch :: proc() {
	wl.event_loop_dispatch(comp.loop, 0)
	comp_release_buffers()
	image_copy_poll() // recorders' dma-bufs the GPU has finished copying into
	// the answers go out now, not with the next frame's callbacks: a client in a
	// conversation (a recorder: "which buffer?", "this one", "ready") would otherwise
	// wait a whole frame for each step
	wl.display_flush_clients(comp.display)
}

// After presenting: tell clients the frame was shown so they draw the next one.
// `shown` is the shell's count of scene builds (scene.build_seq): a surface on a screen
// that was not redrawn in this one gets no frame callback (but one a second).
comp_frame_done :: proc(time_ms: u32, shown: u64) {
	now := time_ns()
	for s in comp.surfaces {
		if len(s.frame_current) == 0 do continue
		// on a screen that was not redrawn (out of view): let it draw once a second, not at
		// the display's rate (tiling.odin tube_needed)
		hidden := s.on_screen_seq == shown && s.shown_seq != shown
		// ... except while something records: a recorder's own window (OBS) draws its
		// output on the thread that draws its preview, so slowing its frame callbacks
		// would slow the recording down to them. Then hidden windows run at up to 60 Hz.
		budget := u64(16_000_000) if screencopy_wanted() else 1_000_000_000
		if hidden && now - s.callback_ns < budget do continue
		s.callback_ns = now
		for cb in s.frame_current {
			wl.wl_callback_send_done(cb, time_ms)
			wl.resource_set_user_data(cb, nil)
			wl.resource_destroy(cb)
		}
		clear(&s.frame_current)
	}
	wl.display_flush_clients(comp.display)
}

comp_next_serial :: proc() -> u32 {
	return wl.display_next_serial(comp.display)
}
