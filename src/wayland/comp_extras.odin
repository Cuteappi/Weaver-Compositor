// Smaller protocols:
//   wp_viewporter          crop (source) and scale (destination) a surface's buffer
//   wp_fractional_scale_v1 tell clients the scale to render at (WC's output is 1.0)
//   wp_cursor_shape_v1     clients name a cursor ("text", "pointer"...) instead of drawing it
package wayland

import "wc:base"

import "core:fmt"
import "core:strings"
import "packages:wl"

// ---------------------------------------------------------------------------- viewporter

@(private = "file")
viewport_surface :: proc "contextless" (r: ^wl.Resource) -> ^Surface {
	return (^Surface)(wl.resource_get_user_data(r))
}

@(private = "file")
viewport_impl := wl.Wp_Viewport_Requests {
	destroy = req_destroy,
	set_source = proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, width, height: wl.Fixed) {
		s := viewport_surface(resource)
		if s == nil do return
		w, h := wl.fixed_to_f64(width), wl.fixed_to_f64(height)
		s.pending.vp_set = true
		if w == -1 && h == -1 {
			s.pending.vp_has_src = false // unset
			return
		}
		s.pending.vp_has_src = w > 0 && h > 0
		s.pending.vp_src = {f32(wl.fixed_to_f64(x)), f32(wl.fixed_to_f64(y)), f32(w), f32(h)}
	},
	set_destination = proc "c" (client: ^wl.Client, resource: ^wl.Resource, width, height: i32) {
		s := viewport_surface(resource)
		if s == nil do return
		s.pending.vp_set = true
		s.pending.vp_has_dst = width > 0 && height > 0
		s.pending.vp_dst = {width, height}
	},
}

@(private = "file")
viewport_destroyed :: proc "c" (resource: ^wl.Resource) {
	if s := viewport_surface(resource); s != nil {
		s.viewport = nil
		s.pending.vp_set = true
		s.pending.vp_has_src = false
		s.pending.vp_has_dst = false
	}
}

// On commit (after the viewport state was applied): the surface's size and the part of
// its buffer it shows.
surface_apply_viewport :: proc(s: ^Surface) {
	if !s.has_buffer do return
	scale := f32(max(s.scale, 1))
	bw, bh := f32(s.buffer_size.x) / scale, f32(s.buffer_size.y) / scale
	s.uv_base = {0, 0, 1, 1}
	size := [2]i32{i32(bw), i32(bh)}
	if s.vp_has_src && bw > 0 && bh > 0 {
		src := s.vp_src
		s.uv_base = {src[0] / bw, src[1] / bh, src[2] / bw, src[3] / bh}
		size = {i32(src[2]), i32(src[3])}
	}
	if s.vp_has_dst do size = s.vp_dst
	s.size = {max(size.x, 1), max(size.y, 1)}
	if s.y_invert {
		// sample rows bottom-up: v -> 1 - v
		s.uv_base.y = 1 - s.uv_base.y
		s.uv_base.w = -s.uv_base.w
	}
}

@(private = "file")
viewporter_impl := wl.Wp_Viewporter_Requests {
	destroy = req_destroy,
	get_viewport = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface: ^wl.Resource) {
		context = base.g_context
		s := surface_from(surface)
		if s.viewport != nil {
			wl.post_error(resource, u32(wl.Wp_Viewporter_Error.Viewport_Exists), "surface already has a viewport")
			return
		}
		res := wl.resource_create(client, &wl.wp_viewport_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		s.viewport = res
		wl.resource_set_implementation(res, &viewport_impl, s, viewport_destroyed)
	},
}

// The wl_surface is gone before its viewport: the viewport becomes inert.
viewport_surface_gone :: proc(s: ^Surface) {
	if s.viewport != nil do wl.resource_set_user_data(s.viewport, nil)
	if s.fractional != nil do wl.resource_set_user_data(s.fractional, nil)
}

// ---------------------------------------------------------------------------- fractional scale

@(private = "file")
fractional_impl := wl.Wp_Fractional_Scale_V1_Requests {
	destroy = req_destroy,
}

@(private = "file")
fractional_manager_impl := wl.Wp_Fractional_Scale_Manager_V1_Requests {
	destroy = req_destroy,
	get_fractional_scale = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface: ^wl.Resource) {
		context = base.g_context
		s := surface_from(surface)
		if s.fractional != nil {
			wl.post_error(resource, u32(wl.Wp_Fractional_Scale_Manager_V1_Error.Fractional_Scale_Exists), "surface already has a fractional scale object")
			return
		}
		res := wl.resource_create(client, &wl.wp_fractional_scale_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		s.fractional = res
		wl.resource_set_implementation(res, &fractional_impl, s, proc "c" (r: ^wl.Resource) {
			if s := (^Surface)(wl.resource_get_user_data(r)); s != nil do s.fractional = nil
		})
		wl.wp_fractional_scale_v1_send_preferred_scale(res, 120) // 120 = scale 1.0
	},
}

// ---------------------------------------------------------------------------- cursor shape

@(private = "file")
cursor_device_impl := wl.Wp_Cursor_Shape_Device_V1_Requests {
	destroy = req_destroy,
	set_shape = proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32, shape: u32) {
		context = base.g_context
		seat := &comp.seat
		// only the client the pointer is over may change the cursor
		if seat.pointer_focus == nil || seat.pointer_focus.client != client do return
		seat.cursor_surface = nil
		seat.cursor_hidden = false
		seat.cursor_shape = shape
	},
}

@(private = "file")
cursor_manager_impl := wl.Wp_Cursor_Shape_Manager_V1_Requests {
	destroy = req_destroy,
	get_pointer = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, pointer: ^wl.Resource) {
		res := wl.resource_create(client, &wl.wp_cursor_shape_device_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &cursor_device_impl, nil, nil)
	},
	get_tablet_tool_v2 = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, tablet_tool: ^wl.Resource) {
		res := wl.resource_create(client, &wl.wp_cursor_shape_device_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &cursor_device_impl, nil, nil)
	},
}

// ---------------------------------------------------------------------------- globals

extras_init :: proc() {
	wl.global_create(comp.display, &wl.wp_viewporter_interface, 1, nil, proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
		res := wl.resource_create(client, &wl.wp_viewporter_interface, i32(version), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &viewporter_impl, nil, nil)
	})
	wl.global_create(comp.display, &wl.wp_fractional_scale_manager_v1_interface, 1, nil, proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
		res := wl.resource_create(client, &wl.wp_fractional_scale_manager_v1_interface, i32(version), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &fractional_manager_impl, nil, nil)
	})
	wl.global_create(comp.display, &wl.wp_cursor_shape_manager_v1_interface, 1, nil, proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
		res := wl.resource_create(client, &wl.wp_cursor_shape_manager_v1_interface, i32(version), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &cursor_manager_impl, nil, nil)
	})
}

// ---------------------------------------------------------------------------- xdg-activation
// A client asks for a token (e.g. a terminal about to open a link), hands it to another
// client, which activates its window with it: the engine then flies to and focuses it.
// Tokens are only issued to the focused client, so background apps cannot steal focus.

@(private = "file")
activation_tokens: [dynamic]string

@(private = "file")
token_impl := wl.Xdg_Activation_Token_V1_Requests {
	set_serial  = proc "c" (client: ^wl.Client, resource: ^wl.Resource, serial: u32, seat: ^wl.Resource) {},
	set_app_id  = proc "c" (client: ^wl.Client, resource: ^wl.Resource, app_id: cstring) {},
	set_surface = proc "c" (client: ^wl.Client, resource: ^wl.Resource, surface: ^wl.Resource) {},
	commit = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
		context = base.g_context
		focus := comp.seat.keyboard_focus
		token := fmt.aprintf("wc-%d-%d", time_ns(), len(activation_tokens))
		wl.xdg_activation_token_v1_send_done(resource, strings.clone_to_cstring(token, context.temp_allocator))
		if focus != nil && focus.client == client {
			append(&activation_tokens, token)
			if len(activation_tokens) > 64 {
				delete(activation_tokens[0])
				ordered_remove(&activation_tokens, 0)
			}
		} else {
			delete(token) // an unfocused client gets a token that will not activate anything
		}
	},
	destroy = req_destroy,
}

@(private = "file")
activation_impl := wl.Xdg_Activation_V1_Requests {
	destroy = req_destroy,
	get_activation_token = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
		res := wl.resource_create(client, &wl.xdg_activation_token_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &token_impl, nil, nil)
	},
	activate = proc "c" (client: ^wl.Client, resource: ^wl.Resource, token: cstring, surface: ^wl.Resource) {
		context = base.g_context
		valid := false
		for t, i in activation_tokens {
			if t == string(token) {
				delete(t)
				ordered_remove(&activation_tokens, i)
				valid = true
				break
			}
		}
		if !valid do return
		if t := surface_toplevel(surface_from(surface)); t != nil do push_window_event(.Request_Activate, t.window)
	},
}

activation_init :: proc() {
	wl.global_create(comp.display, &wl.xdg_activation_v1_interface, 1, nil, proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
		res := wl.resource_create(client, &wl.xdg_activation_v1_interface, i32(version), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &activation_impl, nil, nil)
	})
}

activation_shutdown :: proc() {
	for t in activation_tokens do delete(t)
	delete(activation_tokens)
}
