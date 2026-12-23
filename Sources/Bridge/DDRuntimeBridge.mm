#import "DDRuntimeBridge.h"
#include "dd_graphics_loader.h"
#include "dd_wine.h"

#import <mach/mach.h>

@implementation DDLaunchOutcome
- (instancetype)initWithResult:(DDWineLaunchResult)res {
    self = [super init];
    if (self) {
        _ok = res.ok;
        _exitCode = res.exit_code;
        _instructionsExecuted = res.instructions_executed;
        _guestMemoryBytes = res.guest_memory_bytes;
        _isDotNetAssembly = res.is_dotnet_assembly;
        _graphicsBackendName = [NSString stringWithUTF8String:res.graphics_backend_name] ?: @"None";
        _statusMessage = [NSString stringWithUTF8String:res.status_message] ?: @"";
    }
    return self;
}
@end

@implementation DDRuntimeBridge {
    DDWineHost *_host;
}

static DDGraphicsBackendKind to_c_backend(DDGraphicsBackendSelection selection) {
    switch (selection) {
        case DDGraphicsBackendSelectionOpenGLAngle:
            return DD_GFX_BACKEND_OPENGL_ANGLE;
        case DDGraphicsBackendSelectionVulkanMoltenVK:
            return DD_GFX_BACKEND_VULKAN_MOLTENVK;
        case DDGraphicsBackendSelectionMetalNative:
            return DD_GFX_BACKEND_METAL_NATIVE;
        case DDGraphicsBackendSelectionNone:
        default:
            return DD_GFX_BACKEND_NONE;
    }
}

static DDGraphicsBackendSelection from_c_backend(DDGraphicsBackendKind kind) {
    switch (kind) {
        case DD_GFX_BACKEND_OPENGL_ANGLE:
            return DDGraphicsBackendSelectionOpenGLAngle;
        case DD_GFX_BACKEND_VULKAN_MOLTENVK:
            return DDGraphicsBackendSelectionVulkanMoltenVK;
        case DD_GFX_BACKEND_METAL_NATIVE:
            return DDGraphicsBackendSelectionMetalNative;
        case DD_GFX_BACKEND_NONE:
        default:
            return DDGraphicsBackendSelectionNone;
    }
}

- (instancetype)initWithSandboxRoot:(NSString *)sandboxRoot {
    self = [super init];
    if (self) {
        NSString *frameworksDir = NSBundle.mainBundle.privateFrameworksPath;
        if (frameworksDir.length > 0) {
            dd_graphics_set_search_dir(frameworksDir.UTF8String);
        }
        _host = dd_wine_host_create(sandboxRoot.UTF8String);
    }
    return self;
}

- (void)dealloc {
    if (_host) {
        dd_wine_host_destroy(_host);
        _host = NULL;
    }
}

- (void)mapDrivePrefix:(NSString *)windowsPrefix toDarwinPath:(NSString *)darwinPath {
    if (!_host) return;
    dd_wine_host_map_drive(_host, windowsPrefix.UTF8String, darwinPath.UTF8String);
}

- (void)updateGamepadAtIndex:(uint32_t)index
                     buttons:(uint16_t)buttons
                 leftTrigger:(uint8_t)leftTrigger
                rightTrigger:(uint8_t)rightTrigger
                     thumbLX:(int16_t)thumbLX
                     thumbLY:(int16_t)thumbLY
                     thumbRX:(int16_t)thumbRX
                     thumbRY:(int16_t)thumbRY {
    if (!_host) return;
    DDGamepadState state = {
        .buttons = buttons,
        .left_trigger = leftTrigger,
        .right_trigger = rightTrigger,
        .thumb_lx = thumbLX,
        .thumb_ly = thumbLY,
        .thumb_rx = thumbRX,
        .thumb_ry = thumbRY
    };
    dd_wine_host_set_gamepad(_host, index, state);
}

- (BOOL)loadGraphicsBackend:(DDGraphicsBackendSelection)selection
                      layer:(nullable CAMetalLayer *)layer
                      width:(uint32_t)width
                     height:(uint32_t)height
                      error:(NSError **)error {
    char errBuf[512] = {0};
    DDGraphicsDispatch dispatch{};
    BOOL ok = dd_graphics_load_backend(
        to_c_backend(selection),
        (__bridge void *)layer,
        width,
        height,
        &dispatch,
        errBuf,
        sizeof(errBuf)
    );
    if (!ok && error) {
        NSString *msg = [NSString stringWithUTF8String:errBuf] ?: @"Failed to load graphics backend";
        *error = [NSError errorWithDomain:@"DDGraphicsLoader" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
    }
    return ok;
}

- (void)unloadGraphicsBackend {
    dd_graphics_unload_backend();
}

- (DDGraphicsBackendSelection)activeGraphicsBackend {
    return from_c_backend(dd_graphics_active_backend());
}

- (BOOL)renderTestFrameWithBackend:(DDGraphicsBackendSelection)selection
                             layer:(nullable CAMetalLayer *)layer
                             width:(uint32_t)width
                            height:(uint32_t)height
                               red:(float)red
                             green:(float)green
                              blue:(float)blue
                             error:(NSError **)error {
    char errBuf[512] = {0};
    BOOL ok = dd_wine_host_render_test_frame(
        _host,
        to_c_backend(selection),
        (__bridge void *)layer,
        width,
        height,
        red,
        green,
        blue,
        errBuf,
        sizeof(errBuf)
    );
    if (!ok && error) {
        NSString *msg = [NSString stringWithUTF8String:errBuf] ?: @"Render test frame failed";
        *error = [NSError errorWithDomain:@"DDWineHost" code:2 userInfo:@{NSLocalizedDescriptionKey: msg}];
    }
    return ok;
}

- (DDLaunchOutcome *)launchPEData:(NSData *)peData
                          backend:(DDGraphicsBackendSelection)backend
                            layer:(nullable CAMetalLayer *)layer
                            width:(uint32_t)width
                           height:(uint32_t)height
                  maxInstructions:(uint64_t)maxInstructions {
    DDWineLaunchResult res = dd_wine_host_launch_pe(
        _host,
        (const uint8_t *)peData.bytes,
        (size_t)peData.length,
        to_c_backend(backend),
        (__bridge void *)layer,
        width,
        height,
        maxInstructions
    );
    return [[DDLaunchOutcome alloc] initWithResult:res];
}

+ (uint64_t)processResidentMemoryBytes {
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count);
    if (kr != KERN_SUCCESS) {
        return 0;
    }
    return (uint64_t)vmInfo.phys_footprint;
}

@end
