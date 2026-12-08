// Bindings for the parts of libdrm (xf86drm.h, xf86drmMode.h) the KMS backend uses:
// resources, connectors, planes, properties, atomic commits, framebuffers and events.
package libdrm

import "core:c"

foreign import libdrm "system:drm"

Mode_Info :: struct {
	clock:                                           u32,
	hdisplay, hsync_start, hsync_end, htotal, hskew: u16,
	vdisplay, vsync_start, vsync_end, vtotal, vscan: u16,
	vrefresh:                                        u32,
	flags:                                           u32,
	type:                                            u32,
	name:                                            [32]u8,
}
#assert(size_of(Mode_Info) == 68)

Mode_Res :: struct {
	count_fbs:        c.int,
	fbs:              [^]u32,
	count_crtcs:      c.int,
	crtcs:            [^]u32,
	count_connectors: c.int,
	connectors:       [^]u32,
	count_encoders:   c.int,
	encoders:         [^]u32,
	min_width, max_width:   u32,
	min_height, max_height: u32,
}

Mode_Encoder :: struct {
	encoder_id, encoder_type, crtc_id, possible_crtcs, possible_clones: u32,
}

Connection :: enum c.int {
	Connected    = 1,
	Disconnected = 2,
	Unknown      = 3,
}

Mode_Connector :: struct {
	connector_id:      u32,
	encoder_id:        u32,
	connector_type:    u32,
	connector_type_id: u32,
	connection:        Connection,
	mm_width, mm_height: u32,
	subpixel:          c.int,
	count_modes:       c.int,
	modes:             [^]Mode_Info,
	count_props:       c.int,
	props:             [^]u32,
	prop_values:       [^]u64,
	count_encoders:    c.int,
	encoders:          [^]u32,
}

Mode_Plane :: struct {
	count_formats:  u32,
	formats:        [^]u32,
	plane_id:       u32,
	crtc_id:        u32,
	fb_id:          u32,
	crtc_x, crtc_y: u32,
	x, y:           u32,
	possible_crtcs: u32,
	gamma_size:     u32,
}

Mode_Plane_Res :: struct {
	count_planes: u32,
	planes:       [^]u32,
}

Mode_Object_Properties :: struct {
	count_props: u32,
	props:       [^]u32,
	prop_values: [^]u64,
}

Mode_Property :: struct {
	prop_id:      u32,
	flags:        u32,
	name:         [32]u8,
	count_values: c.int,
	values:       [^]u64,
	count_enums:  c.int,
	enums:        rawptr,
	count_blobs:  c.int,
	blob_ids:     [^]u32,
}

Mode_Property_Blob :: struct {
	id:     u32,
	length: u32,
	data:   rawptr,
}

Format_Modifier_Iterator :: struct {
	fmt_idx, mod_idx: u32,
	fmt:              u32,
	mod:              u64,
}

Atomic_Req :: struct {}

Page_Flip_Handler2 :: proc "c" (fd: c.int, sequence, tv_sec, tv_usec, crtc_id: c.uint, user_data: rawptr)

Event_Context :: struct {
	version:            c.int,
	vblank_handler:     rawptr,
	page_flip_handler:  rawptr,
	page_flip_handler2: Page_Flip_Handler2,
	sequence_handler:   rawptr,
}

OBJECT_CRTC      :: 0xcccccccc
OBJECT_CONNECTOR :: 0xc0c0c0c0
OBJECT_PLANE     :: 0xeeeeeeee

CLIENT_CAP_UNIVERSAL_PLANES :: 2
CLIENT_CAP_ATOMIC           :: 3
CAP_ADDFB2_MODIFIERS        :: 0x10

MODE_PAGE_FLIP_EVENT   :: 0x01
MODE_ATOMIC_TEST_ONLY  :: 0x0100
MODE_ATOMIC_NONBLOCK   :: 0x0200
MODE_ATOMIC_ALLOW_MODESET :: 0x0400
MODE_FB_MODIFIERS      :: 1 << 1
MODE_TYPE_PREFERRED    :: 1 << 3
MODE_FLAG_INTERLACE    :: 1 << 4
MODE_FLAG_DBLSCAN      :: 1 << 5

PLANE_TYPE_PRIMARY :: 1

// dumb buffers: plain, linear, CPU-mapped scanout memory any KMS driver can make
Mode_Create_Dumb :: struct {
	height, width, bpp, flags: u32,
	handle, pitch:             u32, // out
	size:                      u64, // out
}
Mode_Map_Dumb :: struct {
	handle, pad: u32,
	offset:      u64, // out: for mmap on the device fd
}
Mode_Destroy_Dumb :: struct {
	handle: u32,
}
#assert(size_of(Mode_Create_Dumb) == 32)
#assert(size_of(Mode_Map_Dumb) == 16)
// _IOWR('d', nr, struct)
IOCTL_MODE_CREATE_DUMB  :: 0xC0000000 | (32 << 16) | (0x64 << 8) | 0xB2
IOCTL_MODE_MAP_DUMB     :: 0xC0000000 | (16 << 16) | (0x64 << 8) | 0xB3
IOCTL_MODE_DESTROY_DUMB :: 0xC0000000 | (4 << 16) | (0x64 << 8) | 0xB4

SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT :: 1 << 1

@(default_calling_convention = "c")
foreign libdrm {
	drmSetClientCap :: proc(fd: c.int, capability: u64, value: u64) -> c.int ---
	drmGetCap :: proc(fd: c.int, capability: u64, value: ^u64) -> c.int ---
	drmHandleEvent :: proc(fd: c.int, ctx: ^Event_Context) -> c.int ---
	drmPrimeFDToHandle :: proc(fd: c.int, prime_fd: c.int, handle: ^u32) -> c.int ---
	drmCloseBufferHandle :: proc(fd: c.int, handle: u32) -> c.int ---
	drmIoctl :: proc(fd: c.int, request: c.ulong, arg: rawptr) -> c.int ---

	// timeline syncobjs (explicit sync with clients, wp_linux_drm_syncobj_v1)
	drmSyncobjCreate         :: proc(fd: c.int, flags: u32, handle: ^u32) -> c.int ---
	drmSyncobjDestroy        :: proc(fd: c.int, handle: u32) -> c.int ---
	drmSyncobjFDToHandle     :: proc(fd: c.int, obj_fd: c.int, handle: ^u32) -> c.int ---
	drmSyncobjImportSyncFile :: proc(fd: c.int, handle: u32, sync_file_fd: c.int) -> c.int ---
	drmSyncobjTimelineSignal :: proc(fd: c.int, handles: [^]u32, points: [^]u64, handle_count: u32) -> c.int ---
	drmSyncobjTimelineWait   :: proc(fd: c.int, handles: [^]u32, points: [^]u64, num_handles: c.uint, timeout_nsec: i64, flags: c.uint, first_signaled: ^u32) -> c.int ---
	drmSyncobjTransfer       :: proc(fd: c.int, dst_handle: u32, dst_point: u64, src_handle: u32, src_point: u64, flags: u32) -> c.int ---
	drmSyncobjEventfd        :: proc(fd: c.int, handle: u32, point: u64, ev_fd: c.int, flags: u32) -> c.int ---

	drmModeGetResources :: proc(fd: c.int) -> ^Mode_Res ---
	drmModeFreeResources :: proc(ptr: ^Mode_Res) ---
	drmModeGetConnector :: proc(fd: c.int, connector_id: u32) -> ^Mode_Connector ---
	drmModeFreeConnector :: proc(ptr: ^Mode_Connector) ---
	drmModeGetEncoder :: proc(fd: c.int, encoder_id: u32) -> ^Mode_Encoder ---
	drmModeFreeEncoder :: proc(ptr: ^Mode_Encoder) ---
	drmModeGetPlaneResources :: proc(fd: c.int) -> ^Mode_Plane_Res ---
	drmModeFreePlaneResources :: proc(ptr: ^Mode_Plane_Res) ---
	drmModeGetPlane :: proc(fd: c.int, plane_id: u32) -> ^Mode_Plane ---
	drmModeFreePlane :: proc(ptr: ^Mode_Plane) ---

	drmModeObjectGetProperties :: proc(fd: c.int, object_id: u32, object_type: u32) -> ^Mode_Object_Properties ---
	drmModeFreeObjectProperties :: proc(ptr: ^Mode_Object_Properties) ---
	drmModeGetProperty :: proc(fd: c.int, property_id: u32) -> ^Mode_Property ---
	drmModeFreeProperty :: proc(ptr: ^Mode_Property) ---
	drmModeGetPropertyBlob :: proc(fd: c.int, blob_id: u32) -> ^Mode_Property_Blob ---
	drmModeFreePropertyBlob :: proc(ptr: ^Mode_Property_Blob) ---
	drmModeFormatModifierBlobIterNext :: proc(blob: ^Mode_Property_Blob, iter: ^Format_Modifier_Iterator) -> bool ---
	drmModeCreatePropertyBlob :: proc(fd: c.int, data: rawptr, size: c.size_t, id: ^u32) -> c.int ---
	drmModeDestroyPropertyBlob :: proc(fd: c.int, id: u32) -> c.int ---

	drmModeAddFB2WithModifiers :: proc(fd: c.int, width, height, pixel_format: u32, handles, pitches, offsets: ^[4]u32, modifier: ^[4]u64, buf_id: ^u32, flags: u32) -> c.int ---
	drmModeRmFB :: proc(fd: c.int, buffer_id: u32) -> c.int ---

	drmModeAtomicAlloc :: proc() -> ^Atomic_Req ---
	drmModeAtomicFree :: proc(req: ^Atomic_Req) ---
	drmModeAtomicAddProperty :: proc(req: ^Atomic_Req, object_id, property_id: u32, value: u64) -> c.int ---
	drmModeAtomicCommit :: proc(fd: c.int, req: ^Atomic_Req, flags: u32, user_data: rawptr) -> c.int ---
}
