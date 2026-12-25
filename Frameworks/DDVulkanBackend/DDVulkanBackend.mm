#include "dd_graphics_loader.h"
#include "../DDMetalSurfaceCommon.h"

#include <TargetConditionals.h>
#include <stdio.h>
#include <string.h>

#if TARGET_OS_TV
#define VK_USE_PLATFORM_METAL_EXT 1
#include <vulkan/vulkan.h>
#include <MoltenVK/vk_mvk_moltenvk.h>
#endif

static DDMetalSwapchain *g_vk_swapchain = NULL;
static float g_vk_clear_rgba[4] = {0.09f, 0.18f, 0.12f, 1.0f};

#if TARGET_OS_TV
static VkInstance g_vk_instance = VK_NULL_HANDLE;
static VkSurfaceKHR g_vk_surface = VK_NULL_HANDLE;
#endif

extern "C" {

static void vk_backend_resize(uint32_t width, uint32_t height) {
    dd_metal_swapchain_resize(g_vk_swapchain, width, height);
}

static void vk_backend_begin_frame(float r, float g, float b, float a) {
    g_vk_clear_rgba[0] = r;
    g_vk_clear_rgba[1] = g;
    g_vk_clear_rgba[2] = b;
    g_vk_clear_rgba[3] = a;
}

static void vk_backend_end_frame(void) {
    dd_metal_swapchain_present(
        g_vk_swapchain,
        g_vk_clear_rgba[0],
        g_vk_clear_rgba[1],
        g_vk_clear_rgba[2],
        g_vk_clear_rgba[3]
    );
}

static void *vk_backend_get_proc(const char *symbol_name) {
    if (!symbol_name) return NULL;
#if TARGET_OS_TV
    if (strcmp(symbol_name, "vkGetInstanceProcAddr") == 0) {
        return (void *)vkGetInstanceProcAddr;
    }
    return (void *)vkGetInstanceProcAddr(g_vk_instance, symbol_name);
#else
    if (strcmp(symbol_name, "vkCreateInstance") == 0) {
        return (void *)vk_backend_get_proc;
    }
    return NULL;
#endif
}

static uint64_t vk_backend_frame_count(void) {
    return g_vk_swapchain ? g_vk_swapchain->frameCount : 0;
}

static void vk_backend_shutdown(void) {
#if TARGET_OS_TV
    if (g_vk_instance != VK_NULL_HANDLE) {
        if (g_vk_surface != VK_NULL_HANDLE) {
            vkDestroySurfaceKHR(g_vk_instance, g_vk_surface, NULL);
            g_vk_surface = VK_NULL_HANDLE;
        }
        vkDestroyInstance(g_vk_instance, NULL);
        g_vk_instance = VK_NULL_HANDLE;
    }
#endif
    dd_metal_swapchain_destroy(g_vk_swapchain);
    g_vk_swapchain = NULL;
}

__attribute__((visibility("default")))
bool dd_graphics_backend_init(
    void *ca_metal_layer,
    uint32_t width,
    uint32_t height,
    DDGraphicsDispatch *out_dispatch,
    char *out_error,
    size_t error_cap
) {
    g_vk_swapchain = dd_metal_swapchain_create(ca_metal_layer, width, height);
    if (!g_vk_swapchain) {
        if (out_error && error_cap > 0) {
            snprintf(out_error, error_cap, "MTLCreateSystemDefaultDevice returned nil in DDVulkanBackend");
        }
        return false;
    }

#if TARGET_OS_TV
    const char *exts[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_EXT_METAL_SURFACE_EXTENSION_NAME};
    VkApplicationInfo appInfo = {};
    appInfo.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    appInfo.pApplicationName = "DroidDeckTV";
    appInfo.apiVersion = VK_API_VERSION_1_2;

    VkInstanceCreateInfo instInfo = {};
    instInfo.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    instInfo.pApplicationInfo = &appInfo;
    instInfo.enabledExtensionCount = ca_metal_layer ? 2 : 0;
    instInfo.ppEnabledExtensionNames = ca_metal_layer ? exts : NULL;

    VkResult vkRes = vkCreateInstance(&instInfo, NULL, &g_vk_instance);
    if (vkRes != VK_SUCCESS) {
        if (out_error && error_cap > 0) {
            snprintf(out_error, error_cap, "MoltenVK vkCreateInstance failed (%d)", (int)vkRes);
        }
        dd_metal_swapchain_destroy(g_vk_swapchain);
        g_vk_swapchain = NULL;
        return false;
    }

    if (ca_metal_layer) {
        VkMetalSurfaceCreateInfoEXT surfInfo = {};
        surfInfo.sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT;
        surfInfo.pLayer = (__bridge const CAMetalLayer *)ca_metal_layer;
        vkCreateMetalSurfaceEXT(g_vk_instance, &surfInfo, NULL, &g_vk_surface);
    }
#endif

    if (out_dispatch) {
        out_dispatch->kind = DD_GFX_BACKEND_VULKAN_MOLTENVK;
        out_dispatch->backend_name = "MoltenVK (Vulkan -> Metal)";
        out_dispatch->api_version = (1 << 22) | (3 << 12);
        out_dispatch->resize = vk_backend_resize;
        out_dispatch->begin_frame = vk_backend_begin_frame;
        out_dispatch->end_frame = vk_backend_end_frame;
        out_dispatch->get_proc_address = vk_backend_get_proc;
        out_dispatch->shutdown = vk_backend_shutdown;
        out_dispatch->frame_count = vk_backend_frame_count;
    }
    return true;
}

}  // extern "C"
