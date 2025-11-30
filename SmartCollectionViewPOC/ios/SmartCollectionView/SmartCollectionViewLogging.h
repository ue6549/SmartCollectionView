//
// SmartCollectionViewLogging.h
// Centralized logging macros for SmartCollectionView
//

#import <Foundation/Foundation.h>
#import <React/RCTLog.h>

// Log type flags - enable/disable specific log types
// Set to 1 to enable, 0 to disable
#define SCV_LOG_GENERAL 0        // General SCV logs
#define SCV_LOG_MANAGER 0        // Manager logs
#define SCV_LOG_SHADOW 0         // Shadow view logs
#define SCV_LOG_REUSE_POOL 0     // Reuse pool logs
#define SCV_LOG_DEBUG_MEMORY 1   // Memory leak debugging logs (enabled for cache debugging)

// Flicker diagnosis log types - ENABLED for instrumentation
#define SCV_LOG_FLICKER 1        // Flicker-specific diagnostics
#define SCV_LOG_RENDER 1         // Render/re-render tracking
#define SCV_LOG_FRAME 1          // Frame update tracking
#define SCV_LOG_STATE 1          // State change tracking
#define SCV_LOG_PERF 1           // Performance markers
#define SCV_LOG_VISIBLE_RANGE 1  // VisibleRange calculation debugging

#ifdef DEBUG
    // General SCV logs
    #if SCV_LOG_GENERAL
        #define SCVLog(fmt, ...) NSLog(@"[SCV] " fmt, ##__VA_ARGS__)
    #else
        #define SCVLog(fmt, ...)
    #endif
    
    // Manager logs
    #if SCV_LOG_MANAGER
        #define SCVManagerLog(fmt, ...) RCTLogInfo(@"[SCVManager] " fmt, ##__VA_ARGS__)
    #else
        #define SCVManagerLog(fmt, ...)
    #endif
    
    // Shadow view logs
    #if SCV_LOG_SHADOW
        #define SCVShadowLog(fmt, ...) NSLog(@"[SCVShadow] " fmt, ##__VA_ARGS__)
    #else
        #define SCVShadowLog(fmt, ...)
    #endif
    
    // Reuse pool logs
    #if SCV_LOG_REUSE_POOL
        #define SCVReusePoolLog(fmt, ...) NSLog(@"[SCVReusePool] " fmt, ##__VA_ARGS__)
    #else
        #define SCVReusePoolLog(fmt, ...)
    #endif
    
    // Memory leak debugging logs (NEW - for buffer range and unmounting debugging)
    #if SCV_LOG_DEBUG_MEMORY
        #define SCVMemoryLog(fmt, ...) NSLog(@"[SCVMemory] " fmt, ##__VA_ARGS__)
    #else
        #define SCVMemoryLog(fmt, ...)
    #endif
    
    // Flicker diagnosis logs
    #if SCV_LOG_FLICKER
        #define SCVFlickerLog(fmt, ...) NSLog(@"[SCVFlicker] " fmt, ##__VA_ARGS__)
    #else
        #define SCVFlickerLog(fmt, ...)
    #endif
    
    // Render tracking logs
    #if SCV_LOG_RENDER
        #define SCVRenderLog(fmt, ...) NSLog(@"[SCVRender] " fmt, ##__VA_ARGS__)
    #else
        #define SCVRenderLog(fmt, ...)
    #endif
    
    // Frame update logs
    #if SCV_LOG_FRAME
        #define SCVFrameLog(fmt, ...) NSLog(@"[SCVFrame] " fmt, ##__VA_ARGS__)
    #else
        #define SCVFrameLog(fmt, ...)
    #endif
    
    // State change logs
    #if SCV_LOG_STATE
        #define SCVStateLog(fmt, ...) NSLog(@"[SCVState] " fmt, ##__VA_ARGS__)
    #else
        #define SCVStateLog(fmt, ...)
    #endif
    
    // Performance marker logs
    #if SCV_LOG_PERF
        #define SCVPerfLog(fmt, ...) NSLog(@"[SCVPerf] " fmt, ##__VA_ARGS__)
    #else
        #define SCVPerfLog(fmt, ...)
    #endif
    
    // VisibleRange calculation logs
    #if SCV_LOG_VISIBLE_RANGE
        #define SCVVisibleRangeLog(fmt, ...) NSLog(@"[SCVVisibleRange] " fmt, ##__VA_ARGS__)
    #else
        #define SCVVisibleRangeLog(fmt, ...)
    #endif
#else
    // Release builds - all logs disabled
    #define SCVLog(fmt, ...)
    #define SCVManagerLog(fmt, ...)
    #define SCVShadowLog(fmt, ...)
    #define SCVReusePoolLog(fmt, ...)
    #define SCVMemoryLog(fmt, ...)
    #define SCVFlickerLog(fmt, ...)
    #define SCVRenderLog(fmt, ...)
    #define SCVFrameLog(fmt, ...)
    #define SCVStateLog(fmt, ...)
    #define SCVPerfLog(fmt, ...)
    #define SCVVisibleRangeLog(fmt, ...)
#endif

