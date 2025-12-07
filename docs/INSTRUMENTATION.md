# Flicker Diagnosis Instrumentation

## Overview
Comprehensive instrumentation system for diagnosing flickering issues in SmartCollectionView. All instrumentation is disabled by default to avoid performance impact.

## Log Types

### Native Logs (SmartCollectionViewLogging.h)

All native logs are controlled by flags in `SmartCollectionViewLogging.h`:

- `SCV_LOG_FLICKER` (default: 0) - Flicker-specific diagnostics
  - Batch completeness checks
  - Content size change frequency
  - Invalid frame detection
  
- `SCV_LOG_RENDER` (default: 0) - Render/re-render tracking
  - Component render counts
  - Render causes
  
- `SCV_LOG_FRAME` (default: 0) - Frame update tracking
  - Rapid frame update detection (>10 updates in 1 second)
  - Zero/negative frame detection
  
- `SCV_LOG_STATE` (default: 0) - State change tracking
  - Activation state changes
  - Rendered indices changes
  
- `SCV_LOG_PERF` (default: 0) - Performance markers
  - Performance timing data

### JS Logs (SmartCollectionView.tsx)

All JS logs are controlled by constants in `SmartCollectionView.tsx`:

- `SCV_JS_FLICKER_DEBUG` (default: false) - Flicker diagnostics
  - Activation flip rate tracking (>2 flips/sec warning)
  
- `SCV_JS_RENDER_DEBUG` (default: false) - Render tracking
  - Render count and reasons
  
- `SCV_JS_STATE_DEBUG` (default: false) - State change tracking
  - State update logging

## Instrumentation Features

### 1. Activation Flip Counter (JS)
- Tracks activation state changes per index
- Calculates flips per second
- Warns when >2 flips/sec detected
- Stores last 10 flip timings per index

**Location:** `SmartCollectionView.tsx` - `useEffect` hook tracking `activationStates`

**Enable:** Set `SCV_JS_FLICKER_DEBUG = true`

### 2. Frame Update Tracking (Native)
- Tracks frame update timestamps per index
- Detects rapid frame updates (>10 in 1 second)
- Detects invalid frames (zero/negative dimensions or positions)

**Location:** `SmartCollectionView.m` - `trackFrameUpdateForIndex:frame:`

**Enable:** Set `SCV_LOG_FRAME = 1`

### 3. Batch Completeness Checker (Native)
- Verifies that `activationMap` includes all overscan indices
- Warns if any overscan indices are missing from batch

**Location:** `SmartCollectionViewScheduler.m` - `requestItemsIfNeeded`

**Enable:** Set `SCV_LOG_FLICKER = 1`

### 4. Content Size Change Tracker (Native)
- Tracks content size change frequency
- Warns if content size changes >5 times in <1 second
- Logs width/height changes

**Location:** `SmartCollectionView.m` - `trackContentSizeChange`

**Enable:** Set `SCV_LOG_FLICKER = 1`

### 5. Render Tracking (JS)
- Tracks total render count
- Tracks render reason (what caused the render)
- Logs render events

**Location:** `SmartCollectionView.tsx` - `useEffect` hooks

**Enable:** Set `SCV_JS_RENDER_DEBUG = true`

### 6. State Change Tracking (JS)
- Logs activation state updates
- Logs rendered indices updates
- Tracks buffer range changes

**Location:** `SmartCollectionView.tsx` - `handleUpdateIndices`

**Enable:** Set `SCV_JS_STATE_DEBUG = true`

## Usage

### Enable All Flicker Diagnostics

**Native (SmartCollectionViewLogging.h):**
```objective-c
#define SCV_LOG_FLICKER 1
#define SCV_LOG_FRAME 1
```

**JS (SmartCollectionView.tsx):**
```typescript
const SCV_JS_FLICKER_DEBUG = true;
```

### Enable Render Tracking

**Native:**
```objective-c
#define SCV_LOG_RENDER 1
```

**JS:**
```typescript
const SCV_JS_RENDER_DEBUG = true;
```

### Enable State Change Tracking

**Native:**
```objective-c
#define SCV_LOG_STATE 1
```

**JS:**
```typescript
const SCV_JS_STATE_DEBUG = true;
```

## What to Look For

### High Activation Flip Rate
- **Symptom:** `[SCVJS-Flicker] Index X flipping >2/sec`
- **Cause:** Rapid overscan/placeholder state changes
- **Fix:** Add hysteresis to overscan boundaries

### Rapid Frame Updates
- **Symptom:** `[SCVFrame] Index X: N frame updates in <1s`
- **Cause:** Frame being updated too frequently
- **Fix:** Increase frame update tolerance or debounce

### Invalid Frames
- **Symptom:** `[SCVFlicker] Index X: Invalid frame`
- **Cause:** Zero/negative dimensions or positions
- **Fix:** Ensure estimated sizes are non-zero

### Missing Overscan Indices
- **Symptom:** `[SCVFlicker] Batch omits N overscan indices`
- **Cause:** activationMap missing indices that should be active
- **Fix:** Ensure native scheduler includes all overscan indices

### Content Size Thrashing
- **Symptom:** `[SCVFlicker] ContentSize changed N times in <1s`
- **Cause:** Content size updating too frequently
- **Fix:** Add threshold to content size updates

## Performance Impact

All instrumentation is disabled by default. When enabled:
- **Minimal impact:** Logging only (no data collection)
- **Low impact:** Frame tracking, state tracking (lightweight counters)
- **Medium impact:** Activation flip tracking (requires per-index state)

To minimize impact, enable only the specific log types needed for diagnosis.

