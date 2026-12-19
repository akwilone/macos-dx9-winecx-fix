# Technical Deep Dive: 32-bit DirectX 9 on macOS Apple Silicon (WineCX 11.x + MetalVulkan)

Notes, profiling data, disassembly, and root-cause analysis behind **macos-dx9-winecx-fix**, using MELTY BLOOD: TYPE LUMINA (Steam AppID `1372280`, 32-bit x86 DirectX 9) on an Apple M4 MacBook Air + Bridgeplay (`WineCX 11.17`) as the reference test case.

None of the issues below are specific to MBTL. They show up across 32-bit DirectX 9 games on macOS WineCX / CrossOver runners.

---

## Bug 1: Post-Logo NULL Pointer Crash (`D3DXCreateEffect` / Builtin `d3dx9_XX.dll`)

### Symptoms
- Game starts, shows developer splash logos, then either hangs on a black screen or crashes with Wine's exception dialog:
  - `Unhandled page fault on read access to 00000004 at address 0043FA17`
  - `Unhandled page fault on read access to 00000000 at address 0042D53E`
- Switching graphics backend between D3DMetal, DXVK, and WineD3D in Bridgeplay/CrossOver has no effect (D3DMetal and Bridgeplay's DXMT/DXVK only stage D3D10/11/12/DXGI. 32-bit D3D9 still routes through `wined3d` and Wine's builtin `d3dx9_42.dll`)

### Root Cause
Steam's DirectX June 2010 redistributable installs native Microsoft `d3dx9_42.dll` (1,892,184 bytes) and `d3dcompiler_42.dll` (1,974,616 bytes) into `drive_c/windows/syswow64/`. Without a DLL override Wine loads its builtin `d3dx9_42.dll`, which fails `D3DXCreateEffect` shader compilation for certain FX constructs and returns NULL effect/shader interface pointers that the game dereferences at `0043FA17` / `0042D53E`.

### Fix
```ini
DLLOVERRIDES=d3dx9_42=n,b;d3dcompiler_42=n,b
```
*(For other 32-bit DX9 games, inspect PE imports with `strings Game.exe | grep -i d3dx9_` and override the matching `d3dx9_XX` + `d3dcompiler_XX` pair)*

---

## Bug 2: 11–12 FPS Slow-Motion & 192% CPU Under 32-bit WoW64 `wined3d` OpenGL

### Profiling Evidence
Profiling `MBTL.exe` with `WINEDEBUG=err+all,+fps` and macOS `/usr/bin/sample` on Apple M4:
- Splash logos ran at ~60 FPS, then entering the title screen/menus/matches dropped to **11.06–12.24 FPS** (~20% of normal 60 FPS game speed) at **192.4% CPU**
- `sample` showed the `wined3d_cs` worker thread spending most of its time in:
  ```text
  opengl32.so!wow64_ext_glMapBufferRange
    -> wow64_map_buffer
      -> mach_vm_remap
  ```
- Under WoW64 (32-bit guest on 64-bit macOS host), every dynamic vertex/index buffer map in D3D9 forces `wined3d` to remap buffers into the lower 4 GiB 32-bit address space via `mach_vm_remap` on top of Apple's deprecated OpenGL 4.1 driver

### Why Stock Backends Don't Help
- **WineD3D Vulkan (`HKCU\Software\Wine\Direct3D\renderer=vulkan`, with or without `ffp_hlsl=1`):** fails on D3D9 fixed-function state validation (`err:d3d:validate_state_table State STATE_RENDER(WINED3D_RS_FOGENABLE) ... should have a representative`) and destroys the `VkDevice`
- **Upstream DXVK (v1.10.3, v2.x, v3.x) on stock CrossOver/Bridgeplay `libMoltenVK.dylib` (`1.4.2`, 154 extensions):** fails adapter selection:
  - DXVK 1.10.3: `[mvk-error] VK_ERROR_FEATURE_NOT_PRESENT: vkCreateDevice(): Requested physical device feature specified by the 5th flag (geometryShader) / 39th flag (fragmentStoresAndAtomics)`
  - DXVK 3.2.1: `Skipping: Device does not support required feature 'geometryShader'` → `warn: DXVK: No adapters found`
- **dgVoodoo2 (`MS/x86/D3D9.dll` → D3D11 → DXMT/DXVK):** creates `D3D_FEATURE_LEVEL_11_0` cleanly, then crashes inside dgVoodoo2's `D3D9.dll` (page fault at `7A9D4BB8`)

### Fix: Per-Prefix MetalVulkan (DXVK → Vulkan → MoltenVK 1.4.3 → Metal 4)
[`metalsharp/MetalVulkan`](https://github.com/metalsharp/MetalVulkan) ships a MoltenVK fork (`1.4.3`, **235 Vulkan extensions**, Metal 4, `geometryShader`, `fragmentStoresAndAtomics`, `VK_EXT_map_memory_placed`) alongside a custom DXVK build (`v3.2.1`) that calls `LoadLibrary("metalvulkan.dll")` before creating a Vulkan instance.

#### Two Important WineCX / Bridgeplay Details
1. **Per-prefix `WINEDLLPATH` arch layout (zero shared engine changes):**
   Bridgeplay prepends `<prefix>/drive_c/Program Files (x86)/Steam` to `WINEDLLPATH`. CrossOver/Wine's `find_builtin_dll()` only attaches a builtin's Unix `.so` when the PE builtin sits in `<WINEDLLPATH>/<arch>-windows/` and its Unix lib sits in `<WINEDLLPATH>/<arch>-unix/`:
   ```text
   drive_c/windows/syswow64/metalvulkan.dll                     # builtin placeholder
   drive_c/Program Files (x86)/Steam/i386-windows/metalvulkan.dll
   drive_c/Program Files (x86)/Steam/x86_64-windows/metalvulkan.dll
   drive_c/Program Files (x86)/Steam/x86_64-unix/metalvulkan.so
   drive_c/Program Files (x86)/Steam/x86_64-unix/metalvulkan/libMoltenVK.dylib
   ```
2. **Why `CX_ACTIVE_GRAPHICS_BACKEND=wined3d` is needed in Bridgeplay:**
   Disassembling WineCX 11.17's `win32u.so!_vulkan_init_once` (`0x15dfec..0x15e05b`):
   ```c
   const char *lib = "libMoltenVK.dylib";
   const char *cx_vk = getenv("CX_LIBVULKAN");
   const char *backend = getenv("CX_ACTIVE_GRAPHICS_BACKEND");
   if (cx_vk && backend && strcmp(backend, "wined3d") == 0)
       lib = cx_vk;
   dlopen(lib, RTLD_NOW);
   ```
   `metalvulkan.so!_init` (`0xa5d..0xab0`) was written for CrossOver, where `CX_ACTIVE_GRAPHICS_BACKEND` is always set:
   ```c
   const char *backend = getenv("CX_ACTIVE_GRAPHICS_BACKEND");
   if (backend && strcmp(backend, "wined3d") != 0) {
       setenv("METALVULKAN_CX_GRAPHICS_BACKEND", backend, 1);
       setenv("CX_ACTIVE_GRAPHICS_BACKEND", "wined3d", 1);
   }
   ```
   In Bridgeplay `CX_ACTIVE_GRAPHICS_BACKEND` is unset by default, so `metalvulkan.so` leaves it `NULL`, and `win32u.so` silently ignores `CX_LIBVULKAN` and loads stock `MoltenVK 1.4.2`. Passing `CX_ACTIVE_GRAPHICS_BACKEND=wined3d` in Steam Launch Options (which Bridgeplay's `run` forwards to Wine) lets `win32u.so` open MetalVulkan's `libMoltenVK.dylib` cleanly

---

## Bug 3: `win32u.so!lock_display_devices` Deadlock in WineCX 11.x with `VK_EXT_map_memory_placed`

### Symptoms
Once MetalVulkan `1.4.3` is loaded in a 32-bit process under WineCX 11.17:
- Exclusive fullscreen (`Windowed=0`) deadlocks immediately on frame 0 (`NtUserPeekMessage` → `map_rect_raw_to_virt` → `lock_display_devices`)
- Borderless windowed (`Windowed=2`) runs at 60 FPS for 9–60 seconds, then deadlocks on `dxvk-submit` (`win32u_vkQueuePresentKHR` → `client_surface_update_locked` → `map_window_rects_virt_to_raw` → `lock_display_devices`)
- The weird part: `sample` shows **no live thread holding `display_devices_mutex`**

### Root-Cause Chain (Confirmed via `WINEDEBUG=+seh,+system`, `atos`, and Disassembly)

1. **Startup (`DXVK` adapter init):** DXVK opens D3DKMT (`NtGdiDdDDIOpenAdapterFromLuid`), which calls:
   ```c
   pthread_once(&d3dkmt_vulkan_once, d3dkmt_init_vulkan);
   ```
   `d3dkmt_init_vulkan()` creates an internal **Vulkan 1.0** `VkInstance` enabling `VK_KHR_get_physical_device_properties2`

2. **NULL pointer call inside `win32u.so!_init_physical_device` (`0x17c8f1..0x17ca21`):**
   - When the physical device advertises `VK_EXT_map_memory_placed` + `VK_KHR_map_memory2` (absent in stock MoltenVK `1.4.2`, present in MetalVulkan `1.4.3`), `_init_physical_device` enters the placed-memory probe path:
     - `0x17c9b1`: `callq *0x168(%r12)` → **`vkGetPhysicalDeviceFeatures2KHR`** (valid on Vulkan 1.0 + KHR ext)
     - `0x17ca21`: `callq *0x1e0(%r12)` → **`vkGetPhysicalDeviceProperties2`** (**missing `KHR`**)
   - Per the Vulkan spec, `vkGetInstanceProcAddr(instance_v1_0, "vkGetPhysicalDeviceProperties2")` returns `NULL`
   - Calling `NULL` triggers `SIGSEGV` (`0xc0000005`, `ip=0`) inside `pthread_once(&d3dkmt_vulkan_once)`
   - Wine's `handle_syscall_fault` catches `SIGSEGV` and longjmps straight back to user mode (`warn: Failed to open D3DKMT adapter`), **leaving macOS's `os_once_gate` (`d3dkmt_vulkan_once`) permanently stuck in `IN_PROGRESS` owned by the main thread**

3. **Delayed fatal deadlock (`_os_once_gate_recursive_abort`):**
   - Later, whenever the display cache refreshes (immediately on fullscreen mode switch, or after ~10–60s on a display/focus update), the main thread calls `lock_display_devices()` → acquires `display_devices_mutex` → calls `get_vulkan_gpus()` → calls `pthread_once(&d3dkmt_vulkan_once, ...)`
   - macOS's `libsystem_platform.dylib` detects recursive re-entry on `IN_PROGRESS` by the same Mach thread port and executes `ud2` (`_os_once_gate_recursive_abort`, `SIGILL` `0xc000001d`)
   - Wine's `handle_syscall_fault` catches `SIGILL` and returns to user mode **without unlocking `display_devices_mutex`**
   - On the very next frame, `dxvk-submit` calls `win32u_vkQueuePresentKHR` → `lock_display_devices()` → **permanent deadlock**

### Fix (`shim/moltenvk_proc_shim.c`)
`win32u.so!_vulkan_init_once` resolves only two symbols from `libMoltenVK.dylib`: `vkGetInstanceProcAddr` and `vkGetDeviceProcAddr`. Wrapping `libMoltenVK.dylib` (with the original renamed to `libMoltenVK_real.dylib` in the same prefix directory) to fall back `vkGetPhysicalDevice{Properties,Features,MemoryProperties}2` → `*KHR` when `vkGetInstanceProcAddr` returns `NULL` on a non-NULL instance gets rid of:
- the startup `SIGSEGV` and `warn: Failed to open D3DKMT adapter`
- the stuck `d3dkmt_vulkan_once` gate
- the `_os_once_gate_recursive_abort` `SIGILL`
- the `lock_display_devices` deadlock in both fullscreen and windowed modes, while keeping all 235 Vulkan extensions including `VK_EXT_map_memory_placed` (which speeds up 32-bit WoW64 Vulkan memory mapping)

---

## Tuning Benchmarks (Apple M4, 60 Hz Display)

I measured the DXVK/MoltenVK profiles back-to-back on MELTY BLOOD: TYPE LUMINA (`1470×956` fullscreen `RETINA=0` vs `RETINA=1`, 45–60s runs through logos, movie skip, title screen, and attract-mode AI matches):

| Profile | Key Settings | FPS | Frame Interval | GPU Time | Present Latency | Shader Compile | CPU | Verdict |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| Baseline | `wined3d` OpenGL | 11.1–12.2 | ~85 ms | — | — | — | 192.4% | Unplayable |
| Untuned MV13 | `RETINA=0`, default DXVK | 60.0 | 16.63–16.65 ms | 1.3–3.0 ms | 34.7–42.7 ms | 122 ms avg (459 ms peak) | 51.9% | Good, higher queue latency & cold shader hitches |
| Profile A | `RETINA=1`, `maxFrameLatency=1`, `presentInterval=0` | 60.0 | 16.69–19.19 ms | 2.6–6.6 ms | 4.3–6.5 ms | 1.0 ms avg | 96.6% | Rejected: `RETINA=1` creates `(1470, 956)` @ scale 2.0 quarter-screen swapchain in WineCX 11.17 |
| Profile A2 | `RETINA=0`, `maxFrameLatency=1`, `presentInterval=0` (`IMMEDIATE`) | 60.0 | 8.8–22.0 ms (jitter) | 1.38 ms | 3.8–11.2 ms | 3.2 ms (1 shader) | 98.0% | Lowest raw present, but busy-wait CPU + jitter |
| Profile C | `RETINA=0`, `maxFrameLatency=1`, `presentInterval=0`, `maxFrameRate=60` | 60.0 | 11.9–21.8 ms (jitter) | 1.40 ms | 5.1–40.5 ms | 0.4 ms | 127.3% | Rejected: highest CPU + jitter |
| **Profile B (Default)** | **`RETINA=0`, `maxFrameLatency=1`, `presentInterval=1` (`FIFO`), `enableAsync=True`, `MTLBinaryArchive`** | **60.0** | **16.63–16.70 ms** | **1.8–2.7 ms** | **25.3–28.1 ms** | **1.8 ms (0.08 ms cached)** | **33.6–37.7%** | **Best overall: zero jitter, lowest CPU/heat, ~1 frame faster present, ~100× faster shaders** |
