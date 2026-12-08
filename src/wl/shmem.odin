// wl_shm: clients share pixel buffers through memory-mapped files (pools) and carve
// wl_buffers out of them.
//
// A client can shrink the file under us, so reading past its new end raises SIGBUS. While
// the compositor reads a buffer (shmem_buffer_begin_access .. end_access) a SIGBUS inside
// that pool's mapping is caught: the range is replaced with zero pages so the copy
// finishes, and the client is disconnected for the error afterwards.
package wl

import "core:c"
import "core:sys/linux"
import "core:sys/posix"

SHMEM_FORMAT_ARGB8888 :: 0
SHMEM_FORMAT_XRGB8888 :: 1

Shmem_Pool :: struct {
	refs:     int,  // the pool resource + each buffer made from it
	data:     rawptr,
	size:     int,
	sigbus:   bool, // a SIGBUS hit this pool during an access
	writable: bool, // mapped read-write: screen capture writes into such buffers (comp_screencopy.odin)
}

Shmem_Buffer :: struct {
	resource: ^Resource,
	pool:     ^Shmem_Pool,
	offset:   i32,
	width:    i32,
	height:   i32,
	stride:   i32,
	format:   u32,
}

@(private = "file")
pool_unref :: proc(p: ^Shmem_Pool) {
	p.refs -= 1
	if p.refs > 0 do return
	if p.data != nil do linux.munmap(p.data, uint(p.size))
	free(p)
}

display_init_shmem :: proc(d: ^Display) -> c.int {
	append(&d.shmem_formats, SHMEM_FORMAT_ARGB8888, SHMEM_FORMAT_XRGB8888)
	global_create(d, &wl_shm_interface, 1, d, proc "c" (client: ^Client, data: rawptr, version: u32, id: u32) {
		context = lib_context
		res := resource_create(client, &wl_shm_interface, i32(version), id)
		if res == nil { client_post_no_memory(client); return }
		resource_set_implementation(res, &shmem_impl, data, nil)
		for f in (^Display)(data).shmem_formats do wl_shm_send_format(res, f)
	})
	return 0
}

display_add_shmem_format :: proc(d: ^Display, format: u32) -> ^u32 {
	append(&d.shmem_formats, format)
	return &d.shmem_formats[len(d.shmem_formats) - 1]
}

@(private = "file")
shmem_impl := Wl_Shm_Requests {
	create_pool = proc "c" (client: ^Client, resource: ^Resource, id: u32, fd: i32, size: i32) {
		context = lib_context
		defer linux.close(linux.Fd(fd))
		if size <= 0 {
			post_error(resource, u32(Wl_Shm_Error.Invalid_Stride), "invalid size")
			return
		}
		// read-write if the client's fd allows it (a recorder's buffer is written by us);
		// read-only otherwise (a sealed or O_RDONLY fd), which is all a window's buffer needs
		writable := true
		data, err := linux.mmap(0, uint(size), {.READ, .WRITE}, {.SHARED}, linux.Fd(fd))
		if err != .NONE {
			writable = false
			data, err = linux.mmap(0, uint(size), {.READ}, {.SHARED}, linux.Fd(fd))
		}
		if err != .NONE {
			post_error(resource, u32(Wl_Shm_Error.Invalid_Fd), "failed mmap of the pool fd")
			return
		}
		pool := new(Shmem_Pool)
		pool^ = {refs = 1, data = data, size = int(size), writable = writable}
		res := resource_create(client, &wl_shm_pool_interface, resource_get_version(resource), id)
		if res == nil {
			pool_unref(pool)
			client_post_no_memory(client)
			return
		}
		resource_set_implementation(res, &pool_impl, pool, proc "c" (r: ^Resource) {
			context = lib_context
			pool_unref((^Shmem_Pool)(r.data))
		})
	},
	release = proc "c" (client: ^Client, resource: ^Resource) {
		resource_destroy(resource)
	},
}

@(private = "file")
pool_impl := Wl_Shm_Pool_Requests {
	create_buffer = proc "c" (client: ^Client, resource: ^Resource, id: u32, offset, width, height, stride: i32, format: u32) {
		context = lib_context
		pool := (^Shmem_Pool)(resource.data)
		known := false
		for f in client.display.shmem_formats do if f == format do known = true
		if !known {
			post_error(resource, u32(Wl_Shm_Error.Invalid_Format), "unsupported format")
			return
		}
		if offset < 0 || width <= 0 || height <= 0 || i64(stride) < i64(width) * 4 || i64(offset) + i64(stride) * i64(height) > i64(pool.size) {
			post_error(resource, u32(Wl_Shm_Error.Invalid_Stride), "invalid buffer size, stride or offset")
			return
		}
		res := resource_create(client, &wl_buffer_interface, 1, id)
		if res == nil { client_post_no_memory(client); return }
		buf := new(Shmem_Buffer)
		buf^ = {resource = res, pool = pool, offset = offset, width = width, height = height, stride = stride, format = format}
		pool.refs += 1
		resource_set_implementation(res, &shmem_buffer_impl, buf, proc "c" (r: ^Resource) {
			context = lib_context
			b := (^Shmem_Buffer)(r.data)
			pool_unref(b.pool)
			free(b)
		})
	},
	destroy = proc "c" (client: ^Client, resource: ^Resource) {
		resource_destroy(resource)
	},
	resize = proc "c" (client: ^Client, resource: ^Resource, size: i32) {
		context = lib_context
		pool := (^Shmem_Pool)(resource.data)
		if int(size) < pool.size {
			post_error(resource, u32(Wl_Shm_Error.Invalid_Fd), "shrinking pool invalid")
			return
		}
		data, err := linux.mremap(pool.data, uint(pool.size), uint(size), {.MAYMOVE})
		if err != .NONE {
			post_error(resource, u32(Wl_Shm_Error.Invalid_Fd), "failed mremap")
			return
		}
		pool.data, pool.size = data, int(size)
	},
}

@(private = "file")
shmem_buffer_impl := Wl_Buffer_Requests {
	destroy = proc "c" (client: ^Client, resource: ^Resource) {
		resource_destroy(resource)
	},
}

// The shmem buffer behind a wl_buffer, or nil if it is not one of ours.
shmem_buffer_get :: proc "contextless" (r: ^Resource) -> ^Shmem_Buffer {
	if r == nil || r.impl != &shmem_buffer_impl do return nil
	return (^Shmem_Buffer)(r.data)
}

shmem_buffer_get_data   :: proc "contextless" (b: ^Shmem_Buffer) -> rawptr { return rawptr(uintptr(b.pool.data) + uintptr(b.offset)) }
shmem_buffer_get_stride :: proc "contextless" (b: ^Shmem_Buffer) -> i32 { return b.stride }
shmem_buffer_get_format :: proc "contextless" (b: ^Shmem_Buffer) -> u32 { return b.format }
shmem_buffer_get_width  :: proc "contextless" (b: ^Shmem_Buffer) -> i32 { return b.width }
shmem_buffer_get_height :: proc "contextless" (b: ^Shmem_Buffer) -> i32 { return b.height }
shmem_buffer_writable   :: proc "contextless" (b: ^Shmem_Buffer) -> bool { return b.pool.writable }

// ---------------------------------------------------------------------------- SIGBUS guard

@(private = "file")
accessing: ^Shmem_Pool // the pool being read right now (single-threaded compositor)

@(private = "file")
old_sigbus: posix.sigaction_t

@(private = "file")
sigbus_installed: bool

@(private = "file")
on_sigbus :: proc "c" (sig: posix.Signal, info: ^posix.siginfo_t, ctx: rawptr) {
	p := accessing
	addr := uintptr(info.si_addr)
	if p != nil && addr >= uintptr(p.data) && addr < uintptr(p.data) + uintptr(p.size) {
		// replace the vanished pages with zeros so the copy can finish (async-signal-safe:
		// a raw mmap syscall only)
		linux.mmap(uintptr(p.data), uint(p.size), {.READ, .WRITE}, {.PRIVATE, .FIXED, .ANONYMOUS})
		p.sigbus = true
		return
	}
	// not ours: crash as usual
	posix.sigaction(.SIGBUS, &old_sigbus, nil)
	posix.raise(.SIGBUS)
}

shmem_buffer_begin_access :: proc "contextless" (b: ^Shmem_Buffer) {
	if !sigbus_installed {
		sigbus_installed = true
		act: posix.sigaction_t
		act.sa_sigaction = on_sigbus
		act.sa_flags = {.SIGINFO, .SA_NODEFER}
		posix.sigaction(.SIGBUS, &act, &old_sigbus)
	}
	accessing = b.pool
}

shmem_buffer_end_access :: proc "contextless" (b: ^Shmem_Buffer) {
	accessing = nil
	if b.pool.sigbus {
		b.pool.sigbus = false
		post_error(b.resource, u32(Wl_Shm_Error.Invalid_Fd), "error accessing SHMEM buffer")
	}
}
