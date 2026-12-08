"""dma-buf formats: builds linear dma-bufs from memfds through /dev/udmabuf (no GPU
needed on the client side), so exact layouts can be tested: 10-bit and half-float RGB,
NV12/NV21/P010/YUV420/YVU420 video, planes in separate dma-bufs, y-inverted buffers.

Each format is shown as a window filled with a known colour; WC must create the buffer
(zwp_linux_buffer_params_v1.created), and a screenshot taken meanwhile shows the colours.

Run inside WC:  build/wc --exec 'python3 tools/wltest/test_dmabuf.py /tmp/result' --at 6 shot:/tmp/fmt.png
"""
import fcntl
import mmap
import os
import struct
import sys
import time

from wlclient import Client, toplevel

UDMABUF_CREATE = 0x40187542  # _IOW('u', 0x42, struct udmabuf_create)
W, H = 320, 180  # even: 4:2:0 formats need it


def fourcc(s):
    return struct.unpack("<I", s.encode())[0]


def udmabuf(data):
    """A dma-buf holding `data` (linear), as an fd."""
    # GPUs import whole aligned blocks (NVIDIA: 64 KiB granules, plus room for its own
    # per-plane alignment); real allocators pad buffers the same way
    size = ((len(data) + 0xFFFF) & ~0xFFFF) + 0x20000
    mfd = os.memfd_create("wltest-dmabuf", os.MFD_ALLOW_SEALING)
    os.ftruncate(mfd, size)
    with mmap.mmap(mfd, size) as m:
        m[: len(data)] = data
    fcntl.fcntl(mfd, 1033, 2)  # F_ADD_SEALS, F_SEAL_SHRINK (udmabuf requires it)
    dev = os.open("/dev/udmabuf", os.O_RDWR)
    try:
        # a mutable buffer makes ioctl return the call's result: the new fd
        fd = fcntl.ioctl(dev, UDMABUF_CREATE, bytearray(struct.pack("<IIQQ", mfd, 1, 0, size)), True)
    finally:
        os.close(dev)
        os.close(mfd)
    return fd


def yuv_of(rgb):
    """BT.709 limited range (what WC assumes for 720p+... and BT.601 below; we use 601 here
    since H < 720)."""
    r, g, b = [c / 255 for c in rgb]
    y = 0.299 * r + 0.587 * g + 0.114 * b
    u = (b - y) / 1.772
    v = (r - y) / 1.402
    return 16 + 219 * y, 128 + 224 * u, 128 + 224 * v


def planes_for(fmt, rgb, inverted=False):
    """(list of (bytes, stride)) for one W x H image of a single colour (an inverted buffer
    gets white first rows, so a correct flip puts the white at the bottom)."""
    r, g, b = rgb
    if inverted:
        top = bytes([255, 255, 255, 255]) * (W * H // 2)
        return [(top + bytes([b, g, r, 255]) * (W * H // 2), W * 4)]
    if fmt in ("XR24", "AR24"):
        return [(bytes([b, g, r, 255]) * (W * H), W * 4)]
    if fmt in ("XB24", "AB24"):
        return [(bytes([r, g, b, 255]) * (W * H), W * 4)]
    if fmt in ("XR30", "AR30"):
        px = 3 << 30 | (r * 4) << 20 | (g * 4) << 10 | (b * 4)
        return [(struct.pack("<I", px) * (W * H), W * 4)]
    if fmt in ("XB30", "AB30"):
        px = 3 << 30 | (b * 4) << 20 | (g * 4) << 10 | (r * 4)
        return [(struct.pack("<I", px) * (W * H), W * 4)]
    if fmt in ("XB4H", "AB4H"):
        px = struct.pack("<eeee", r / 255, g / 255, b / 255, 1.0)
        return [(px * (W * H), W * 8)]
    if fmt == "RG16":
        px = (r >> 3) << 11 | (g >> 2) << 5 | (b >> 3)
        return [(struct.pack("<H", px) * (W * H), W * 2)]
    y, u, v = yuv_of(rgb)
    y, u, v = round(y), round(u), round(v)
    if fmt in ("NV12", "NV21"):
        uv = bytes([u, v] if fmt == "NV12" else [v, u])
        return [(bytes([y]) * (W * H), W), (uv * (W // 2 * H // 2), W)]
    if fmt == "P010":
        y16, uv16 = struct.pack("<H", y << 8), struct.pack("<HH", u << 8, v << 8)
        return [(y16 * (W * H), W * 2), (uv16 * (W // 2 * H // 2), W * 2)]
    if fmt in ("YU12", "YV12"):
        cu, cv = bytes([u]) * (W // 2 * H // 2), bytes([v]) * (W // 2 * H // 2)
        second, third = (cu, cv) if fmt == "YU12" else (cv, cu)
        return [(bytes([y]) * (W * H), W), (second, W // 2), (third, W // 2)]
    raise ValueError(fmt)


c = Client()
c.compositor = c.bind("wl_compositor", 6)
wm = c.bind("xdg_wm_base", 6)
dmabuf = c.bind("zwp_linux_dmabuf_v1", 3)
results = []

CASES = [  # format, colour, separate dma-buf per plane, y-inverted
    ("XR24", (200, 40, 40), False, False),
    ("AR30", (40, 200, 40), False, False),
    ("XB30", (40, 40, 200), False, False),
    ("AB4H", (200, 200, 40), False, False),
    ("RG16", (200, 40, 200), False, False),
    ("NV12", (40, 200, 200), False, False),
    ("NV21", (230, 120, 30), False, False),
    ("P010", (120, 30, 230), False, False),
    ("YU12", (30, 230, 120), False, False),
    ("YV12", (230, 60, 160), False, False),  # chromatic: swapped U/V planes would show
    ("NV12", (200, 40, 40), True, False),
    ("XR24", (40, 40, 40), False, True),  # top half white in memory: shown at the bottom
]

if os.environ.get("NO_SPLIT"):
    # Vulkan validation layers 1.4.363 assert on disjoint DRM-modifier images (they index
    # VK_IMAGE_ASPECT_MEMORY_PLANE_i_BIT_EXT, the aspect the spec requires, into a 3-entry
    # table): skip that case when running under them
    CASES = [cs for cs in CASES if not cs[2]]
if os.environ.get("ONLY"):
    CASES = [cs for cs in CASES if cs[0] in os.environ["ONLY"].split(",")]
windows = []
for fmt, rgb, split, inverted in CASES:
    try:
        planes = planes_for(fmt, rgb, inverted)
        params = c.new_id()
        c.send(dmabuf, 1, "n", params)  # create_params
        if split:
            fds = [udmabuf(data) for data, _ in planes]
            offsets = [0] * len(planes)
        else:
            blob, offsets = b"", []
            for data, _ in planes:
                offsets.append(len(blob))
                blob += data + b"\0" * (-len(data) % 65536)
            fd = udmabuf(blob)
            fds = [fd] * len(planes)
        for i, (data, stride) in enumerate(planes):
            c.send(params, 1, "huuuuu", fds[i], i, offsets[i], stride, 0, 0)  # add, LINEAR
        for fd in set(fds):
            os.close(fd)
        state = {}
        c.on(params, 0, lambda p, st=state: st.__setitem__("buffer", struct.unpack("<I", p)[0]))  # created
        c.on(params, 1, lambda p, st=state: st.__setitem__("failed", True))
        c.send(params, 2, "iiuu", W, H, fourcc(fmt), 1 if inverted else 0)  # create
        c.roundtrip()
        name = f"{fmt}{' split' if split else ''}{' y-inverted' if inverted else ''}"
        ok = "buffer" in state
        results.append(f"{'PASS' if ok else 'FAIL'} {name} buffer created")
        if not ok:
            continue
        s, xs, tl = toplevel(c, wm, name)
        c.send(s, 1, "oii", state["buffer"], 0, 0)
        c.send(s, 2, "iiii", 0, 0, W, H)
        c.send(s, 6, "")
        windows.append(s)
    except OSError as e:
        results.append(f"FAIL {fmt}: {e}")

c.roundtrip()
results.append(f"{'PASS' if not c.errors else 'FAIL'} no protocol errors {c.errors if c.errors else ''}")
out = "\n".join(results) + "\n"
print(out, end="")
if len(sys.argv) > 1:
    with open(sys.argv[1], "w") as f:
        f.write(out)
time.sleep(float(os.environ.get("HOLD", "4")))  # keep the windows up for a screenshot
