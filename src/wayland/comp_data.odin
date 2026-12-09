// Clipboard (wl_data_device), primary selection (zwp_primary_selection_v1), and drag and
// drop.
//
// A client that copies creates a source listing MIME types and makes it the seat's
// selection. The client with keyboard focus is then sent an offer with the same MIME
// types; when it pastes it asks the offer for one type and hands over the write end of a
// pipe, which we pass straight to the source's owner. The compositor never sees the data.
//
// Drag and drop uses the same sources and offers. While a button is held, a client starts
// a drag; the pointer then belongs to the drag: each surface it passes gets enter / motion /
// leave with a fresh offer, the target accepts a MIME type and the two sides agree on an
// action (copy, move, ask). Releasing the button drops (when the target accepted) and the
// data moves through receive like a paste.
package wayland

import "wc:base"

import "core:strings"
import "core:sys/posix"
import "core:thread"
import "packages:wl"

Selection_Kind :: enum {
	Clipboard,
	Primary,
}

Data_Source :: struct {
	resource: ^wl.Resource, // nil: the compositor's own (a screenshot), served from `internal`
	internal: []u8,
	kind:     Selection_Kind,
	mimes:    [dynamic]cstring,
	actions:  u32,  // drag and drop actions the source supports (set_actions)
	used:     bool, // in a drag or the selection: a source serves one purpose
}

Data_Device :: struct {
	resource: ^wl.Resource,
	client:   ^wl.Client,
	kind:     Selection_Kind,
}

Data_Offer :: struct {
	resource: ^wl.Resource,
	source:   ^Data_Source, // nil once the source is gone
	kind:     Selection_Kind,
	// drag and drop
	dnd:       bool,
	accepted:  bool, // the target accepted a MIME type
	actions:   u32,  // what the target can do, and which it prefers
	preferred: u32,
	action:    u32,  // the action both sides agreed on (0 = none)
	dropped:   bool,
	finished:  bool,
}

DND_COPY :: 1
DND_MOVE :: 2
DND_ASK  :: 4

// A drag in progress (comp.drag).
Dnd_Drag :: struct {
	client: ^wl.Client,
	source: ^Data_Source, // nil: a drag within one client, offered to nobody else
	origin: ^Surface,
	icon:   ^Surface,     // drawn under the pointer
	focus:  ^Surface,     // the surface the pointer is over (sent enter)
	offer:  ^Data_Offer,  // what `focus` was offered
}

// ---------------------------------------------------------------------------- selection

// The current selection, or nil.
@(private = "file")
selection :: proc(kind: Selection_Kind) -> ^Data_Source {
	return comp.selection[kind]
}

@(private = "file")
set_selection :: proc(kind: Selection_Kind, source: ^Data_Source) {
	old := comp.selection[kind]
	if old == source do return
	if old != nil {
		if old.resource != nil {
			switch kind {
			case .Clipboard: wl.wl_data_source_send_cancelled(old.resource)
			case .Primary:   wl.zwp_primary_selection_source_v1_send_cancelled(old.resource)
			}
		}
		// offers of the old selection can no longer be read
		for o in comp.data_offers do if o.source == old do o.source = nil
		if old.resource == nil do internal_source_free(old)
	}
	comp.selection[kind] = source
	if focus := comp.seat.keyboard_focus; focus != nil do data_send_selection(focus.client, kind)
}

// Offers the current selection to every data device of `client` (on focus, or when the
// selection changes while it has focus).
data_send_selection :: proc(client: ^wl.Client, kind: Selection_Kind) {
	src := selection(kind)
	for dev in comp.data_devices {
		if dev.client != client || dev.kind != kind do continue
		if src == nil {
			switch kind {
			case .Clipboard: wl.wl_data_device_send_selection(dev.resource, nil)
			case .Primary:   wl.zwp_primary_selection_device_v1_send_selection(dev.resource, nil)
			}
			continue
		}
		offer := new_offer(dev, src)
		if offer == nil do continue
		switch kind {
		case .Clipboard:
			wl.wl_data_device_send_data_offer(dev.resource, offer.resource)
			for m in src.mimes do wl.wl_data_offer_send_offer(offer.resource, m)
			wl.wl_data_device_send_selection(dev.resource, offer.resource)
		case .Primary:
			wl.zwp_primary_selection_device_v1_send_data_offer(dev.resource, offer.resource)
			for m in src.mimes do wl.zwp_primary_selection_offer_v1_send_offer(offer.resource, m)
			wl.zwp_primary_selection_device_v1_send_selection(dev.resource, offer.resource)
		}
	}
}

// Keyboard focus moved to another client: it gets the selections.
data_focus_changed :: proc(old_client, new_client: ^wl.Client) {
	if new_client == nil || new_client == old_client do return
	for kind in Selection_Kind do data_send_selection(new_client, kind)
}

// The compositor's own clipboard entry (a screenshot as image/png). Pasting it works like
// any paste: the client hands us a pipe, and a thread writes the bytes into it.
data_set_compositor_selection :: proc(mime: string, bytes: []u8) {
	s := new(Data_Source)
	s^ = {kind = .Clipboard, used = true, internal = bytes}
	append(&s.mimes, strings.clone_to_cstring(mime))
	set_selection(.Clipboard, s)
}

@(private = "file")
internal_source_free :: proc(s: ^Data_Source) {
	delete(s.internal)
	for m in s.mimes do delete(m)
	delete(s.mimes)
	free(s)
}

// Writes a copy of the bytes into `fd` on a thread of its own: a big image does not fit
// in a pipe, and the reader drains it at its own pace. SIGPIPE is blocked on that thread,
// so a reader that gives up early makes write fail instead of killing the compositor.
@(private = "file")
internal_source_send :: proc(s: ^Data_Source, fd: i32) {
	Job :: struct {
		fd:    posix.FD,
		bytes: []u8,
	}
	dup := posix.dup(posix.FD(fd))
	if dup < 0 do return
	job := new(Job)
	job^ = {dup, make([]u8, len(s.internal))}
	copy(job.bytes, s.internal)
	thread.create_and_start_with_poly_data(job, proc(job: ^Job) {
		set: posix.sigset_t
		posix.sigemptyset(&set)
		posix.sigaddset(&set, .SIGPIPE)
		posix.pthread_sigmask(.BLOCK, &set, nil)
		rest := job.bytes
		for len(rest) > 0 {
			n := posix.write(job.fd, raw_data(rest), len(rest))
			if n <= 0 do break
			rest = rest[n:]
		}
		posix.close(job.fd)
		delete(job.bytes)
		free(job)
	}, init_context = context, self_cleanup = true)
}

// ---------------------------------------------------------------------------- offers

@(private = "file")
new_offer :: proc(dev: ^Data_Device, src: ^Data_Source) -> ^Data_Offer {
	iface := &wl.wl_data_offer_interface if dev.kind == .Clipboard else &wl.zwp_primary_selection_offer_v1_interface
	res := wl.resource_create(dev.client, iface, wl.resource_get_version(dev.resource), 0) // server-allocated id
	if res == nil {
		wl.client_post_no_memory(dev.client)
		return nil
	}
	o := new(Data_Offer)
	o^ = {resource = res, source = src, kind = dev.kind}
	append(&comp.data_offers, o)
	if dev.kind == .Clipboard {
		wl.resource_set_implementation(res, &offer_impl, o, offer_destroyed)
	} else {
		wl.resource_set_implementation(res, &primary_offer_impl, o, offer_destroyed)
	}
	return o
}

@(private = "file")
offer_receive :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, mime_type: cstring, fd: i32) {
	context = base.g_context
	o := (^Data_Offer)(wl.resource_get_user_data(resource))
	if o != nil && o.source != nil && o.source.resource == nil {
		internal_source_send(o.source, fd) // ours: we write the bytes ourselves
	} else if o != nil && o.source != nil {
		// hand the pipe to the source; it writes the data and closes its copy
		switch o.kind {
		case .Clipboard: wl.wl_data_source_send_send(o.source.resource, mime_type, fd)
		case .Primary:   wl.zwp_primary_selection_source_v1_send_send(o.source.resource, mime_type, fd)
		}
	}
	posix.close(posix.FD(fd)) // the event carries its own dup (resource_post_event_array); ours goes
}

@(private = "file")
offer_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	o := (^Data_Offer)(wl.resource_get_user_data(resource))
	if o == nil do return
	if comp.drag != nil && comp.drag.offer == o do comp.drag.offer = nil
	if o.dropped && !o.finished && o.source != nil {
		// a target that does not call finish (version < 3) is done when it lets go
		if wl.resource_get_version(resource) < 3 {
			if wl.resource_get_version(o.source.resource) >= 3 do wl.wl_data_source_send_dnd_finished(o.source.resource)
		} else {
			wl.wl_data_source_send_cancelled(o.source.resource)
		}
	}
	for x, i in comp.data_offers {
		if x == o {
			unordered_remove(&comp.data_offers, i)
			break
		}
	}
	free(o)
}

@(private = "file")
offer_impl := wl.Wl_Data_Offer_Requests {
	accept      = offer_accept,
	receive     = offer_receive,
	destroy     = req_destroy,
	finish      = offer_finish,
	set_actions = offer_set_actions,
}

// The drop target says which MIME type it would take (nil: none, so no drop).
@(private = "file")
offer_accept :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32, mime_type: cstring) {
	o := (^Data_Offer)(wl.resource_get_user_data(resource))
	if o == nil || !o.dnd || o.source == nil || o.dropped do return
	o.accepted = mime_type != nil
	wl.wl_data_source_send_target(o.source.resource, mime_type)
}

@(private = "file")
offer_set_actions :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, actions: u32, preferred: u32) {
	context = base.g_context
	o := (^Data_Offer)(wl.resource_get_user_data(resource))
	if o == nil do return
	ALL :: DND_COPY | DND_MOVE | DND_ASK
	if actions & ~u32(ALL) != 0 {
		wl.post_error(resource, u32(wl.Wl_Data_Offer_Error.Invalid_Action_Mask), "unknown drag-and-drop actions")
		return
	}
	if preferred & (preferred - 1) != 0 || preferred & ~actions != 0 {
		wl.post_error(resource, u32(wl.Wl_Data_Offer_Error.Invalid_Action), "the preferred action must be one of the actions")
		return
	}
	if !o.dnd {
		wl.post_error(resource, u32(wl.Wl_Data_Offer_Error.Invalid_Offer), "set_actions on an offer that is not being dragged")
		return
	}
	// After the drop it is legal too: GTK repeats its choice, and an "ask" drop names
	// the action the user picked from its menu. Only the ask can still change.
	if o.dropped && o.action != DND_ASK do return
	o.actions, o.preferred = actions, preferred
	offer_update_action(o)
}

@(private = "file")
offer_finish :: proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
	o := (^Data_Offer)(wl.resource_get_user_data(resource))
	if o == nil do return
	if !o.dnd || !o.dropped || o.finished || !o.accepted || o.action == 0 || o.action == DND_ASK {
		wl.post_error(resource, u32(wl.Wl_Data_Offer_Error.Invalid_Finish), "finish without a completed drop")
		return
	}
	o.finished = true
	if o.source != nil do wl.wl_data_source_send_dnd_finished(o.source.resource)
}

// The action both sides agree on: the target's preference if the source allows it, else
// the first common one. Version 1-2 clients only know "copy".
@(private = "file")
offer_update_action :: proc(o: ^Data_Offer) {
	src := o.source
	if src == nil do return
	source_actions := src.actions if wl.resource_get_version(src.resource) >= 3 else DND_COPY
	actions, preferred := o.actions, o.preferred
	if wl.resource_get_version(o.resource) < 3 do actions, preferred = DND_COPY, DND_COPY
	common := source_actions & actions
	chosen: u32
	if preferred & common != 0 {
		chosen = preferred
	} else {
		for a in ([]u32{DND_COPY, DND_MOVE, DND_ASK}) do if common & a != 0 { chosen = a; break }
	}
	if chosen == o.action do return
	o.action = chosen
	if wl.resource_get_version(o.resource) >= 3 do wl.wl_data_offer_send_action(o.resource, chosen)
	if wl.resource_get_version(src.resource) >= 3 do wl.wl_data_source_send_action(src.resource, chosen)
}

@(private = "file")
primary_offer_impl := wl.Zwp_Primary_Selection_Offer_V1_Requests {
	receive = offer_receive,
	destroy = req_destroy,
}

// ---------------------------------------------------------------------------- sources

@(private = "file")
source_offer :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, mime_type: cstring) {
	context = base.g_context
	s := (^Data_Source)(wl.resource_get_user_data(resource))
	if s == nil || len(s.mimes) >= 64 do return
	append(&s.mimes, strings.clone_to_cstring(string(mime_type)))
}

@(private = "file")
source_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	s := (^Data_Source)(wl.resource_get_user_data(resource))
	if s == nil do return
	if comp.drag != nil && comp.drag.source == s do drag_end(cancelled = false) // nobody left to tell
	for o in comp.data_offers do if o.source == s do o.source = nil
	if comp.selection[s.kind] == s {
		comp.selection[s.kind] = nil
		if focus := comp.seat.keyboard_focus; focus != nil do data_send_selection(focus.client, s.kind)
	}
	for m in s.mimes do delete(m)
	delete(s.mimes)
	free(s)
}

@(private = "file")
source_impl := wl.Wl_Data_Source_Requests {
	offer       = source_offer,
	destroy     = req_destroy,
	set_actions = proc "c" (client: ^wl.Client, resource: ^wl.Resource, dnd_actions: u32) {
		s := (^Data_Source)(wl.resource_get_user_data(resource))
		if s == nil do return
		if dnd_actions & ~u32(DND_COPY | DND_MOVE | DND_ASK) != 0 {
			wl.post_error(resource, u32(wl.Wl_Data_Source_Error.Invalid_Action_Mask), "unknown drag-and-drop actions")
			return
		}
		if s.used {
			wl.post_error(resource, u32(wl.Wl_Data_Source_Error.Invalid_Source), "set_actions after the source was used")
			return
		}
		s.actions = dnd_actions
	},
}

@(private = "file")
primary_source_impl := wl.Zwp_Primary_Selection_Source_V1_Requests {
	offer   = source_offer,
	destroy = req_destroy,
}

@(private = "file")
create_source :: proc(client: ^wl.Client, manager: ^wl.Resource, id: u32, kind: Selection_Kind) {
	iface := &wl.wl_data_source_interface if kind == .Clipboard else &wl.zwp_primary_selection_source_v1_interface
	res := wl.resource_create(client, iface, wl.resource_get_version(manager), id)
	if res == nil { wl.client_post_no_memory(client); return }
	s := new(Data_Source)
	s^ = {resource = res, kind = kind}
	if kind == .Clipboard {
		wl.resource_set_implementation(res, &source_impl, s, source_destroyed)
	} else {
		wl.resource_set_implementation(res, &primary_source_impl, s, source_destroyed)
	}
}

// ---------------------------------------------------------------------------- devices

@(private = "file")
device_set_selection :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, source: ^wl.Resource, serial: u32) {
	context = base.g_context
	dev := (^Data_Device)(wl.resource_get_user_data(resource))
	if dev == nil do return
	// Only the client with keyboard focus may set the selection (no clipboard sniping).
	focus := comp.seat.keyboard_focus
	if focus == nil || focus.client != client {
		if source != nil {
			switch dev.kind {
			case .Clipboard: wl.wl_data_source_send_cancelled(source)
			case .Primary:   wl.zwp_primary_selection_source_v1_send_cancelled(source)
			}
		}
		return
	}
	src := (^Data_Source)(wl.resource_get_user_data(source)) if source != nil else nil
	if src != nil && dev.kind == .Clipboard {
		if src.actions != 0 || (comp.drag != nil && comp.drag.source == src) {
			wl.post_error(source, u32(wl.Wl_Data_Source_Error.Invalid_Source), "a drag-and-drop source cannot be the selection")
			return
		}
		src.used = true
	}
	set_selection(dev.kind, src)
}

@(private = "file")
device_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	dev := (^Data_Device)(wl.resource_get_user_data(resource))
	if dev == nil do return
	for x, i in comp.data_devices {
		if x == dev {
			unordered_remove(&comp.data_devices, i)
			break
		}
	}
	free(dev)
}

@(private = "file")
device_impl := wl.Wl_Data_Device_Requests {
	start_drag = device_start_drag,
	set_selection = device_set_selection,
	release       = req_destroy,
}

@(private = "file")
primary_device_impl := wl.Zwp_Primary_Selection_Device_V1_Requests {
	set_selection = device_set_selection,
	destroy       = req_destroy,
}

@(private = "file")
get_device :: proc(client: ^wl.Client, manager: ^wl.Resource, id: u32, kind: Selection_Kind) {
	iface := &wl.wl_data_device_interface if kind == .Clipboard else &wl.zwp_primary_selection_device_v1_interface
	res := wl.resource_create(client, iface, wl.resource_get_version(manager), id)
	if res == nil { wl.client_post_no_memory(client); return }
	dev := new(Data_Device)
	dev^ = {resource = res, client = client, kind = kind}
	append(&comp.data_devices, dev)
	if kind == .Clipboard {
		wl.resource_set_implementation(res, &device_impl, dev, device_destroyed)
	} else {
		wl.resource_set_implementation(res, &primary_device_impl, dev, device_destroyed)
	}
	if focus := comp.seat.keyboard_focus; focus != nil && focus.client == client do data_send_selection(client, kind)
}

// ---------------------------------------------------------------------------- managers

@(private = "file")
manager_impl := wl.Wl_Data_Device_Manager_Requests {
	create_data_source = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
		context = base.g_context
		create_source(client, resource, id, .Clipboard)
	},
	get_data_device = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, seat: ^wl.Resource) {
		context = base.g_context
		get_device(client, resource, id, .Clipboard)
	},
	release = req_destroy,
}

@(private = "file")
primary_manager_impl := wl.Zwp_Primary_Selection_Device_Manager_V1_Requests {
	create_source = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
		context = base.g_context
		create_source(client, resource, id, .Primary)
	},
	get_device = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, seat: ^wl.Resource) {
		context = base.g_context
		get_device(client, resource, id, .Primary)
	},
	destroy = req_destroy,
}

@(private = "file")
bind_data_device_manager :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.wl_data_device_manager_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &manager_impl, nil, nil)
}

@(private = "file")
bind_primary_selection_manager :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.zwp_primary_selection_device_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &primary_manager_impl, nil, nil)
}

// ---------------------------------------------------------------------------- drag and drop

@(private = "file")
device_start_drag :: proc "c" (client: ^wl.Client, resource: ^wl.Resource, source, origin, icon: ^wl.Resource, serial: u32) {
	context = base.g_context
	seat := &comp.seat
	src := (^Data_Source)(wl.resource_get_user_data(source)) if source != nil else nil
	if src != nil && src.used {
		wl.post_error(resource, u32(wl.Wl_Data_Device_Error.Used_Source), "the source was already used")
		return
	}
	ic := surface_from(icon)
	if ic != nil && ic.role != .None && ic.role != .Drag_Icon {
		wl.post_error(resource, u32(wl.Wl_Data_Device_Error.Role), "the drag icon surface has another role")
		return
	}
	// Only while this client holds the pointer: a button pressed on one of its surfaces.
	o := surface_from(origin)
	if comp.drag != nil || len(seat.buttons) == 0 || seat.grab_surface == nil || seat.grab_surface.client != client || o == nil {
		if source != nil do wl.wl_data_source_send_cancelled(source)
		return
	}
	if src != nil do src.used = true
	if ic != nil do ic.role = .Drag_Icon
	comp.drag = new(Dnd_Drag)
	comp.drag^ = {client = client, source = src, origin = o, icon = ic}
	seat_drag_started() // the pointer leaves the origin: from now on it belongs to the drag
}

// The pointer moved during a drag; `target` is the surface under it (nil: none).
drag_motion :: proc(target: ^Surface, local: [2]f64, time: u32) {
	d := comp.drag
	target := target
	if target != nil && d.source == nil && target.client != d.client do target = nil // in-client drag
	if target != d.focus {
		drag_leave()
		if target != nil do drag_enter(target, local)
		return
	}
	if target == nil do return
	for dev in comp.data_devices {
		if dev.client == target.client && dev.kind == .Clipboard {
			wl.wl_data_device_send_motion(dev.resource, time, wl.fixed_from_f64(local.x), wl.fixed_from_f64(local.y))
		}
	}
}

@(private = "file")
drag_enter :: proc(target: ^Surface, local: [2]f64) {
	d := comp.drag
	d.focus = target
	serial := comp_next_serial()
	for dev in comp.data_devices {
		if dev.client != target.client || dev.kind != .Clipboard do continue
		offer_res: ^wl.Resource
		if d.source != nil {
			if o := new_offer(dev, d.source); o != nil {
				o.dnd = true
				wl.wl_data_device_send_data_offer(dev.resource, o.resource)
				for m in d.source.mimes do wl.wl_data_offer_send_offer(o.resource, m)
				if wl.resource_get_version(o.resource) >= 3 do wl.wl_data_offer_send_source_actions(o.resource, d.source.actions)
				d.offer = o
				offer_res = o.resource
			}
		}
		wl.wl_data_device_send_enter(dev.resource, serial, target.resource, wl.fixed_from_f64(local.x), wl.fixed_from_f64(local.y), offer_res)
	}
	if d.offer != nil && wl.resource_get_version(d.offer.resource) < 3 do offer_update_action(d.offer)
}

@(private = "file")
drag_leave :: proc() {
	d := comp.drag
	if d.focus != nil {
		for dev in comp.data_devices {
			if dev.client == d.focus.client && dev.kind == .Clipboard do wl.wl_data_device_send_leave(dev.resource)
		}
	}
	// a left offer can no longer be read (unless it was dropped: the transfer goes on)
	if d.offer != nil && !d.offer.dropped do d.offer.source = nil
	d.focus, d.offer = nil, nil
}

// The last button went up: drop where the target accepted, else cancel.
drag_drop :: proc() {
	d := comp.drag
	o := d.offer
	if d.focus != nil && o != nil && o.source != nil && o.accepted && o.action != 0 {
		o.dropped = true
		for dev in comp.data_devices {
			if dev.client == d.focus.client && dev.kind == .Clipboard do wl.wl_data_device_send_drop(dev.resource)
		}
		if wl.resource_get_version(d.source.resource) >= 3 do wl.wl_data_source_send_dnd_drop_performed(d.source.resource)
		// No leave after a drop (as Weston): the target is still reading the data, and
		// GTK treats a leave as the drag going away, which can throw the drop out.
		d.focus, d.offer = nil, nil
		drag_end(cancelled = false)
	} else {
		drag_end(cancelled = true)
	}
}

// Ends the drag; a cancelled one tells the source.
drag_end :: proc(cancelled: bool) {
	d := comp.drag
	if d == nil do return
	if cancelled && d.source != nil do wl.wl_data_source_send_cancelled(d.source.resource)
	drag_leave()
	comp.drag = nil
	free(d)
	seat_drag_ended()
}

// A surface is going away: the drag forgets it (and ends if it started there).
drag_surface_destroyed :: proc(s: ^Surface) {
	d := comp.drag
	if d == nil do return
	if d.icon == s do d.icon = nil
	if d.focus == s {
		d.focus = nil
		if d.offer != nil && !d.offer.dropped do d.offer.source = nil
		d.offer = nil
	}
	if d.origin == s do drag_end(cancelled = true)
}

// The drag icon and where to draw it (output pixels), if a drag shows one.
drag_icon :: proc() -> (^Surface, bool) {
	d := comp.drag
	if d == nil || d.icon == nil || !d.icon.has_buffer do return nil, false
	return d.icon, true
}

data_init :: proc() {
	wl.global_create(comp.display, &wl.wl_data_device_manager_interface, 3, nil, bind_data_device_manager)
	wl.global_create(comp.display, &wl.zwp_primary_selection_device_manager_v1_interface, 1, nil, bind_primary_selection_manager)
}

data_shutdown :: proc() {
	if comp.drag != nil {
		free(comp.drag)
		comp.drag = nil
	}
	delete(comp.data_devices)
	delete(comp.data_offers)
}
