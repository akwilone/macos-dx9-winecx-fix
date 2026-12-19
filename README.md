# macos-dx9-winecx-fix

Per-prefix fix for 32-bit DirectX 9 crashes, ~11 FPS slow-motion, and `win32u.so!lock_display_devices` deadlocks on Apple Silicon macOS (Bridgeplay, CrossOver, and WineCX 11.x).

---

## Why this exists

I wanted to play MELTY BLOOD: TYPE LUMINA on my Apple M4 MacBook Air through [Bridgeplay](https://github.com/raymondchins/Bridgeplay) (`WineCX 11.17`). Instead, I ran into three stacked problems, one after another:

1. **Game crashed right after the developer logos** with Wine page faults (`0043FA17` / `0042D53E`) or hung on a black screen no matter whether I switched the backend between D3DMetal, DXVK, or WineD3D
2. **Once it actually launched, the whole game ran in slow motion** (~11–12 FPS, about 20% of normal speed, with ~192% CPU usage and heavy input delay)
3. **When I tried DirectX 9 onto DXVK via MetalVulkan**, the game either ignored the driver or froze solid after a few seconds on frame 0 in fullscreen, or 10–60 seconds into a session in borderless mode

After profiling the game, tracing Wine's debug channels, and digging into `win32u.so`, I got all three sorted out. *MELTY BLOOD: TYPE LUMINA* went from an unplayable **11 FPS at 192% CPU** to a locked **60.0 FPS at ~34–38% CPU** (`1.4–2.7 ms` GPU frame time, fullscreen working, zero freezes).

While looking up the errors along the way, I kept running into threads from people hitting the exact same problem, and it quickly became clear that none of the underlying bugs were specific to MBTL. They affect a whole class of **32-bit (x86 / WoW64) DirectX 9 games** running on Apple Silicon under WineCX 11.x (Bridgeplay, CrossOver, and similar wrappers). So instead of leaving this as a one-off tweak in my own prefix, I generalized it into a small per-prefix installer and C shim that you can drop onto MBTL or any architecturally similar 32-bit DX9 title without touching your shared Bridgeplay/CrossOver engine or game files.

---

## Does this match your problem?

This fix is meant for 32-bit DirectX 9 (`d3d9.dll`) Windows games on Apple Silicon macOS when you see any of the following:

- **10–15 FPS / slow-motion menus and gameplay / ~180–200% CPU** under `wined3d` OpenGL (profiling shows `opengl32.so!wow64_ext_glMapBufferRange` → `mach_vm_remap`)
- **`Skipping: Device does not support required feature 'geometryShader'`** or **`warn: DXVK: No adapters found`** when trying DXVK on stock CrossOver/Bridgeplay `libMoltenVK.dylib` (`1.4.2`)
- **MetalVulkan loads, yet Wine still falls back to stock MoltenVK `1.4.2`** (154 extensions instead of 235) under Bridgeplay
- **Random or immediate fullscreen freezes** alongside `warn: Failed to open D3DKMT adapter`, with `dxvk-submit` (`win32u_vkQueuePresentKHR`) or the main thread stuck forever in `win32u.so!lock_display_devices` (triggered by `_os_once_gate_recursive_abort`)
- **Post-logo page faults / black screen** in games that compile FX shaders through `D3DXCreateEffect` (for MBTL: `Unhandled page fault on read access to 00000004 at address 0043FA17` or `00000000 at address 0042D53E`)

---

## Installation

### Prerequisites

- macOS on Apple Silicon (M1 / M2 / M3 / M4)
- [Bridgeplay](https://github.com/raymondchins/Bridgeplay) (tested on `WineCX 11.17`), CrossOver, or another WineCX 11.x runner
- Launch the game **at least once** via Steam so its Wine prefix (`compatdata/<APPID>/pfx`) exists
- Apple Command Line Tools (`clang` / `codesign`) and `zstd`:

```bash
xcode-select --install
brew install zstd
```

### Quick start: *MELTY BLOOD: TYPE LUMINA* (Steam AppID `1372280`)

1. Clone this repository and run the installer:
   ```bash
   git clone https://github.com/akwilone/macos-dx9-winecx-fix.git
   cd macos-dx9-winecx-fix
   chmod +x install.sh
   ./install.sh --appid 1372280
   ```

2. Open **Steam → right-click MELTY BLOOD: TYPE LUMINA → Properties → General → Launch Options** and set:
   ```text
   CX_ACTIVE_GRAPHICS_BACKEND=wined3d %command%
   ```
   *(Required in Bridgeplay, see [Why `CX_ACTIVE_GRAPHICS_BACKEND=wined3d` is needed](#2-moving-32-bit-d3d9-off-wined3d-opengl-onto-metalvulkan-dxvk) below)*

3. *(Optional, recommended)* In the same Steam Properties window, turn off **Enable the Steam Overlay while in-game**, and make sure macOS **Low Power Mode** is off while playing (*System Settings → Battery*)

4. Start the game normally from Steam

### Using this for other 32-bit DirectX 9 games

First, check that your game's `.exe` is 32-bit DirectX 9 (and see if it imports a specific `d3dx9_XX.dll`):

```bash
file "/path/to/Game.exe"
# Expected: PE32 executable (GUI) Intel 80386

strings "/path/to/Game.exe" | grep -iE '^d3d(9|x9_[0-9]+)\.dll$' | sort -u
```

Then run `install.sh` with that game's Steam AppID:

```bash
# Generic 32-bit DX9 game:
./install.sh --appid <STEAM_APPID>

# If the game imports d3dx9_42.dll / d3dx9_43.dll and crashes after logos:
./install.sh --appid <STEAM_APPID> --d3dx9 43
```

Add `CX_ACTIVE_GRAPHICS_BACKEND=wined3d %command%` to that game's Steam Launch Options and launch it.

For **CrossOver or custom WineCX prefixes** (non-Bridgeplay), pass the prefix and your `WINEDLLPATH` directory explicitly:

```bash
./install.sh \
  --prefix "/path/to/your/bottle_or_prefix" \
  --dllpath-dir "/path/to/your/winedllpath_dir" \
  --d3dx9 42
```

Then make sure the bottle/runner sets `WINEDLLPATH="<dllpath-dir>:..."`, `WINEDLLOVERRIDES="d3d9=n,b"` (plus `d3dx9_XX=n,b;d3dcompiler_XX=n,b` if used), and `CX_ACTIVE_GRAPHICS_BACKEND=wined3d`.

### Uninstalling

Everything is isolated inside the single game prefix and backed up before any file is replaced. To revert cleanly:

```bash
./install.sh --appid 1372280 --uninstall
```

This puts Wine's original `syswow64/d3d9.dll` back, removes all staged MetalVulkan/shim files and shader caches, and restores (or removes) the Bridgeplay `.conf` file. Remember to also clear `CX_ACTIVE_GRAPHICS_BACKEND=wined3d` from Steam Launch Options.

---

## Benchmarks & Tested Games

Measured on an **Apple M4 MacBook Air 13"** (fanless, 2560×1664 @ 60 Hz, macOS 27.3, Bridgeplay `WineCX 11.17`) running *MELTY BLOOD: TYPE LUMINA* in fullscreen (`Windowed=0`):

| Setup | FPS | Frame Interval | GPU Time | Present Latency | Shader Compile (MSL) | CPU (`MBTL.exe`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| Stock `wined3d` (OpenGL 4.1) | 11.1–12.2 | ~85 ms | — | — | — | ~192% |
| MetalVulkan v13.0 + shim (default DXVK) | 60.0 | 16.63–16.65 ms | 1.3–3.0 ms | 34.7–42.7 ms | 122 ms avg (459 ms peak) | ~52% |
| **MetalVulkan v13.0 + shim + tuned `.conf`** | **60.0** | **16.63–16.70 ms** | **1.4–2.7 ms** | **25.3–28.1 ms** | **~1.8 ms (0.08 ms cached)** | **~34–38%** |

### Tested Games

Tested on Apple M4 MacBook Air (`WineCX 11.17` / Bridgeplay). If you try this on another 32-bit DirectX 9 title, PRs and issues adding results to this table are very welcome.

| Game | AppID | Flags | Hardware & Runner | Result |
| :--- | :---: | :--- | :--- | :--- |
| *MELTY BLOOD: TYPE LUMINA* | `1372280` | `--appid 1372280` (`d3dx9_42`) | Apple M4 MacBook Air, Bridgeplay `WineCX 11.17` | Locked 60.0 FPS, ~34–38% CPU, fullscreen & menus smooth, zero freezes |

---

## How it works (and why it's built this way)

One design rule from the start: **do not touch shared Bridgeplay/CrossOver app bundles, do not touch Steam game files, and do not redistribute third-party binaries**. This repo contains only the installer script, bridge configs, and the 50-line C shim. At install time, `install.sh` fetches the official [`metalsharp/MetalVulkan`](https://github.com/metalsharp/MetalVulkan/releases) packages directly from GitHub and verifies their official `SHA256SUMS`.

Under the hood four pieces work together:

### 1. Fixing the post-logo `D3DXCreateEffect` crash
Steam's DirectX June 2010 redistributable already drops Microsoft's native `d3dx9_42.dll` and `d3dcompiler_42.dll` into `drive_c/windows/syswow64/`, but without an override Wine loads its builtins. Wine's builtin `d3dx9_42.dll` fails to compile certain FX shaders in `D3DXCreateEffect`, leaving NULL pointers that crash `MBTL.exe` at `0043FA17` / `0042D53E`. Setting `DLLOVERRIDES=d3dx9_42=n,b;d3dcompiler_42=n,b` fixes the crash immediately (the same pattern applies to any 32-bit DX9 game using `d3dx9_43`, etc.)

### 2. Moving 32-bit D3D9 off `wined3d` OpenGL onto MetalVulkan DXVK
Switching Bridgeplay between D3DMetal, DXMT, and DXVK only changes D3D10/11/12/DXGI. 32-bit D3D9 still falls back to `wined3d` over Apple's deprecated OpenGL 4.1. In a 32-bit WoW64 process, dynamic vertex/index buffer updates hit `opengl32.so!wow64_ext_glMapBufferRange` → `mach_vm_remap`, tanking performance to ~11 FPS and pegging CPU at ~192%.

Modern DXVK fixes this completely, but stock MoltenVK `1.4.2` bundled in WineCX doesn't expose `geometryShader`. [MetalVulkan](https://github.com/metalsharp/MetalVulkan) ships MoltenVK `1.4.3+` (235 Vulkan extensions, Metal 4, `geometryShader`) plus a DXVK `d3d9.dll` that loads `metalvulkan.dll` / `metalvulkan.so` before Vulkan initializes.

To keep this strictly **per-prefix**, `install.sh` stages `metalvulkan.dll`, `metalvulkan.so`, and MoltenVK inside `drive_c/Program Files (x86)/Steam/{i386-windows,x86_64-windows,x86_64-unix}/` — the exact directory Bridgeplay puts first in `WINEDLLPATH` for that game's prefix.

**Why `CX_ACTIVE_GRAPHICS_BACKEND=wined3d` is needed in Steam Launch Options:** WineCX's `win32u.so!_vulkan_init_once` only honors `CX_LIBVULKAN` when `CX_ACTIVE_GRAPHICS_BACKEND` equals `wined3d`. In CrossOver, `CX_ACTIVE_GRAPHICS_BACKEND` is always set, so `metalvulkan.so` rewrites it to `wined3d`. In Bridgeplay, it is unset (`NULL`), so `metalvulkan.so` skips rewriting it and `win32u.so` silently falls back to stock MoltenVK `1.4.2`. Passing `CX_ACTIVE_GRAPHICS_BACKEND=wined3d` in Steam Launch Options bridges that gap cleanly.

### 3. Fixing the WineCX 11.x `lock_display_devices` deadlock (`shim/moltenvk_proc_shim.c`)
Once MetalVulkan `1.4.3` actually loads in WineCX 11.17, a subtle upstream WineCX bug shows up:

1. At startup, DXVK opens D3DKMT, which calls `pthread_once(&d3dkmt_vulkan_once, d3dkmt_init_vulkan)` and creates an internal **Vulkan 1.0** `VkInstance` with `VK_KHR_get_physical_device_properties2`.
2. Because MetalVulkan `1.4.3` advertises `VK_EXT_map_memory_placed` (unlike stock MoltenVK `1.4.2`), `win32u.so!_init_physical_device` enters its placed-memory probe path. It calls `vkGetPhysicalDeviceFeatures2KHR` (valid on Vulkan 1.0), and right after that calls `vkGetPhysicalDeviceProperties2` **without `KHR`**.
3. Per the Vulkan spec, `vkGetInstanceProcAddr` returns `NULL` for a core 1.1 function on a 1.0 instance. Wine calls `NULL` (`SIGSEGV`), `handle_syscall_fault` catches it and returns to user mode (`warn: Failed to open D3DKMT adapter`), and leaves macOS's `pthread_once` gate permanently stuck in `IN_PROGRESS`.
4. The next time the display cache refreshes (immediately in fullscreen, or 10–60 seconds later in borderless mode), `lock_display_devices()` acquires `display_devices_mutex`, calls `get_vulkan_gpus()` → `pthread_once(&d3dkmt_vulkan_once)` → macOS aborts with `_os_once_gate_recursive_abort` (`SIGILL`). Wine unwinds back to user mode without unlocking `display_devices_mutex`, and `win32u_vkQueuePresentKHR` (`dxvk-submit`) deadlocks permanently.

[`shim/moltenvk_proc_shim.c`](shim/moltenvk_proc_shim.c) is a tiny `libMoltenVK.dylib` wrapper placed next to the real library (`libMoltenVK_real.dylib`). Whenever `vkGetInstanceProcAddr` returns `NULL` for `vkGetPhysicalDevice{Properties,Features,MemoryProperties}2` on a non-NULL instance, it falls back to the `*KHR` variant. That eliminates the startup `SIGSEGV`, the `D3DKMT` warning, and the deadlock completely while keeping `VK_EXT_map_memory_placed` active.

*(If a future WineCX/CrossOver build fixes `win32u.so!_init_physical_device` upstream, you can run `./install.sh --no-shim`)*

### 4. Tuning choices & practical caveats
- **`RETINA=0`:** Under WineCX 11.17, `RETINA=1` creates a `(1470, 956)` swapchain with `contentsScale 2.0`, rendering 4× as many pixels into the top-left quarter of the screen. Keeping `RETINA=0` fills the screen properly at half the GPU/CPU load.
- **`d3d9.maxFrameLatency=1;d3d9.presentInterval=1`:** Limiting queued frames to 1 cuts ~12–15 ms off display latency while keeping exact `16.63–16.70 ms` pacing and ~34–38% CPU. (I also tested `presentInterval=0` — raw present dropped to 4–10 ms, but `MBTL.exe` busy-spun CPU to 98–127% with `11–22 ms` frame jitter. For uncapped or 120 Hz games, feel free to test `presentInterval=0` in your `.conf`)
- **Persistent Metal binary archive cache:** `MVK_CONFIG_BINARY_ARCHIVE=1` + `MVK_CONFIG_PIPELINE_CACHE_PATH` stores compiled Apple Silicon shaders inside `<prefix>/metalvulkan-cache/`, dropping shader compile hitches from ~122–459 ms down to ~1.8 ms (and ~0.08 ms on cached loads)
- **WMV intro movies (`Missing decoder: video/x-ms-asf`):** WineCX 11.17 omits GStreamer's `asfdemux`. MBTL skips `MB_OP.wmv` cleanly in ~10 ms and enters the title screen, so leave the `Movie/` folder alone :)

For the complete `sample` stacks, `win32u.so` disassembly, and all benchmark profiles (A/B/C), see [`docs/technical-deep-dive.md`](docs/technical-deep-dive.md)

---

## Credits & License

- [MetalVulkan](https://github.com/metalsharp/MetalVulkan) (`metalsharp`) — MoltenVK with `geometryShader` / 235 Vulkan extensions, DXVK build, and `metalvulkan.so`
- [DXVK](https://github.com/doitsujin/dxvk) and [MoltenVK](https://github.com/KhronosGroup/MoltenVK)
- [Bridgeplay](https://github.com/raymondchins/Bridgeplay)

This repository is licensed under the [MIT License](LICENSE). Third-party packages downloaded by `install.sh` remain under their respective upstream licenses.
