/*
 * moltenvk_proc_shim.c
 *
 * Minimal Vulkan loader shim for WineCX 11.x (Bridgeplay / CrossOver) when
 * paired with MetalVulkan's MoltenVK (>= 1.4.3, exposing VK_EXT_map_memory_placed)
 * in 32-bit WoW64 DirectX 9 / Vulkan processes on macOS.
 *
 * Root cause fixed:
 *   1. Wine's d3dkmt_init_vulkan() creates a Vulkan 1.0 VkInstance inside
 *      pthread_once(&d3dkmt_vulkan_once, ...), enabling
 *      VK_KHR_get_physical_device_properties2.
 *   2. When the host driver advertises VK_EXT_map_memory_placed (as MetalVulkan's
 *      MoltenVK does, unlike CrossOver's stock MoltenVK 1.4.2), win32u.so's
 *      init_physical_device() enters the placed-memory probe path:
 *        - calls p_vkGetPhysicalDeviceFeatures2KHR()  -> non-NULL
 *        - calls p_vkGetPhysicalDeviceProperties2()   -> NULL on a Vulkan 1.0 instance!
 *   3. Calling the NULL function pointer triggers SIGSEGV inside pthread_once().
 *      Wine's handle_syscall_fault() catches SIGSEGV and jumps back to user mode
 *      ("warn: Failed to open D3DKMT adapter"), leaving d3dkmt_vulkan_once stuck
 *      in IN_PROGRESS forever.
 *   4. On the next display-cache refresh (fullscreen mode switch, focus change,
 *      monitor query), lock_display_devices() acquires display_devices_mutex and
 *      calls get_vulkan_gpus() -> pthread_once(&d3dkmt_vulkan_once) -> macOS
 *      triggers _os_once_gate_recursive_abort (SIGILL). Wine unwinds back to user
 *      mode without releasing display_devices_mutex, causing win32u_vkQueuePresentKHR
 *      (dxvk-submit) to deadlock permanently on lock_display_devices().
 *
 * Fix:
 *   Place this compiled dylib as libMoltenVK.dylib beside the real MetalVulkan
 *   library renamed to libMoltenVK_real.dylib. When vkGetInstanceProcAddr()
 *   returns NULL for core Vulkan 1.1 physical-device query procs on a Vulkan 1.0
 *   instance, fall back to their KHR extension equivalents.
 */

#include <dlfcn.h>
#include <pthread.h>
#include <stddef.h>
#include <string.h>

typedef void *(*pfn_get_inst_proc)(void *instance, const char *name);
typedef void *(*pfn_get_dev_proc)(void *device, const char *name);

static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static void *g_real_handle = NULL;
static pfn_get_inst_proc g_real_get_inst_proc = NULL;
static pfn_get_dev_proc g_real_get_dev_proc = NULL;

static void init_real_moltenvk(void) {
    Dl_info info;
    if (!dladdr((const void *)&init_real_moltenvk, &info) || !info.dli_fname) {
        return;
    }

    const char *slash = strrchr(info.dli_fname, '/');
    if (!slash) {
        return;
    }

    static const char suffix[] = "/libMoltenVK_real.dylib";
    size_t dir_len = (size_t)(slash - info.dli_fname);
    char path[2048];
    if (dir_len + sizeof(suffix) > sizeof(path)) {
        return;
    }

    memcpy(path, info.dli_fname, dir_len);
    memcpy(path + dir_len, suffix, sizeof(suffix));

    g_real_handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!g_real_handle) {
        return;
    }

    g_real_get_inst_proc = (pfn_get_inst_proc)dlsym(g_real_handle, "vkGetInstanceProcAddr");
    g_real_get_dev_proc  = (pfn_get_dev_proc)dlsym(g_real_handle, "vkGetDeviceProcAddr");
}

__attribute__((visibility("default")))
void *vkGetInstanceProcAddr(void *instance, const char *name) {
    pthread_once(&g_once, init_real_moltenvk);
    if (!g_real_get_inst_proc) {
        return NULL;
    }

    void *fn = g_real_get_inst_proc(instance, name);
    if (!fn && instance && name) {
        if (strcmp(name, "vkGetPhysicalDeviceProperties2") == 0) {
            fn = g_real_get_inst_proc(instance, "vkGetPhysicalDeviceProperties2KHR");
        } else if (strcmp(name, "vkGetPhysicalDeviceFeatures2") == 0) {
            fn = g_real_get_inst_proc(instance, "vkGetPhysicalDeviceFeatures2KHR");
        } else if (strcmp(name, "vkGetPhysicalDeviceMemoryProperties2") == 0) {
            fn = g_real_get_inst_proc(instance, "vkGetPhysicalDeviceMemoryProperties2KHR");
        }
    }
    return fn;
}

__attribute__((visibility("default")))
void *vk_icdGetInstanceProcAddr(void *instance, const char *name) {
    return vkGetInstanceProcAddr(instance, name);
}

__attribute__((visibility("default")))
void *vkGetDeviceProcAddr(void *device, const char *name) {
    pthread_once(&g_once, init_real_moltenvk);
    if (!g_real_get_dev_proc) {
        return NULL;
    }
    return g_real_get_dev_proc(device, name);
}
