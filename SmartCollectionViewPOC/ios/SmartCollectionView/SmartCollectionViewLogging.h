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
#define SCV_LOG_DEBUG_MEMORY 0   // Memory leak debugging logs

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
#else
    // Release builds - all logs disabled
    #define SCVLog(fmt, ...)
    #define SCVManagerLog(fmt, ...)
    #define SCVShadowLog(fmt, ...)
    #define SCVReusePoolLog(fmt, ...)
    #define SCVMemoryLog(fmt, ...)
#endif

