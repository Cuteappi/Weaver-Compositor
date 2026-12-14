# Weaver Compositor (WC)

A Wayland compositor written in Odin and Vulkan where the desktop is a 3D scene. The
default scene is a terminal booth in a rainy neon alley, and every CRT in the booth is a
workspace. Choosing one flies the camera up to its glass, which then works as a normal
tiling desktop.

![Booth overview](assets/screenshots/booth-overview.png)

| Tiled workspace | CRT workspace |
|---|---|
| ![tiling](assets/screenshots/booth-tiling.png) | ![crt](assets/screenshots/booth-crt-workspace.png) |

## Features

- Its own Wayland server library and protocol scanner, with no libwayland or wlroots
- xdg-shell, layer-shell, clipboard and drag and drop, and zero-copy dma-buf clients with explicit sync
- Dwindle, master and floating layouts, with focus that follows the mouse
- A CRT shader with phosphor stripes, scanlines and curved glass
- Props you can use, such as a radio that plays generated music and drawers that work as the app launcher
- Box3D physics for objects in the street
- Desktop behaviour scripted in sandboxed Lua that reloads when you save it
- Runs nested in another compositor or on its own from a VT (DRM/KMS)
- Screen and window capture for OBS, grim and browsers

## Install

WC supports Arch Linux only for now. It has not been tested on other distributions, and
the only package is the Arch one.

Install the dependencies with pacman:

```sh
sudo pacman -S odin vulkan-icd-loader libdrm libinput seatd libxkbcommon lua sdl3 wayland wayland-protocols
```

Slang's `slangc` is not in the Arch repos. Get it from the
[Slang releases](https://github.com/shader-slang/slang/releases) and put it on your `PATH`.

To install WC as a login session, build the package and install it:

```sh
cd packaging/arch && makepkg -si
```

Then pick **Weaver Compositor** in your display manager's session list.

To build and run it without installing:

```sh
odin run build_wc.odin -file               # debug build
odin run build_wc.odin -file -- release    # optimized build
./build/wc                                 # run as a window in your compositor
./build/wc --drm                           # run from a text console
```

## Keys

`MOD` is Super when WC is the session and Alt when it runs nested.

| Keys | Action |
|---|---|
| `MOD+Q` | terminal |
| `MOD+D` | app launcher |
| `MOD+1…9` | go to a workspace |
| `MOD+0` | overview |
| `MOD+H/J/K/L` | move focus |
| `MOD+V` | toggle floating |
| `MOD+C` | close window |
| `MOD+M` | quit |

The script API is listed at the top of [themes/booth/desktop.lua](themes/booth/desktop.lua).
