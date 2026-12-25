#include "dd_graphics_loader.h"
#include "../DDMetalSurfaceCommon.h"

#include <TargetConditionals.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#if TARGET_OS_TV
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <EGL/eglext_angle.h>
#include <GLES2/gl2.h>

extern "C" {
void set_getmainfbsize(void (*new_getMainFBSize)(int *w, int *h));
void set_getprocaddress(void *(*new_proc_address)(const char *));
void initialize_gl4es(void);
void gl4es_glClearColor(float r, float g, float b, float a);
void gl4es_glClear(uint32_t mask);
void gl4es_glViewport(int32_t x, int32_t y, int32_t w, int32_t h);
const uint8_t *gl4es_glGetString(uint32_t name);
void *gl4es_GetProcAddress(const char *name);
}
#endif

static DDMetalSwapchain *g_gl_swapchain = NULL;
static float g_clear_rgba[4] = {0.06f, 0.14f, 0.24f, 1.0f};

#if TARGET_OS_TV
static EGLDisplay g_egl_display = EGL_NO_DISPLAY;
static EGLSurface g_egl_surface = EGL_NO_SURFACE;
static EGLContext g_egl_context = EGL_NO_CONTEXT;

static void dd_angle_get_fb_size(int *w, int *h) {
    if (w) *w = g_gl_swapchain ? (int)g_gl_swapchain->width : 1920;
    if (h) *h = g_gl_swapchain ? (int)g_gl_swapchain->height : 1080;
}

static void *dd_angle_get_proc(const char *name) {
    if (!name) return NULL;
    void *p = (void *)eglGetProcAddress(name);
    if (p) return p;
    return dlsym(RTLD_DEFAULT, name);
}
#endif

extern "C" {

static void dd_glClearColor(float r, float g, float b, float a) {
    g_clear_rgba[0] = r;
    g_clear_rgba[1] = g;
    g_clear_rgba[2] = b;
    g_clear_rgba[3] = a;
#if TARGET_OS_TV
    if (g_egl_context != EGL_NO_CONTEXT) {
        gl4es_glClearColor(r, g, b, a);
    }
#endif
}

static void dd_glClear(uint32_t mask) {
#if TARGET_OS_TV
    if (g_egl_context != EGL_NO_CONTEXT) {
        gl4es_glClear(mask);
        return;
    }
#endif
    (void)mask;
    dd_metal_swapchain_present(g_gl_swapchain, g_clear_rgba[0], g_clear_rgba[1], g_clear_rgba[2], g_clear_rgba[3]);
}

static void dd_glViewport(int32_t x, int32_t y, int32_t w, int32_t h) {
    if (w > 0 && h > 0) {
        dd_metal_swapchain_resize(g_gl_swapchain, (uint32_t)w, (uint32_t)h);
    }
#if TARGET_OS_TV
    if (g_egl_context != EGL_NO_CONTEXT) {
        gl4es_glViewport(x, y, w, h);
    }
#else
    (void)x;
    (void)y;
#endif
}

static const uint8_t *dd_glGetString(uint32_t name) {
#if TARGET_OS_TV
    if (g_egl_context != EGL_NO_CONTEXT) {
        const uint8_t *s = gl4es_glGetString(name);
        if (s) return s;
    }
#endif
    switch (name) {
        case 0x1F00: return (const uint8_t *)"DroidDeck GL4ES + MetalANGLE";
        case 0x1F01: return (const uint8_t *)"ANGLE Metal (Apple TV GPU)";
        case 0x1F02: return (const uint8_t *)"3.2 GL4ES-on-MetalANGLE";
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
#if TARGET_OS_TV
    if (g_egl_display != EGL_NO_DISPLAY && g_egl_context != EGL_NO_CONTEXT) {
        return eglMakeCurrent(g_egl_display, g_egl_surface, g_egl_surface, g_egl_context) ? 1 : 0;
    }
#endif
    return 1;
}

static int dd_wglSwapBuffers(void *hdc) {
    (void)hdc;
#if TARGET_OS_TV
    if (g_egl_display != EGL_NO_DISPLAY && g_egl_surface != EGL_NO_SURFACE) {
        if (g_gl_swapchain) g_gl_swapchain->frameCount += 1;
        return eglSwapBuffers(g_egl_display, g_egl_surface) ? 1 : 0;
    }
#endif
    dd_metal_swapchain_present(g_gl_swapchain, g_clear_rgba[0], g_clear_rgba[1], g_clear_rgba[2], g_clear_rgba[3]);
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
    dd_glClearColor(r, g, b, a);
}

static void gl_backend_end_frame(void) {
#if TARGET_OS_TV
    if (g_egl_display != EGL_NO_DISPLAY && g_egl_surface != EGL_NO_SURFACE && g_egl_context != EGL_NO_CONTEXT) {
        gl4es_glClear(GL_COLOR_BUFFER_BIT);
        dd_wglSwapBuffers(NULL);
        return;
    }
#endif
    dd_metal_swapchain_present(g_gl_swapchain, g_clear_rgba[0], g_clear_rgba[1], g_clear_rgba[2], g_clear_rgba[3]);
}

static void *gl_backend_get_proc(const char *symbol_name) {
    if (!symbol_name) return NULL;
    for (size_t i = 0; i < sizeof(kGLProcs) / sizeof(kGLProcs[0]); ++i) {
        if (strcmp(kGLProcs[i].name, symbol_name) == 0) {
            return kGLProcs[i].fn;
        }
    }
#if TARGET_OS_TV
    void *p = gl4es_GetProcAddress(symbol_name);
    if (p) return p;
    p = (void *)eglGetProcAddress(symbol_name);
    if (p) return p;
#endif
    return NULL;
}

static uint64_t gl_backend_frame_count(void) {
    return g_gl_swapchain ? g_gl_swapchain->frameCount : 0;
}

static void gl_backend_shutdown(void) {
#if TARGET_OS_TV
    if (g_egl_display != EGL_NO_DISPLAY) {
        eglMakeCurrent(g_egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (g_egl_context != EGL_NO_CONTEXT) {
            eglDestroyContext(g_egl_display, g_egl_context);
            g_egl_context = EGL_NO_CONTEXT;
        }
        if (g_egl_surface != EGL_NO_SURFACE) {
            eglDestroySurface(g_egl_display, g_egl_surface);
            g_egl_surface = EGL_NO_SURFACE;
        }
        eglTerminate(g_egl_display);
        g_egl_display = EGL_NO_DISPLAY;
    }
#endif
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

#if TARGET_OS_TV
    // Initialize MetalANGLE EGL + GLES3 context bound to CAMetalLayer (or Pbuffer if headless).
    g_egl_display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (g_egl_display != EGL_NO_DISPLAY && eglInitialize(g_egl_display, NULL, NULL)) {
        eglBindAPI(EGL_OPENGL_ES_API);
        const EGLint cfgAttribs[] = {
            EGL_SURFACE_TYPE, ca_metal_layer ? EGL_WINDOW_BIT : EGL_PBUFFER_BIT,
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
            EGL_RED_SIZE, 8,
            EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_DEPTH_SIZE, 24,
            EGL_STENCIL_SIZE, 8,
            EGL_NONE
        };
        EGLConfig cfg = NULL;
        EGLint numCfg = 0;
        if (eglChooseConfig(g_egl_display, cfgAttribs, &cfg, 1, &numCfg) && numCfg > 0) {
            if (ca_metal_layer) {
                const EGLint winAttribs[] = {
                    EGL_FLEXIBLE_SURFACE_COMPATIBILITY_SUPPORTED_ANGLE, EGL_TRUE,
                    EGL_NONE
                };
                g_egl_surface = eglCreateWindowSurface(
                    g_egl_display, cfg, (EGLNativeWindowType)ca_metal_layer, winAttribs);
            } else {
                const EGLint pbAttribs[] = {EGL_WIDTH, (EGLint)width, EGL_HEIGHT, (EGLint)height, EGL_NONE};
                g_egl_surface = eglCreatePbufferSurface(g_egl_display, cfg, pbAttribs);
            }
            const EGLint ctxAttribs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
            g_egl_context = eglCreateContext(g_egl_display, cfg, EGL_NO_CONTEXT, ctxAttribs);
            if (g_egl_surface != EGL_NO_SURFACE && g_egl_context != EGL_NO_CONTEXT) {
                eglMakeCurrent(g_egl_display, g_egl_surface, g_egl_surface, g_egl_context);
                set_getmainfbsize(dd_angle_get_fb_size);
                set_getprocaddress(dd_angle_get_proc);
                initialize_gl4es();
            }
        }
    }
#endif

    if (out_dispatch) {
        out_dispatch->kind = DD_GFX_BACKEND_OPENGL_ANGLE;
        out_dispatch->backend_name = "GL4ES + MetalANGLE (Metal)";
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
