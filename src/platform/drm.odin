// Kernel interfaces for sharing GPU buffers with clients:
//
//   * DRM timeline syncobjs (through libdrm): explicit sync (wp_linux_drm_syncobj_v1). A
//     timeline is a kernel object holding a fence per 64-bit point; the client says "the
//     buffer is ready at point A" and "tell me at point R when you are done with it". We
//     watch A through an eventfd and attach our own fence to R.
//   * dma-buf implicit fences, for clients without explicit sync: the kernel keeps the
//     fences of the last GPU writes on the buffer itself (a dma-buf ioctl, not libdrm's).
//
// Fences move between the kernel and Vulkan as sync_file fds.
package platform

import "core:c"
import "core:fmt"
import "core:log"
import "core:sys/linux"
import drm "packages:bindings/libdrm"

drm_fd: linux.Fd = -1 // the render node of the GPU we composite on

@(private = "file")
Dma_Buf_Export_Sync_File :: struct {
	flags: u32,
	fd:    i32,
}

// _IOWR(type, nr, size)
@(private = "file")
iowr :: #force_inline proc "contextless" (type: u8, nr: u32, size: int) -> u32 {
	return 3 << 30 | u32(size) << 16 | u32(type) << 8 | nr
}

@(private = "file") DMA_BUF_SYNC_READ :: 1 << 0

@(private = "file")
ioctl :: proc(fd: linux.Fd, request: u32, arg: rawptr) -> linux.Errno {
	for {
		ret := linux.ioctl(fd, request, uintptr(arg))
		if int(ret) >= 0 do return .NONE
		err := linux.Errno(-int(ret))
		if err != .EINTR && err != .EAGAIN do return err
	}
}

// dup() with close-on-exec: plain dup() drops the flag, so the copy would leak into every
// program WC starts afterwards (spawn). Every fd WC keeps should be CLOEXEC.
dup_cloexec :: proc(fd: linux.Fd) -> (linux.Fd, linux.Errno) {
	return linux.fcntl(fd, linux.F_DUPFD_CLOEXEC, 0)
}

// Opens the render node (/dev/dri/renderD<minor>) of the GPU we render on.
drm_open :: proc(minor: i64) -> bool {
	if minor == 0 do return false
	path := fmt.ctprintf("/dev/dri/renderD%d", minor)
	fd, err := linux.open(path, {.RDWR, .CLOEXEC})
	if err != .NONE {
		log.warnf("cannot open %s: %v (no GPU buffer sharing)", path, err)
		return false
	}
	drm_fd = fd
	return true
}

drm_close :: proc() {
	if drm_fd >= 0 do linux.close(drm_fd)
	drm_fd = -1
}

// Imports a client's timeline syncobj fd; returns the handle (0 = failure).
syncobj_import :: proc(fd: i32) -> u32 {
	handle: u32
	if drm.drmSyncobjFDToHandle(c.int(drm_fd), c.int(fd), &handle) != 0 do return 0
	return handle
}

syncobj_destroy :: proc(handle: u32) {
	drm.drmSyncobjDestroy(c.int(drm_fd), handle)
}

// Has the client's work for a timeline point finished? (false also when not yet submitted)
syncobj_point_signaled :: proc(handle: u32, point: u64) -> bool {
	h, p := handle, point
	// an absolute timeout of 0 has already expired, so this only checks
	return drm.drmSyncobjTimelineWait(c.int(drm_fd), &h, &p, 1, 0, drm.SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT, nil) == 0
}

// An eventfd that becomes readable once a timeline point signals (even if the client has
// not submitted the work for it yet), or -1.
syncobj_eventfd :: proc(handle: u32, point: u64) -> linux.Fd {
	efd, err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if err != .NONE do return -1
	if drm.drmSyncobjEventfd(c.int(drm_fd), handle, point, c.int(efd), 0) != 0 {
		linux.close(efd)
		return -1
	}
	return efd
}

// Makes a timeline point signal when the sync_file fence does. Takes ownership of `fd`.
// fd < 0 signals the point right away. (The fence goes into a temporary binary syncobj,
// which is then transferred onto the timeline point.)
syncobj_signal_with :: proc(handle: u32, point: u64, fd: i32) -> bool {
	cfd := c.int(drm_fd)
	if fd < 0 {
		h, p := handle, point
		return drm.drmSyncobjTimelineSignal(cfd, &h, &p, 1) == 0
	}
	defer linux.close(linux.Fd(fd))
	tmp: u32
	if drm.drmSyncobjCreate(cfd, 0, &tmp) != 0 do return false
	defer drm.drmSyncobjDestroy(cfd, tmp)
	if drm.drmSyncobjImportSyncFile(cfd, tmp, c.int(fd)) != 0 do return false
	return drm.drmSyncobjTransfer(cfd, handle, point, tmp, 0, 0) == 0
}

// The fences of pending GPU writes to a dma-buf as a sync_file fd (implicit sync), or -1.
dmabuf_export_sync_file :: proc(dmabuf_fd: i32) -> i32 {
	args := Dma_Buf_Export_Sync_File{flags = DMA_BUF_SYNC_READ, fd = -1}
	if ioctl(linux.Fd(dmabuf_fd), iowr('b', 2, size_of(args)), &args) != .NONE do return -1
	return args.fd
}

// dev_t as glibc's makedev encodes it (zwp_linux_dmabuf_feedback_v1 sends it raw).
makedev :: proc(major, minor: i64) -> u64 {
	ma, mi := u64(major), u64(minor)
	return (ma & 0xfffff000) << 32 | (ma & 0xfff) << 8 | (mi & 0xffffff00) << 12 | (mi & 0xff)
}
