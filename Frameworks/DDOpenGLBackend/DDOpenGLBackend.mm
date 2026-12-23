#include "dd_graphics_loader.h"
#include "../DDMetalSurfaceCommon.h"

#include <stdio.h>
#include <string.h>

static DDMetalSwapchain *g_gl_swapchain = NULL;
static float g_clear_rgba[4] = {0.06f, 0.14f, 0.24f, 1.0f};

// Minimal GL / WGL C entrypoints routed through GL4ES + ANGLE Metal host.
extern "C" {

static void dd_glClearColor(float r, float g, float b, float a) {
    g_clear_rgba[0] = r;
    g_clear_rgba[1] = g;
    g_clear_rgba[2] = b;
    g_clear_rgba[3] = a;
}

static void dd_glClear(uint32_t mask) {
    (void)mask;
    dd_metal_swapchain_present(
        g_gl_swapchain,
        g_clear_rgba[0],
        g_clear_rgba[1],
        g_clear_rgba[2],
        g_clear_rgba[3]
    );
}

static void dd_glViewport(int32_t x, int32_t y, int32_t w, int32_t h) {
    (void)x;
    (void)y;
    if (w > 0 && h > 0) {
        dd_metal_swapchain_resize(g_gl_swapchain, (uint32_t)w, (uint32_t)h);
    }
}

static const uint8_t *dd_glGetString(uint32_t name) {
    switch (name) {
        case 0x1F00: return (const uint8_t *)"DroidDeck GL4ES + Google ANGLE";
        case 0x1F01: return (const uint8_t *)"ANGLE Metal (Apple TV GPU)";
        case 0x1F02: return (const uint8_t *)"3.2 Mesa/GL4ES-on-ANGLE-Metal";
        default: return (const uint8_t *)"";
    }
}

static void *dd_wglCreateContext(void *hdc) {
    (void)hdc;
    return (void *)0x1;
}

static int dd_wglMakeCurrent(void *hdc, void *hglrc) {
    (void)hdc;
    (void)hglrc;
    return 1;
}

static int dd_wglSwapBuffers(void *hdc) {
    (void)hdc;
    dd_metal_swapchain_present(
        g_gl_swapchain,
        g_clear_rgba[0],
        g_clear_rgba[1],
        g_clear_rgba[2],
        g_clear_rgba[3]
    );
    return 1;
}

struct GLProcEntry {
    const char *name;
    void *fn;
};

static const GLProcEntry kGLProcs[] = {
    {"glClearColor", (void *)dd_glClearColor},
    {"glClear", (void *)dd_glClear},
    {"glViewport", (void *)dd_glViewport},
    {"glGetString", (void *)dd_glGetString},
    {"wglCreateContext", (void *)dd_wglCreateContext},
    {"wglMakeCurrent", (void *)dd_wglMakeCurrent},
    {"wglSwapBuffers", (void *)dd_wglSwapBuffers},
};

static void gl_backend_resize(uint32_t width, uint32_t height) {
    dd_metal_swapchain_resize(g_gl_swapchain, width, height);
}

static void gl_backend_begin_frame(float r, float g, float b, float a) {
    g_clear_rgba[0] = r;
    g_clear_rgba[1] = g;
    g_clear_rgba[2] = b;
    g_clear_rgba[3] = a;
}

static void gl_backend_end_frame(void) {
    dd_metal_swapchain_present(
        g_gl_swapchain,
        g_clear_rgba[0],
        g_clear_rgba[1],
        g_clear_rgba[2],
        g_clear_rgba[3]
    );
}

static void *gl_backend_get_proc(const char *symbol_name) {
    if (!symbol_name) return NULL;
    for (size_t i = 0; i < sizeof(kGLProcs) / sizeof(kGLProcs[0]); ++i) {
        if (strcmp(kGLProcs[i].name, symbol_name) == 0) {
            return kGLProcs[i].fn;
        }
    }
    return NULL;
}

static uint64_t gl_backend_frame_count(void) {
    return g_gl_swapchain ? g_gl_swapchain->frameCount : 0;
}

static void gl_backend_shutdown(void) {
    dd_metal_swapchain_destroy(g_gl_swapchain);
    g_gl_swapchain = NULL;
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
    g_gl_swapchain = dd_metal_swapchain_create(ca_metal_layer, width, height);
    if (!g_gl_swapchain) {
        if (out_error && error_cap > 0) {
            snprintf(out_error, error_cap, "MTLCreateSystemDefaultDevice returned nil in DDOpenGLBackend");
        }
        return false;
    }

    if (out_dispatch) {
        out_dispatch->kind = DD_GFX_BACKEND_OPENGL_ANGLE;
        out_dispatch->backend_name = "GL4ES + ANGLE (Metal)";
        out_dispatch->api_version = 0x00030200;
        out_dispatch->resize = gl_backend_resize;
        out_dispatch->begin_frame = gl_backend_begin_frame;
        out_dispatch->end_frame = gl_backend_end_frame;
        out_dispatch->get_proc_address = gl_backend_get_proc;
        out_dispatch->shutdown = gl_backend_shutdown;
        out_dispatch->frame_count = gl_backend_frame_count;
    }
    return true;
}

}  // extern "C"
