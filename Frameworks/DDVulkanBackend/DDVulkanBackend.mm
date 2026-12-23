#include "dd_graphics_loader.h"
#include "../DDMetalSurfaceCommon.h"

#include <stdio.h>
#include <string.h>

static DDMetalSwapchain *g_vk_swapchain = NULL;
static float g_vk_clear_rgba[4] = {0.09f, 0.18f, 0.12f, 1.0f};

extern "C" {

static int32_t dd_vkCreateInstance(const void *pCreateInfo, const void *pAllocator, void **pInstance) {
    (void)pCreateInfo;
    (void)pAllocator;
    if (pInstance) *pInstance = (void *)0x1001;
    return 0;  // VK_SUCCESS
}

static void dd_vkDestroyInstance(void *instance, const void *pAllocator) {
    (void)instance;
    (void)pAllocator;
}

static int32_t dd_vkEnumeratePhysicalDevices(void *instance, uint32_t *pPhysicalDeviceCount, void **pPhysicalDevices) {
    (void)instance;
    if (!pPhysicalDeviceCount) return -1;
    if (!pPhysicalDevices) {
        *pPhysicalDeviceCount = 1;
        return 0;
    }
    if (*pPhysicalDeviceCount >= 1) {
        pPhysicalDevices[0] = (void *)0x2001;
        *pPhysicalDeviceCount = 1;
    }
    return 0;
}

static int32_t dd_vkCreateMetalSurfaceEXT(void *instance, const void *pCreateInfo, const void *pAllocator, void **pSurface) {
    (void)instance;
    (void)pCreateInfo;
    (void)pAllocator;
    if (pSurface) *pSurface = (void *)g_vk_swapchain;
    return 0;
}

static int32_t dd_vkQueuePresentKHR(void *queue, const void *pPresentInfo) {
    (void)queue;
    (void)pPresentInfo;
    dd_metal_swapchain_present(
        g_vk_swapchain,
        g_vk_clear_rgba[0],
        g_vk_clear_rgba[1],
        g_vk_clear_rgba[2],
        g_vk_clear_rgba[3]
    );
    return 0;
}

static void *vk_backend_get_proc(const char *symbol_name);

static void *dd_vkGetInstanceProcAddr(void *instance, const char *pName) {
    (void)instance;
    return vk_backend_get_proc(pName);
}

struct VKProcEntry {
    const char *name;
    void *fn;
};

static const VKProcEntry kVKProcs[] = {
    {"vkGetInstanceProcAddr", (void *)dd_vkGetInstanceProcAddr},
    {"vkCreateInstance", (void *)dd_vkCreateInstance},
    {"vkDestroyInstance", (void *)dd_vkDestroyInstance},
    {"vkEnumeratePhysicalDevices", (void *)dd_vkEnumeratePhysicalDevices},
    {"vkCreateMetalSurfaceEXT", (void *)dd_vkCreateMetalSurfaceEXT},
    {"vkQueuePresentKHR", (void *)dd_vkQueuePresentKHR},
};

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
    for (size_t i = 0; i < sizeof(kVKProcs) / sizeof(kVKProcs[0]); ++i) {
        if (strcmp(kVKProcs[i].name, symbol_name) == 0) {
            return kVKProcs[i].fn;
        }
    }
    return NULL;
}

static uint64_t vk_backend_frame_count(void) {
    return g_vk_swapchain ? g_vk_swapchain->frameCount : 0;
}

static void vk_backend_shutdown(void) {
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
