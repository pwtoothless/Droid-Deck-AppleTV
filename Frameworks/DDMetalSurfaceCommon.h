#ifndef DD_METAL_SURFACE_COMMON_H
#define DD_METAL_SURFACE_COMMON_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdint.h>

struct DDMetalSwapchain {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    CAMetalLayer *layer;
    id<CAMetalDrawable> currentDrawable;
    uint32_t width;
    uint32_t height;
    uint64_t frameCount;
    double clearR;
    double clearG;
    double clearB;
    double clearA;
};

static inline DDMetalSwapchain *dd_metal_swapchain_create(void *ca_metal_layer, uint32_t width, uint32_t height) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (ca_metal_layer != NULL && !device) {
        return NULL;
    }

    DDMetalSwapchain *sc = (DDMetalSwapchain *)calloc(1, sizeof(DDMetalSwapchain));
    sc->device = device;
    sc->queue = [device newCommandQueue];
    sc->width = width > 0 ? width : 1920;
    sc->height = height > 0 ? height : 1080;
    sc->clearA = 1.0;

    if (ca_metal_layer != NULL) {
        CAMetalLayer *layer = (__bridge CAMetalLayer *)ca_metal_layer;
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(sc->width, sc->height);
        sc->layer = layer;
    }
    return sc;
}

static inline void dd_metal_swapchain_resize(DDMetalSwapchain *sc, uint32_t width, uint32_t height) {
    if (!sc) return;
    sc->width = width > 0 ? width : 1920;
    sc->height = height > 0 ? height : 1080;
    if (sc->layer) {
        sc->layer.drawableSize = CGSizeMake(sc->width, sc->height);
    }
}

static inline void dd_metal_swapchain_present(DDMetalSwapchain *sc, float r, float g, float b, float a) {
    if (!sc) return;
    @autoreleasepool {
        sc->frameCount += 1;
        if (!sc->layer || !sc->queue) {
            return;
        }
        id<CAMetalDrawable> drawable = [sc->layer nextDrawable];
        if (!drawable) {
            return;
        }
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = drawable.texture;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, a);

        id<MTLCommandBuffer> cmd = [sc->queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
        [enc endEncoding];
        [cmd presentDrawable:drawable];
        [cmd commit];
    }
}

static inline void dd_metal_swapchain_destroy(DDMetalSwapchain *sc) {
    if (!sc) return;
    sc->layer = nil;
    sc->queue = nil;
    sc->device = nil;
    sc->currentDrawable = nil;
    free(sc);
}

#endif
