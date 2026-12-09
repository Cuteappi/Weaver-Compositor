# WC (Weaver Compositor): a gamified 3D Wayland compositor

WC, the Weaver Compositor, is a Wayland compositor written in **Odin** and **Vulkan** where the desktop is a 3D scene.
The default scene is a rusted terminal booth in a rainy neon alley: **every CRT in the booth
is a workspace**. Choosing one flies the camera up to that TV until its glass fills the
view, with a strip of the set's frame still in sight; from then on the glass is a normal
desktop with **tiled windows (dwindle or master) by default, or floating ones**, drawn
pixel for pixel, and the TV's frame is the status bar: marquee bulbs for the workspaces,
an LED clock, a fluorescent title display, layout lamps and knobs, all part of the 3D
model and all clickable. Going from one TV to another pulls the camera back until both
are in view and swings across, smoothly even when you switch again mid-flight. CRT
workspaces show their picture through a real tube: phosphor stripes, scanlines, bloom
and curved glass, with fat pixels if you like. Desktop behaviour is scripted in
hot-reloaded, sandboxed Lua, and an in-scene editor lets you rearrange the monitors.

![Booth overview](assets/screenshots/booth-overview.png)

| Docked: MAIN tiled (master layout) | A CRT workspace (TERM, dwindle) |
|---|---|
| ![tiling](assets/screenshots/booth-tiling.png) | ![crt](assets/screenshots/booth-crt-workspace.png) |

## What works

- **Own Wayland server library** (`packages/wl/`, about 1,100 lines of Odin) in place of
  `libwayland-server`. The binary links no libwayland at all. It provides:
  - an epoll event loop;
  - the `wayland-N` socket and its lock file;
  - the wire format, including fd passing (`SCM_RIGHTS`);
  - per-client object maps with zombie ids and `delete_id`;
  - full validation of every incoming message against the protocol signature (argument types,
    nullability, object interfaces, new ids), so a bad client gets a `wl_display.error`
    and is disconnected rather than crashing WC;
  - buffered, non-blocking writes;
  - `wl_shm`, with a SIGBUS guard for clients that shrink a pool under us.

  The API keeps libwayland's names, so the compositor code reads the same.
- **Protocols**, all implemented without wlroots:
  - `wl_compositor` (v6), `wl_subcompositor` (with **synchronized subsurfaces**: a child's commits are cached and applied together with its parent's, nested to any depth), `wl_shm`, `wl_output`, `wl_seat` (pointer and keyboard, v8);
  - **clipboard and drag and drop**: `wl_data_device_manager` v3 (offers, copy/move/ask
    action negotiation, drag icons) and `zwp_primary_selection_v1`;
  - `xdg_wm_base` (toplevels, popups, positioners with **constraint adjustment**: menus
    flip, slide or shrink to stay on the output; fullscreen, maximize, move and resize
    requests; configure serials are checked);
  - subsurface stacking (`place_above` / `place_below`, applied with the parent's commit);
  - `zxdg_decoration_manager_v1` (always server-side);
  - **`zwlr_layer_shell_v1`** (launchers, bars, overlays; anchors, margins, exclusive zones, keyboard interactivity);
  - `wp_viewporter`, `wp_fractional_scale_v1`, `wp_cursor_shape_v1`, `xdg_activation_v1`;
  - **`zwp_linux_dmabuf_v1` (v4, with feedback) and `wp_linux_drm_syncobj_v1`**: see GPU clients below.

  foot, Firefox, Thunar (GTK), fuzzel, vkcube and eglgears all run correctly.
- **GPU clients, zero-copy, with explicit sync** (`src/comp_dmabuf.odin`,
  `src/render_dmabuf.odin`, `src/drm.odin`):
  - **Import.** A client's dma-buf is imported as a Vulkan image (`VK_EXT_image_drm_format_modifier`,
    `VK_EXT_external_memory_dma_buf`) and sampled directly, with no copy.
  - **Formats.** WC probes the GPU for every (format, modifier) pair it can import and
    publishes them as a sealed memfd format table, along with the render node clients should
    allocate on. WC knows 18 DRM formats (16 are importable on the development GPU): 8-bit, 10-bit (`AR30`…), half-float and 16-bit
    RGB, RGB565, and **YUV video** (`NV12`, `NV21`, `P010`, `YUV420`, `YVU420`), with
    modifiers that add planes (compression metadata), planes in separate dma-bufs, and
    y-inverted buffers. Video buffers go through a Vulkan Y′CbCr conversion pass into an
    RGB image when committed (`dmabuf_record_conversions`); 10-bit and float buffers are
    sampled directly and linearized in the shader.
  - **Hybrid laptops.** When WC renders on an NVIDIA GPU that is not the boot GPU, the
    apps it launches get `DRI_PRIME=1`, so Mesa OpenGL apps render on the other GPU and
    share linear buffers with WC instead of falling back to software rendering.
  - **Commits wait for their buffer, not frames for their clients** (`src/comp_state.odin`).
    A commit whose buffer is still being rendered waits in the surface's queue until its
    fence signals: an eventfd on the client's DRM timeline point (explicit sync, what NVIDIA
    needs), or the dma-buf's own sync_file (implicit sync). The event loop watches both. A
    slow GPU client therefore never stalls the desktop; its new picture simply appears when
    it is ready. Fences that have already signalled are detected at commit time, so the
    common case adds no latency.
  - **Release.** Every submit also signals an exportable semaphore. Its sync_file is attached
    to the client's release point when the buffer is replaced, so the client can reuse the
    buffer as soon as the GPU has finished reading it. `wl_buffer.release` is sent once the
    GPU timeline passes the last frame that could have sampled the buffer.
  - **Queue ownership.** Each frame, client images are acquired from the foreign queue family
    and given back afterwards.
  - The syncobjs go through **libdrm**; the dma-buf fence export is a direct ioctl (it is not a DRM call).

  `WC_EXPLICIT_SYNC=0` hides explicit sync, for testing the implicit path.
- **Own protocol scanner** (`tools/scanner`) in Odin. It turns protocol XML into interface
  tables, typed request vtables with a generated dispatcher per interface, and event
  senders. No C varargs or libffi are involved.
- **The booth** (the scene, `themes/booth/booth.odin`, `themes/booth/shaders/booth.slang`), all procedural and
  modelled from parts with a small kit (`src/core/model.odin`: bevelled boxes, lathes,
  rounded-rectangle lofts, tubes) with ambient occlusion baked into the vertices:
  - nine CRTs, each with its own size and aspect; a workspace's desktop is its TV's glass,
    so it has the tube's own shape and curve; docked, its centre is 1:1. Empty screens play an idle
    animation (synthwave sunset, scrolling code, neon city, colour bars, CCTV, radar, static,
    system bars, oscilloscope). Windows seen
    from afar get scanlines and a vignette that fade out as the camera settles;
  - rusted, rain-beaded steel lit by 16 line lights (neon tubes, caged lamps, the screens'
    own glow, signs) with GGX highlights, bevelled edges, rivets and seams;
  - CRTs with a lofted bezel, a chamfered screen recess, curved glass, a tapered back, a
    power button, LED and channel knob, and their controls (below); speakers (tolex
    cabinet, chrome corners, ribbed woofer surround, waveguide tweeter, two glowing
    bass-reflex ports);
    a radio (LCD clock, tuning scale, grille, handle, antenna); the BT LINK unit for
    Bluetooth headphones (below); tape decks with cassettes behind glass, piano keys and
    a level display each; a server rack; VU meters behind glass; a fan behind
    louvres; drawers with handles, trays and contents; caged lamps; neon in glass
    sleeves; pipes, AC units, crates and string lights in the alley;
  - **everything with a hand cursor is interactive** (hover shows a tooltip): monitor power
    (the CRT collapses to a dot, windows too) and channel knobs, the radio (power, eight
    stations, volume), both tape decks (play/pause, and the fast-forward key for the next
    track), all twelve drawers, the LIGHTS selector (four
    neon colour schemes), the RAIN switch, the fan, the lamps, a server reboot, the
    speakers, and a TV lying in the street. The SYS screen shows live CPU, RAM,
    temperature and network numbers. Scripts get `on_prop(name)` and `wc.prop(name)`;
  - **real music** (`themes/booth/audio.odin`, `themes/booth/music.odin`), generated live rather than played
    from recordings: a small synthesizer (polyBLEP saws and squares, supersaw pads, FM
    electric piano and bells, NES-style pulse and triangle, a state-variable filter with
    envelopes), synthesized drums, reverb, ping-pong delay, chorus, sidechain pump and tape
    wow/flutter, and a composer that writes each song from a seed (key, tempo, chord
    progressions with voice leading, basslines, call-and-answer melodies, drum patterns,
    intro/verse/build/chorus/breakdown/drop/outro). The radio has five styles (synthwave,
    lo-fi, chiptune, city pop, dark ambient) plus a static station, and tuning crackles.
    Deck A holds a synthwave and lo-fi mixtape; Deck B plays your files from `~/Music`
    (or `$WC_MUSIC`, decoded by `ffmpeg`) or else a chiptune/ambient tape, and the
    cassette labels name the track. One source plays at a time. It runs on SDL's audio
    thread through a soft limiter, and the measured output drives the VU meters (bass,
    treble), the AUDIO screen's analyzer and the speakers: the cone follows the bass and
    punches on kicks, the tweeter shivers, the ports glow. The radio starts on, quietly;
    `WC_AUDIO=0` turns sound off, and scripted runs are silent unless `WC_AUDIO=1`;
  - **the drawers are your app launcher** (`themes/booth/drawers.odin`, `src/apps.odin`). WC reads
    your installed apps' desktop entries, sorts them by category into the drawers
    (Favourites, Development, Internet, ...; the group is on each drawer's label), and
    finds their icons in your icon theme (SVG icons are rasterized once with
    `rsvg-convert` into `~/.cache/wc/icons`). Click a drawer, or press `MOD+D` from
    anywhere, and the camera looks down into it. Every app is a chunky physical tile
    with its icon on top, a Box3D body that drops into the tray. Click a tile to launch
    the app on the workspace you came from, or grab it and throw it: tiles smash into
    each other, and one flung into the street stays there until the drawer closes. The
    drawer view is also a keyboard launcher. `Left`/`Right` slide to the next drawer and
    `Up`/`Down` (or `Tab`) pick a tile. Typing fuzzy-searches every drawer by name,
    program and keywords, shown on a glowing VFD strip on the drawer's lip, and jumps to
    the best match. `Enter` launches, and `Backspace` and `Ctrl+U` edit. `Escape`,
    `MOD+D`, `MOD+0`, a right click or a click on the drawer front leaves;
  - a wet street with a planar reflection: the mirrored scene (low-poly stand-ins) is
    rendered at a third of the resolution and sampled by the street with ripple
    distortion and roughness blur; rain, haze, lightning, CJK neon signs, lit windows.
  - the overview leans gently towards the pointer.
- **Physics** (`themes/booth/physics.odin`, [docs](../WC-docs/architecture/physics.md)): the booth's
  crates, cans, bottles, a ball and a traffic cone are rigid bodies simulated by
  **Box3D** (Erin Catto's 3D Box2D, built from the sources Odin ships). In the overview you
  can grab them with the mouse and throw them, or click to knock them; `MOD+B` drops more
  into the street and `MOD+Shift+B` blows them about. The booth's own structure (every
  occluder box) is the static collision world.
- **Anti-aliasing**: 4x MSAA (`WC_MSAA=1|2|4|8`) with a tonemap-aware resolve, so bright
  neon edges are smooth too; FXAA on the finished 3D image for shader aliasing (rain,
  sparkle; `WC_AA=off` disables it); and a footprint filter for windows shrunk on distant
  CRTs. None of it touches client pixels.
- **The TV is the status bar** (booth; `src/frame.odin`, "the TV's controls" in
  `themes/booth/booth.odin`). Every CRT carries its workspace's state on its own frame, in a
  strip above the glass and a bar down its left side:
  - top: an engraved name plate (click: back to the booth), a row of nine marquee bulbs in
    chrome sockets, one per workspace (lit: you are here; glowing: it has windows; the
    filaments heat up fast and cool slowly; click one to change channel), and a red LED
    clock;
  - the top strip also has the window count;
  - a thin bar down the left side, like a vertical tab: the focused app's icon, then its
    window title written top to bottom on a vacuum-fluorescent display (long titles scroll
    through it a character at a time; script messages show here too); under it three
    jewel lamps for the layout (D, M, F: click one to pick it), the MODE knob (plain or
    CRT), the DOT knob (the CRT's pixel size) and the GLARE knob (how much the glass
    reflects, 0–100%: click +10%, scroll to fine-tune; new TVs start at 15%), each with its setting under it.
  Docked, the camera frames the top strip, the bar and the glass, aiming off-centre so the
  picture gets as much of the output as fits; the chin with the power and channel knobs
  stays below, out of view.
  From the overview every TV shows its own workspace's title, count and layout, and its
  controls work from there too. The TV also has an on-screen display: green text in the
  picture's corner for the channel, the mode and the pixel size.
- **Screens are textures on meshes** (`screens_prepare`, `scene_build_windows` in
  `src/tiling.odin`). Every workspace's desktop is drawn into a texture of its own, one
  texel per desktop pixel, in the shape of its TV's glass: its idle picture, its windows
  and the TV's on-screen display. Each TV shows its texture on a screen mesh that follows
  its glass (curved on a CRT, flat otherwise), lit and fogged and occluded like the rest
  of the scene, from any angle. The docked camera stands where one texel lands on exactly
  one output pixel (or a 2×2 or 3×3 block), and the pointer finds its desktop pixel by
  casting a ray onto the mesh (`screen_uv`). The screens are marked in the scene's alpha
  (`Blend.Screen`), so the post pass shows their pixels as the windows drew them, without
  tonemapping, grading or grain.
- **Switching workspaces.** From one TV to another, the camera pulls back off the current
  set until both are in view, swings across and pushes into the new one; switching again
  mid-flight carries the camera's speed into a new path, so tapping through workspaces is
  one smooth swoop (`scene_go_to`, `camera_update`). `WC_SWITCH=channel` changes the
  channel on the same set instead: the picture squeezes into a bright line, snow, then
  the new channel rolls in with `CH 03 FEED` on the display.
- **A real CRT** (`tube_fx` in `shaders/mesh.slang`, the screen mesh's material). Every
  desktop row is a sweep of the electron beam, a Gaussian spot that grows with
  brightness, with dark gaps between the lines; along a line neighbouring pixels blend a
  little; the light comes out through a slot mask of red, green and blue phosphor stripes
  one output pixel wide; light scatters in the glass (halation); the picture bows with
  the tube's curved glass (plain mode too, since the glass is curved either way), the
  corners are round, the edges fall off and the glass catches the booth's lights. The
  tube's detail fades out where a texel is smaller than a pixel, so it reads right from
  across the booth too. With DOT from 2 to 8 (`MOD+.` / `MOD+,`, or click, right-click or scroll the DOT knob;
  `WC_CRT_DOT` for new workspaces) a desktop pixel is that many output pixels square and apps are told the smaller
  size, so you get real fat pixels, each made of coloured phosphor dots.
- **The scene and the UI.** The 3D scene, screens included, renders in HDR (4x MSAA) and
  then gets bloom (a 6-level chain), ACES tonemapping with a grade, vignette and grain; the screens' pixels skip everything but the
  bloom they throw on their surroundings, so client pixels are never filtered. The 2D UI is
  drawn after post-processing: chips above the monitors in the overview, prop tooltips,
  toast and editor cards. Everything you see while docked is part of the TV itself.
- **Vulkan 1.3 renderer** on Odin's `vendor:vulkan` bindings. WC opens `libvulkan.so.1`
  itself and creates the window-system surface from the host window's native Wayland/X11
  handles, so SDL only provides a window and input. Dynamic rendering, synchronization2,
  reversed-Z with an infinite far plane. Deferred destruction is keyed on a **timeline semaphore**, so resources are freed
  only once the GPU is done with them. That holds even when a client is destroyed in
  the middle of a frame.
- **Workspaces are tiled by default** (`src/tiling.odin`). Windows are laid out over the
  workspace's desktop (its TV's glass), with Hyprland-style **dwindle** (a split tree: a new
  window splits the window under the pointer, along its longer side, on the side the pointer
  is on) or **master** (one big window on the left, a
  stack on the right) layouts, gaps, and tiles that slide into place. The desktop is mapped
  onto the workspace's screen in the scene, and the docked camera distance is chosen so that
  mapping lands on a whole number of output pixels (`dock_mpp`, `picture_rect`): flying in,
  the 3D picture lines up with the flat, pixel-exact one. Docked windows use nearest sampling.
- **Floating windows**: dialogs and fixed-size windows float by themselves, `MOD+V` floats
  any window, and the **floating layout** (the TV's LAYOUT knob, or `Alt+Space` in a session of its own, cycles dwindle → master → floating)
  floats a whole workspace, leaving every window where it was. New floating windows open
  at the size they choose, centred and cascaded; `MOD+drag` moves them, `MOD+right drag`
  resizes, apps can move/resize them from their own title bars, and clicking one raises it.
- **Focus follows the mouse** (without raising), like Hyprland's default; `WC_FOCUS=click`
  switches to click to focus.
- **Window frames and animations**: every window has rounded corners and a rounded frame:
  a flowing cyan-to-magenta neon border with a glow on the focused window, a dim hairline
  on the others, and a soft shadow (drawn flat when docked and on the CRT glass from afar).
  Frames are drawn beneath every window of their layer, so a glow never covers a neighbour.
  New windows grow and fade in; closed ones shrink and fade out while the remaining tiles
  slide into the space. A closing window keeps its last picture alive by reference-counting
  its textures (`texture_retain`), so the animation still has something to show after the
  client has destroyed its buffers.
- **CRT screens**: every TV starts in CRT mode (see "A real CRT" above). `MOD+Enter` or the MODE knob switches a workspace between plain and CRT.
- **Lua 5.4 scripting**:
  - Sandboxed: no io, os, load or require.
  - Memory-capped.
  - CPU-budgeted: a callback that runs into an infinite loop is disabled until reload
    instead of freezing the desktop.
  - Hot-reloaded: a broken edit keeps the old script running.
- **Editor**: select and drag monitors and save the layout to JSON
  (`~/.config/wc/layout-booth.json`).
- **NVIDIA-primary GPU selection** that follows `WC_DRM_DEVICES` / `AQ_DRM_DEVICES`, the same
  convention as Hyprland.

- **The radio plays real internet radio** where there is a station for its style: SomaFM
  (Vaporwaves, Fluid, Groove Salad, Underground 80s, Deep Space One) and Psybr Lo-Fi,
  decoded with `ffmpeg`. It only streams while the radio is what plays. It hisses while a
  station connects, and with no internet (or a dead stream) each station plays its own
  synthesized music instead. ARCADE 8BIT and STATIC are always local.
- **BT LINK: Bluetooth headphones** (`src/bluetooth.odin`, the unit between the radio and
  the tape decks). Its fluorescent display shows a headphone set and what it is doing;
  SELECT steps through your sets, LINK connects or disconnects the one shown (pairing and
  trusting a new set first; put it in pairing mode), and SCAN searches for 12 s. Blue LEDs
  show the link and the search, and a neon headphones sign lights while a set is
  connected. PipeWire then plays everything through it, the booth's music included.
  Click the unit to zoom in on it (its controls work once you are there); click its body
  or right-click to go back. It
  drives BlueZ through `bluetoothctl` on a worker thread, so a slow connect never stalls
  a frame. `WC_BLUETOOTH=0` turns it off.

## Build and run

Requirements (Arch): `odin`, `vulkan-icd-loader` + a driver, `libdrm`, `libinput`, `seatd` (libseat), Slang's `slangc` (from the
[Slang releases](https://github.com/shader-slang/slang/releases); the build looks on `PATH`, then in
`~/.local/opt/slang/bin`, or set `SLANGC`), `wayland` (only for `wayland.xml`; nothing links it),
`wayland-protocols`, `libxkbcommon`, `sdl3`. Optional: `vulkan-validation-layers`.

The build is an Odin program, [build_wc.odin](build_wc.odin): no shell scripts, no make.

```sh
odin run build_wc.odin -file               # debug build (validation layers on if installed)
odin run build_wc.odin -file -- release    # optimized
odin run build_wc.odin -file -- asan       # AddressSanitizer
odin run build_wc.odin -file -- test       # unit tests
odin run build_wc.odin -file -- theme      # only the theme library: a running WC swaps it in

./build/wc                         # runs as a window inside your compositor
./build/wc --exec foot --exec "firefox --new-instance"
WAYLAND_DISPLAY=wayland-0 foot     # or connect clients yourself (the socket is printed)
```

### Working on the theme, live

The booth (everything that makes WC look like a neon terminal booth: the models, props,
TVs, radio, gun, physics props, their shader and script) is a **theme**: its own package in
`themes/booth/`, built as a shared library, `build/themes/booth.so`. WC loads it at
startup and watches it: edit anything in `themes/booth/`, run
`odin run build_wc.odin -file -- theme`, and the running WC swaps the new booth in within a
second, keeping your windows, workspaces and camera. (Theme state, such as the radio station
or the lights, starts fresh. Shader changes still need a full build.)

From a desktop, WC runs **nested** (as an SDL3/Vulkan window inside Hyprland or another
compositor), so a crash only closes a window.

### Running from a text console (DRM/KMS)

Started where there is no compositor (no `WAYLAND_DISPLAY` or `DISPLAY`), or with `--drm`,
WC drives the hardware itself, with the standard libraries every Wayland compositor uses:

- **The seat** (`src/session.odin`, **libseat**): it talks to systemd-logind or seatd,
  opens the GPU and the input devices for us, makes us DRM master, and disables our seat
  when you switch VTs (we stop touching the hardware and acknowledge) and enables it when
  you come back.
- **The display** (`src/kms.odin`, **libdrm**), set up in four steps:
  1. WC picks the first connected monitor, at its preferred resolution and the fastest
     refresh rate available there.
  2. It renders into three Vulkan images, laid out in a format (DRM modifier, from the
     plane's `IN_FORMATS`) that both the GPU and the display engine understand.
  3. Those images are shared with the display as dma-bufs and become KMS framebuffers.
  4. Each frame is an atomic page flip whose fence is the GPU's "rendering done" sync_file,
     so the display, not the CPU, waits for the GPU. The flip event is our vsync.
- **Input** (`src/input_drm.odin`, **libinput** + libudev): keyboards, mice and touchpads
  with libinput's pointer acceleration, tap to click, two-finger scrolling,
  disable-while-typing and hotplug. Its events become the same SDL events nested mode
  gets, so every keybind works the same.
- **The cursor** (`src/xcursor.odin`): read from your XCursor theme and drawn with the frame.

```sh
# on a VT (Ctrl+Alt+F2, log in; your desktop keeps running on its own VT):
~/Projects/WC/tools/tty.sh        # quits by itself after 120 s; `tools/tty.sh 0` for no limit
./build/wc --drm                  # or directly
```

| Keys on a VT | |
|---|---|
| `Ctrl+Alt+F1…F12` | switch VT (WC pauses and resumes) |
| `MOD+M` | quit (so does `MOD+Shift+Escape`) |

| Setting | |
|---|---|
| `WC_DRM_CONNECTOR=HDMI-A-1` | pin one monitor instead of following what is plugged in (the log lists them) |
| `WC_DRM_MODE=2560x1440@60` | which mode |
| `WC_DRM_DEVICES=/dev/dri/intel` | render and display on another GPU (on a hybrid laptop, the one the screen is wired to) |
| `WC_POINTER_SPEED=0` | libinput pointer speed, -1 (slow) to 1 (fast) |
| `WC_TAP=0` | turn off tap to click |
| `WC_NATURAL_SCROLL=1` | natural scrolling |
| `WC_DRM_LINEAR=1` | force linear scanout buffers |
| `WC_DRM_NO_FENCE=1` | wait for frames on the CPU instead of using the display's fence |
| `WC_DRM_DRYRUN=1` | render into the scanout buffers without ever showing them (tests, without DRM master) |
| `WC_DRM_COPY=link\|cpu` | force a cross-GPU copy path (testing) |

One monitor at a time, following the cables: an external monitor wins whenever one is
connected and the laptop panel is switched off; unplug it and the picture moves back to the
panel (the kernel's hotplug events arrive through udev). The monitor may be on either GPU of
a hybrid laptop. On the GPU WC renders with, its images are scanned out directly; on the
other one, each frame is copied there: into a linear buffer in system memory that the
display GPU reads (one GPU copy), or, if its driver will not take that, by the CPU into a
dumb buffer (a few ms a frame). `--at T output:eDP-1` simulates a hotplug for testing.

### Screen and window recording (OBS, streaming) and screenshots

WC speaks `wlr-screencopy` and `ext-image-copy-capture` (with `ext-foreign-toplevel-list`, the
list of windows), so `grim` and `wf-recorder` work inside it directly; `grim -T <identifier>`
captures one window. OBS, browsers and calls (Discord, Meet) go through the desktop portal:
install `xdg-desktop-portal-wlr` (0.8 or newer for windows). The package routes a WC session's
capture requests to it (`wc-portals.conf`). An app that shares screens only gets WC's one output
without a question; one that can share windows too gets a menu of the booth and each window
(`weaver-share-picker`, with `fuzzel`, or wofi, rofi, bemenu, wmenu).

In OBS, add **Screen Capture (PipeWire)** for the whole booth or **Window Capture (PipeWire)**
for one window (not Video Capture Device: that lists cameras); streaming from OBS works the
same. A captured window is drawn again for the recorder alone and flat, at its own size, so
it looks like the app does, not like the booth's CRT, and keeps updating at full rate even
while its screen is out of view. Frames are copied off the GPU a frame or two late, never
stalling the compositor, and the recorder gets every frame WC draws.

### Installing it as a login session (Arch)

```sh
cd packaging/arch && makepkg -si    # release build, packaged and installed
sudo pacman -R weaver        # removes it again
```

(The PKGBUILD lives in `packaging/arch/`, not the project root: makepkg uses `./src` as its
scratch directory, which at the root is WC's source code.)

The package (`weaver`) installs `weaver` (the compositor; not `wc`, which is coreutils' word
count), `weaver-session`, the default script in `/usr/share/weaver/desktop.lua`, and
`/usr/share/wayland-sessions/weaver.desktop`, so display managers list **Weaver Compositor**
as a session. In tuigreet press **F3** at the login prompt and pick it (add `--remember-session` to
tuigreet's command in `/etc/greetd/config.toml` to keep it selected). `weaver-session` logs to
`~/.cache/wc/session.log` and points the systemd/D-Bus activation environment at WC while
it runs. Quitting WC (`MOD+M`) ends the session and returns to the greeter.
Slang's `slangc` is not in the Arch repos; the build finds it on `PATH`, in
`~/.local/opt/slang`, or through `SLANGC`.

## Controls

`MOD` is Super when WC is its own session (on a VT or from the login screen), like Hyprland, and Alt when it runs nested inside Hyprland, which keeps Super for itself. Change it with `WC_MOD=super|ctrl|alt`.
The keyboard layout comes from `WC_XKB_LAYOUT`, `WC_XKB_VARIANT`, `WC_XKB_MODEL` and
`WC_XKB_OPTIONS` (for example `WC_XKB_LAYOUT=us,de WC_XKB_OPTIONS=grp:alt_shift_toggle`).
When WC is docked and idle for a second it drops to 30 fps, enough for the booth's rain
and neon; `WC_IDLE_FPS=N` changes this and `WC_IDLE_FPS=0` renders only on change (input,
a client update, or the clock). `WC_FOCUS=click` turns off focus-follows-mouse,
Key repeat matches your Hyprland settings (250 ms, then 35 a second); change it with
`WC_REPEAT_DELAY` and `WC_REPEAT_RATE`. `WC_FULLSCREEN=1` makes the nested window cover the host's output, and `WC_FPS=1` logs
the frame rate.

| Keys | Action |
|---|---|
| `MOD+Q` | launch a terminal (`$WC_TERMINAL`, default foot) |
| `MOD+1…9` | go to workspace |
| `MOD+Alt+1…9` | send the focused window to that workspace (`MOD+Shift+1…9` when MOD is Alt): it slides off its screen towards that TV, the camera switches there, and it slides onto the new screen |
| `MOD+H/J/K/L` or arrows | focus the window in that direction |
| `MOD+Shift+H/J/K/L` or arrows | swap with the window in that direction |
| `Alt+Space` | as its own session: cycle the layout (dwindle, master, floating); nested in an SDL window: the drawer launcher |
| `MOD+[` / `MOD+]` | shrink / grow the master (first split) |
| `MOD+Shift+Enter` | make the focused window the master |
| `MOD+F` / `MOD+Shift+F` | fullscreen / maximize |
| `MOD+V` | toggle floating (dialogs, fixed-size windows and password prompts float by themselves, centred; a prompt keeps the keyboard until it closes) |
| `MOD+left drag` / `MOD+right drag` on a window | move (drop on a tile to swap) / resize |
| `Super+Space` (or `MOD+D`; nested, `Alt+Space`) | the drawer launcher (apps you install while WC runs show up in it within two seconds) |
| click a window | focus it |
| `MOD+0` / `MOD+\`` | overview |
| `MOD+Tab` / `MOD+Shift+Tab` | next / previous workspace |
| `MOD+C` | close the focused window |
| `MOD+Enter` | the MODE knob: plain or CRT (the tube degausses as it switches: the picture wobbles and swirls with colour, the scanlines fade in or out) |
| `MOD+.` / `MOD+,` | the DOT knob: CRT pixel size up / down, 1× to 8× (or click, right-click or scroll the knob) |
| click the TV's frame (docked) | bulbs: change channel; plate: back to the booth; lamps: layout; knobs: MODE / DOT |
| `MOD+N` / `MOD+Shift+R` | (default script) neon colours / rain |
| `MOD+right drag` (empty space), `MOD+wheel`, `MOD+R` | orbit, zoom, reset the view |
| `MOD+E` | file manager (`$WC_FILES`, default thunar) |
| `MOD+W` | code editor (`$WC_CODE`, default `code`, Code - OSS) |
| `MOD+Shift+E` | booth layout editor: click and drag monitors, Shift+drag for depth, right drag orbits |
| `MOD+B` / `MOD+Shift+B` | drop an object into the street / kick everything about (booth) |
| left drag on an object (overview) | grab it; release to throw; a click knocks it |
| `MOD+G` (or click the pistol on the counter) | pick up / put down the pistol. In hand it aims like a first-person shooter: the mouse turns the view, a crosshair stays in the middle, click to fire (a tracer streaks out, the slide cycles, the casing bounces, the shot rings round the booth). A TV you hit gets a bullet hole in its glass (photo-real, with the picture showing through; it stays 30 s). Right-click or Esc puts it down and the view eases back; `MOD+Shift+G` replaces the glass |
| `MOD+S` | save the editor layout (`~/.config/wc/layout-booth.json`) |
| `Print` (or `MOD+P`) | screenshot of the whole screen |
| `MOD+Shift+P` | frame-rate overlay: FPS, frame time, the GPU's time per frame, and a graph of recent frames against the 144 Hz and 60 Hz budgets |
| `MOD+Shift+S` | freeze the screen, then drag a region to capture (a click takes all of it, Esc cancels) |
| `MOD+Shift+Alt+S` or `Shift+Print` | drag a region of the live screen |
| `MOD+M`, `MOD+Shift+Escape`, or `weaver --quit` in a terminal | quit (as a login session: log out, back to the login screen) |
| click a monitor | fly to that workspace (click the radio to toggle 12/24 h) |

Screenshots use the same keys as Caelestia on Hyprland. They are saved in
`~/Pictures/Screenshots` (or `WC_SCREENSHOT_DIR` / `CAELESTIA_SCREENSHOTS_DIR`) and copied
to the clipboard as `image/png`. WC takes them from its own renderer, so it doesn't need
grim or a screen-capture protocol.

## Scripting

The script is `themes/booth/desktop.lua`, `~/.config/wc/desktop.lua`, or whatever `$WC_SCRIPT`
points to. Save the file and the change applies within half a second.

```lua
function on_click(id)                         -- return true to override the default
  if id == wc.clock_hotspot() then wc.clock_format("%I:%M %p"); wc.pulse(id); return true end
end
function on_window_open(app_id, title)        -- choose a workspace, and whether it floats
  if app_id:find("firefox") then return 2 end
  if app_id == "pavucontrol" then return nil, true end
end
wc.bind("MOD+SHIFT+N", function() wc.spawn("thunar") end)
wc.layout("floating", 5)                      -- workspace 5 floats everything
```

The full API is listed at the top of [themes/booth/desktop.lua](themes/booth/desktop.lua).

## Architecture

**Prefer pictures to text?** [WC-docs/site/index.html](../WC-docs/site/index.html) is an interactive version of both
the course and the architecture docs (step-through diagrams, simulations, quizzes). Open it in
a browser straight from disk: `xdg-open ../WC-docs/site/index.html` (or http://localhost:8137/site/index.html).

**New to systems programming? Start with [WC-docs/learn/](../WC-docs/learn/README.md)**, a course
("Systems from zero") on how the kernel, processes, memory, file descriptors, sockets,
epoll, devices and the GPU work, taught through WC with exercises you run yourself.

**The detailed architecture documentation is in [WC-docs/architecture/](../WC-docs/architecture/README.md):**
an overview with diagrams that links to one document per layer (the Wayland server
library, the protocols, GPU buffers and sync, the renderer, the scene and tiling,
scripting and UI, testing), primers on Odin and on the Linux systems concepts WC uses,
end-to-end walkthroughs, and a glossary. The summary below is the short version.

```
SDL3 window ─▶ input ──▶ scene raycast ──▶ Window handle + window pixel ──▶ seat (wl_pointer / wl_keyboard)
                                                                     ▲
clients ─▶ packages/wl (own server) ─▶ compositor (surfaces, xdg, seat) ────┘  Window events (Created/Mapped/...)
                                  │ shmem commit: copy → staging
                                  ▼
             renderer (Vulkan) ◀── scene (booth, screens, camera) ◀── Lua script / editor
```

The repository:

| Folder | What |
|---|---|
| `src/` | the shell (package `wc`): the main loop, scene and camera, tiling, the docked TV frame, UI overlays, Lua scripting, apps, Bluetooth, the theme link |
| `src/wayland/` | the compositor: clients, surfaces, windows, the seat, buffers, every protocol |
| `src/render/` | the Vulkan renderer and its display output (KMS, hotplug, the copy across GPUs) |
| `src/platform/` | the seat (libseat), libinput, DRM syncobjs |
| `src/base/` | process-wide state: the input state, the backend, the clock, child processes |
| `src/core/` | what WC and its themes share: maths, mesh builders, render and scene types, the theme interface (`theme.odin`) |
| `themes/booth/` | the booth theme (package `booth`), built as `build/themes/booth.so` and reloaded while WC runs |
| `packages/wl/` | WC's own Wayland server library and the generated protocol code |
| `packages/bindings/` | bindings to C libraries: libdrm, libinput, libseat, xkbcommon, Box3D |
| `shaders/` | the Slang shaders (the booth's materials are `themes/booth/shaders/booth.slang`) |
| `../WC-docs/` | the documentation and courses (a sibling folder) |

Each folder is an Odin package, and each imports only the ones below it (shell → wayland →
render → platform → base → core). Where a lower layer needs something from above (the
compositor asking where a window is shown, libinput handing over an event, the renderer
recording a frame for the screen recorder), the upper layer fills in that package's `hooks`
at startup (`main.odin`), so the compiler keeps the layering honest.

**WC and the theme** never import each other's code. WC hands the theme a `Host_API` (the
scene, the fonts, and the services it may call: textures, meshes, the camera, the OSD,
apps, Bluetooth...), and the theme hands back a `Theme_API` (its entry points: init, update,
draw, paint a screen, props, the gun, the drawers, the TVs' shape). Each side keeps procedure
variables named like the other side's procedures (`themes/booth/host.odin`,
`src/theme_link.odin`), so calls read as ordinary calls; and since the theme is reached only
through these tables, WC can load a new build of it while running.

- `packages/wl/`: the Wayland server library. `server.odin` holds the display, clients, the
  wire format, resources and globals. `loop.odin` is the epoll loop and `shmem.odin` is
  `wl_shm`. Generated protocol code is in `gen_*.odin`.
- `src/drm.odin`: DRM syncobjs (libdrm) and the dma-buf fence ioctl. `src/render_dmabuf.odin`: dma-buf
  import, foreign-queue barriers, sync_file semaphores.
- `src/comp_state.odin`: double-buffered surface state: pending, then cached (synchronized
  subsurfaces), then queued (waiting for a fence), then applied.
- `src/comp*.odin`: the compositor. Every protocol object is freed in its destroy handler,
  and each cross-link is cleared from both sides, because clients die at any moment.
- `src/scene.odin`: the engine side. It only sees generational `Window` handles, never
  `wl_resource`s.
- `src/render*.odin`: Vulkan renderer. `shaders/`: **Slang** modules compiled to SPIR-V by
  `slangc`: `common` (frame/push-constant parameters, effect ids, tonemap), `noise`,
  `fragment` (the bound texture and the current fragment's inputs), `booth` (the booth's
  materials), `mesh` (one vertex and one fragment entry point: the uber-shader for every
  scene material, window and UI element), `fullscreen`, `bloom`, `post`. Matrices are
  column-major (`-matrix-layout-column-major`), so `mul(M, v)` matches Odin's layout.
- `src/script.odin`, `src/editor.odin`: Lua VM and API; editor and layout persistence.

## Testing

- `odin run build_wc.odin -file -- test`: unit tests (1:1 focus maths, positioner placement and constraint
  adjustment, tiling, regions, ray tests, noise continuity).
- `tools/wltest/`: protocol tests that use a small Wayland client written directly on the
  wire format (Python, stdlib only), so exact request sequences can be replayed.
  `test_subsurface.py` checks synchronized and desynchronized subsurfaces, nesting,
  "effectively synchronized" children, and destroying a surface that still holds cached
  state. It uses frame callbacks, which fire only once a commit has really been applied:
  `./build/wc --exec 'python3 tools/wltest/test_subsurface.py /tmp/result' --exit-after 8`.
  `test_robustness.py` replays hostile and unusual request sequences (destroyed objects
  as arguments, fd hoarding, malformed messages, more than 28 fds in flight, subsurface
  and popup cycles, bad configure serials, constraint adjustment, layer-shell popups).
  `test_dmabuf.py` builds dma-bufs from memfds with `/dev/udmabuf` and shows one window per
  format (RGB, 10-bit, half-float, NV12/NV21/P010/YUV420/YVU420, split planes,
  y-inverted). `test_dnd.py` drags text between two clients with the scripted pointer
  (`down:`, `move:`, `up:`).
- `tools/chaos.sh`: an AddressSanitizer build under Vulkan validation (sync checks on) runs
  every protocol test plus foot, vkcube and eglgears, while clients are launched and
  SIGKILLed mid-frame and the clipboard is hammered. It reports test results, validation
  messages and leaks in WC's code (`tools/lsan.supp` hides D-Bus and GPU driver leaks).
  Last run: 45/45 protocol checks, 0 validation messages, no leaks.
- `--at SEC ACTION` drives the compositor deterministically for automated checks and demos
  (add `--scripted-input` so a real mouse resting over the window cannot interfere):
  `shot:PATH`, `ws:N`, `overview`, `type:TEXT`, `click:X,Y`, `edit`, `drag:…`, `save`,
  `exec:CMD`, `prop:NAME` (operate a booth prop), `key:[shift+]NAME` (run a keybind),
  `wdrag:X0,Y0,X1,Y1[,r]` (MOD+drag a window), `cam:EX,EY,EZ,TX,TY,TZ` (place the camera
  to inspect a model), `fire:X,Y` (shoot the pistol through output pixel X,Y), `look:DX,DY`
  (turn the pistol's aim as if the mouse moved). `type:` understands `\n`, `\t`, `\e` (Escape) and `\\`.
  For example: `./build/wc --exec foot --at 4 'type:ls\n' --at 6 shot:/tmp/a.png --exit-after 7`.
- Chaos test: launch dozens of clients (terminals, fuzzel, wl-copy/wl-paste) and
  SIGKILL them mid-frame, under ASan/LeakSanitizer and Vulkan validation with sync
  validation. This found and fixed a real GPU use-after-free. With the own server it now
  runs clean: there are no WC leaks (the only leaks reported are in libdbus and the GPU
  driver) and no validation errors.

## Development hardware

Arch Linux (kernel 7.2), Hyprland 0.57 (host), NVIDIA RTX 2060 Mobile (driver 615, the
render GPU) + Intel UHD 630, Odin dev-2026-10. Runs at the 144 Hz display refresh in a
debug build.

## Known limitations

- The DRM/KMS backend drives one monitor at a time (no extended desktop across two), and
  has no hardware cursor plane yet. There is no Xwayland, so X11-only programs (Steam) do not run yet.
- Video buffers are converted assuming BT.601 (below 720 lines) or BT.709, limited range,
  because WC does not implement the color-representation protocol. The conversion runs
  once per committed frame, which costs one extra GPU copy for video.
- Validation layers 1.4.363 crash on disjoint DRM-modifier images (their bug: they index
  `VK_IMAGE_ASPECT_MEMORY_PLANE_i_BIT_EXT` into a 3-entry table), so the split-plane
  dma-buf case is tested without them (`NO_SPLIT=1` skips it under validation).
- One output: multi-monitor and session lock are on the roadmap (PLAN.md).
