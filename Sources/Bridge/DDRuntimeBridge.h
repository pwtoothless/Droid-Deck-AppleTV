#ifndef DD_RUNTIME_BRIDGE_H
#define DD_RUNTIME_BRIDGE_H

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, DDGraphicsBackendSelection) {
    DDGraphicsBackendSelectionNone = 0,
    DDGraphicsBackendSelectionOpenGLAngle = 1,
    DDGraphicsBackendSelectionVulkanMoltenVK = 2,
    DDGraphicsBackendSelectionMetalNative = 3
};

@interface DDLaunchOutcome : NSObject
@property (nonatomic, readonly) BOOL ok;
@property (nonatomic, readonly) int32_t exitCode;
@property (nonatomic, readonly) uint64_t instructionsExecuted;
@property (nonatomic, readonly) uint64_t guestMemoryBytes;
@property (nonatomic, readonly) BOOL isDotNetAssembly;
@property (nonatomic, copy, readonly) NSString *graphicsBackendName;
@property (nonatomic, copy, readonly) NSString *statusMessage;
@end

@interface DDRuntimeBridge : NSObject

- (instancetype)initWithSandboxRoot:(NSString *)sandboxRoot;
- (void)mapDrivePrefix:(NSString *)windowsPrefix toDarwinPath:(NSString *)darwinPath;

- (void)updateGamepadAtIndex:(uint32_t)index
                     buttons:(uint16_t)buttons
                 leftTrigger:(uint8_t)leftTrigger
                rightTrigger:(uint8_t)rightTrigger
                     thumbLX:(int16_t)thumbLX
                     thumbLY:(int16_t)thumbLY
                     thumbRX:(int16_t)thumbRX
                     thumbRY:(int16_t)thumbRY;

- (BOOL)loadGraphicsBackend:(DDGraphicsBackendSelection)selection
                      layer:(nullable CAMetalLayer *)layer
                      width:(uint32_t)width
                     height:(uint32_t)height
                      error:(NSError **)error;

- (void)unloadGraphicsBackend;
- (DDGraphicsBackendSelection)activeGraphicsBackend;

- (BOOL)renderTestFrameWithBackend:(DDGraphicsBackendSelection)selection
                             layer:(nullable CAMetalLayer *)layer
                             width:(uint32_t)width
                            height:(uint32_t)height
                               red:(float)red
                             green:(float)green
                              blue:(float)blue
                             error:(NSError **)error;

- (DDLaunchOutcome *)launchPEData:(NSData *)peData
                          backend:(DDGraphicsBackendSelection)backend
                            layer:(nullable CAMetalLayer *)layer
                            width:(uint32_t)width
                           height:(uint32_t)height
                  maxInstructions:(uint64_t)maxInstructions;

- (DDLaunchOutcome *)launchDotNetAssemblyAtPath:(NSString *)assemblyPath
                                   bclDirectory:(nullable NSString *)bclDirectory
                                        backend:(DDGraphicsBackendSelection)backend
                                          layer:(nullable CAMetalLayer *)layer
                                          width:(uint32_t)width
                                         height:(uint32_t)height;

- (BOOL)runMonoSelfTest:(NSError **)error;

+ (nullable NSData *)decompressSteamChunk:(NSData *)decryptedData
                             expectedSize:(uint32_t)expectedSize
                          expectedAdler32:(uint32_t)expectedAdler32
                                    error:(NSError **)error;

+ (uint32_t)steamAdler32:(NSData *)data;
+ (uint64_t)processResidentMemoryBytes;

@end

NS_ASSUME_NONNULL_END

#endif
