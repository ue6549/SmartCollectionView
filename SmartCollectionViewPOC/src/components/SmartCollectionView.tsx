import React, { useState, useCallback, useEffect, useMemo, useRef, startTransition } from 'react';
import { requireNativeComponent, ViewStyle, NativeSyntheticEvent, View } from 'react-native';
import { SmartCollectionItemWrapper } from './SmartCollectionItemWrapper';

// JS Debug logging - separate from native logs
const SCV_JS_DEBUG = false; // Enable JS debug logs
const SCV_JS_FLICKER_DEBUG = true; // Enable flicker diagnostics
const SCV_JS_RENDER_DEBUG = true; // Enable render tracking
const SCV_JS_STATE_DEBUG = true; // Enable state change tracking

const SCVJSLog = (message: string, ...args: any[]) => {
  if (SCV_JS_DEBUG) {
    console.log(`[SCVJS] ${message}`, ...args);
  }
};

const SCVJSFlickerLog = (message: string, ...args: any[]) => {
  if (SCV_JS_FLICKER_DEBUG) {
    console.warn(`[SCVJS-Flicker] ${message}`, ...args);
  }
};

const SCVJSRenderLog = (message: string, ...args: any[]) => {
  if (SCV_JS_RENDER_DEBUG) {
    console.log(`[SCVJS-Render] ${message}`, ...args);
  }
};

const SCVJSStateLog = (message: string, ...args: any[]) => {
  if (SCV_JS_STATE_DEBUG) {
    console.log(`[SCVJS-State] ${message}`, ...args);
  }
};

interface RequestItemsEvent {
  indices: number[];
}

interface UpdateIndicesEvent {
  requestedIndices: number[];
  activationMapDelta: Record<number, 'active' | 'placeholder'>; // Delta (only changed indices)
  bufferRange: [number, number]; // [start, end] inclusive
  overscanRange: [number, number]; // [start, end] inclusive
  batchId: number; // Monotonic batch ID for ordering
}

interface VisibleRangeChangeEvent {
  first: number;
  last: number;
}

interface ScrollEvent {
  contentOffset: { x: number; y: number };
  contentSize: { width: number; height: number };
  layoutMeasurement: { width: number; height: number };
}

interface SmartCollectionViewNativeProps {
  children?: React.ReactNode;
  
  // Virtualization controls
  totalItemCount?: number;
  initialNumToRender?: number;
  maxToRenderPerBatch?: number;
  overscanCount?: number;
  overscanLength?: number;
  shadowBufferMultiplier?: number; // Multiplier for request range beyond mount range (default: 2.0)
  initialMaxToRenderPerBatch?: number; // Optional: override maxToRenderPerBatch during initial mount
  initialOverscanCount?: number; // Optional: override overscanCount during initial mount
  initialOverscanLength?: number; // Optional: override overscanLength during initial mount
  initialShadowBufferMultiplier?: number; // Optional: override shadowBufferMultiplier during initial mount
  visibleRangeScrollThreshold?: number; // Threshold for invalidating visibleRange cache (default: 20px)
  
  // Layout
  horizontal?: boolean;
  estimatedItemSize?: {width: number, height: number};
  
  // Events
  onRequestItems?: (event: NativeSyntheticEvent<RequestItemsEvent>) => void;
  onVisibleRangeChange?: (event: NativeSyntheticEvent<VisibleRangeChangeEvent>) => void;
  onScroll?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onScrollBeginDrag?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onScrollEndDrag?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onMomentumScrollBegin?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onMomentumScrollEnd?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onScrollEndDecelerating?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  
  style?: ViewStyle;
}

interface SmartCollectionViewProps {
  data: any[];
  renderItem: (info: {item: any, index: number}) => React.ReactElement;
  
  // Virtualization controls
  initialNumToRender?: number;        // Default: 10
  maxToRenderPerBatch?: number;       // Default: 10
  overscanCount?: number;             // Items before/after viewport, default: 5
  overscanLength?: number;            // Alternative: in screen widths/heights, default: 1.0
  shadowBufferMultiplier?: number;    // Multiplier for request range beyond mount range, default: 2.0
  initialMaxToRenderPerBatch?: number; // Optional: override maxToRenderPerBatch during initial mount
  initialOverscanCount?: number;      // Optional: override overscanCount during initial mount
  initialOverscanLength?: number;     // Optional: override overscanLength during initial mount
  initialShadowBufferMultiplier?: number; // Optional: override shadowBufferMultiplier during initial mount
  visibleRangeScrollThreshold?: number; // Threshold for invalidating visibleRange cache (default: 20px)
  
  // Layout
  horizontal?: boolean;
  estimatedItemSize?: {width: number, height: number};
  
  // Events
  onRequestItems?: (event: NativeSyntheticEvent<RequestItemsEvent>) => void;
  onVisibleRangeChange?: (event: NativeSyntheticEvent<VisibleRangeChangeEvent>) => void;
  onScroll?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onScrollBeginDrag?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onScrollEndDrag?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onMomentumScrollBegin?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onMomentumScrollEnd?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  onScrollEndDecelerating?: (event: NativeSyntheticEvent<ScrollEvent>) => void;
  
  // Comparison mode
  useFlatList?: boolean;              // Toggle for performance comparison
  
  style?: ViewStyle;
}

const SmartCollectionViewNative = requireNativeComponent<SmartCollectionViewNativeProps>('SmartCollectionView');

const SmartCollectionView: React.FC<SmartCollectionViewProps> = ({
  data,
  renderItem,
  initialNumToRender = 2,
  maxToRenderPerBatch = 1,
  overscanCount = 1,
  overscanLength = 2,
  shadowBufferMultiplier = 2.0,
  initialMaxToRenderPerBatch,
  initialOverscanCount,
  initialOverscanLength,
  initialShadowBufferMultiplier,
  visibleRangeScrollThreshold,
  horizontal = true,
  estimatedItemSize = {width: 100, height: 80},
  useFlatList = false,
  onRequestItems,
  onVisibleRangeChange,
  onScroll,
  onScrollBeginDrag,
  onScrollEndDrag,
  onMomentumScrollBegin,
  onMomentumScrollEnd,
  onScrollEndDecelerating,
  style,
  ...props
}) => {
  // Initialize rendered indices - scheduler-driven (starts empty)
  const [renderedIndices, setRenderedIndices] = useState<number[]>([]);
  const [activationStates, setActivationStates] = useState<Record<number, 'active' | 'placeholder'>>({});
  
  // Phase 3: Children cache - cache renderItem results to prevent element recreation
  // Key: `${index}:${item.id}` (or `${index}:${item}` if no id) to handle item updates
  const childrenCacheRef = useRef(new Map<string, React.ReactElement>());
  
  // Clear cache when data or renderItem changes to ensure fresh renders
  useEffect(() => {
    childrenCacheRef.current.clear();
  }, [data, renderItem]);
  
  // Instrumentation: Track activation flips per index (only if enabled)
  const activationFlipCounts = SCV_JS_FLICKER_DEBUG 
    ? useRef<Map<number, { count: number; lastFlip: number; flips: number[]; lastState: 'active' | 'placeholder' | null }>>(new Map())
    : null;
  
  // Instrumentation: Track render causes (only if enabled)
  const renderCountRef = SCV_JS_RENDER_DEBUG ? useRef(0) : null;
  const lastRenderReasonRef = SCV_JS_RENDER_DEBUG ? useRef<string>('initial') : null;
  const lastBatchIdRef = useRef<number>(-1); // Track last batch ID for ordering
  
  // Reset when data changes
  useEffect(() => {
    setRenderedIndices([]);
    setActivationStates({});
    // Phase 3: Clear children cache when data length changes
    childrenCacheRef.current.clear();
    if (SCV_JS_FLICKER_DEBUG && activationFlipCounts) {
      activationFlipCounts.current.clear();
    }
  }, [data.length]);
  
  // Instrumentation: Track render causes (only if enabled)
  useEffect(() => {
    if (!SCV_JS_RENDER_DEBUG || !renderCountRef || !lastRenderReasonRef) return;
    renderCountRef.current++;
    SCVJSRenderLog(`Render #${renderCountRef.current} - Reason: ${lastRenderReasonRef.current}`);
  });
  
  // Instrumentation: Track activation state flips (only if enabled)
  useEffect(() => {
    if (!SCV_JS_FLICKER_DEBUG || !activationFlipCounts) return;
    
    Object.entries(activationStates).forEach(([idxStr, state]) => {
      const idx = Number(idxStr);
      const now = Date.now();
      const record = activationFlipCounts.current.get(idx) || { 
        count: 0, 
        lastFlip: 0, 
        flips: [], 
        lastState: null 
      };
      
      // Only track if state actually changed
      if (record.lastState !== null && record.lastState !== state) {
        const timeSinceLastFlip = now - record.lastFlip;
        record.flips.push(timeSinceLastFlip);
        // Keep only last 10 flips
        if (record.flips.length > 10) record.flips.shift();
        
        // Calculate flips per second
        if (record.flips.length >= 2) {
          const avgTimeBetweenFlips = record.flips.reduce((a, b) => a + b, 0) / record.flips.length;
          const flipsPerSecond = 1000 / avgTimeBetweenFlips;
          
          if (flipsPerSecond > 2) {
            SCVJSFlickerLog(`Index ${idx} flipping >2/sec (${flipsPerSecond.toFixed(2)} flips/sec, ${record.flips.length} samples)`);
          }
        }
        
        record.count++;
      }
      
      record.lastFlip = now;
      record.lastState = state;
      activationFlipCounts.current.set(idx, record);
    });
  }, [activationStates]);
  
  // Handle native update indices (new primary event)
  const handleUpdateIndices = useCallback((event: NativeSyntheticEvent<UpdateIndicesEvent>) => {
    const { 
      requestedIndices, 
      activationMapDelta,
      bufferRange, 
      overscanRange,
      batchId
    } = event.nativeEvent;
    const [start, end] = bufferRange;

    // Ignore out-of-order events using batchId
    if (lastBatchIdRef.current >= batchId) {
      SCVJSLog(`Ignoring out-of-order batch ${batchId} (last: ${lastBatchIdRef.current})`);
      return;
    }
    lastBatchIdRef.current = batchId;

    // Instrumentation: Track state change reason (only if enabled)
    if (SCV_JS_RENDER_DEBUG && lastRenderReasonRef) {
      lastRenderReasonRef.current = 'batched state update from onUpdateIndices';
    }
    
    // BATCH STATE UPDATES: Use startTransition to batch both state updates together
    // This reduces renders by ~50% by combining both updates into a single render cycle
    startTransition(() => {
      // Step 3: Additive merge for renderedIndices (add all indices in bufferRange)
      // Phase 2: Stable array reference - return same array if contents are identical
      setRenderedIndices(prev => {
        const next = new Set(prev);
        // CRITICAL: Add ALL indices in bufferRange, not just requestedIndices
        // requestedIndices may be limited by maxToRenderPerBatch, but we need to
        // render all indices in the bufferRange for proper virtualization
        for (let i = start; i <= end; i++) {
          next.add(i);
        }
        // Also add requested indices (in case they're outside bufferRange - shouldn't happen but be safe)
        requestedIndices.forEach(i => next.add(i));
        // Prune indices outside bufferRange
        const result = Array.from(next).filter(i => i >= start && i <= end).sort((a, b) => a - b);
        
        // Phase 2: Stable reference check - compare arrays element-by-element
        // Return same array reference if contents are identical to prevent itemsToRender recalculation
        if (prev.length === result.length && prev.every((v, i) => v === result[i])) {
          // Contents are identical, return same reference to prevent unnecessary recalculation
          return prev;
        }
        
        // Contents changed, log and return new array
        const prevStr = prev.sort((a, b) => a - b).join(',');
        const resultStr = result.join(',');
        SCVJSLog(`renderedIndices changed: [${prevStr}] -> [${resultStr}]`);
        return result;
      });

      // Step 3: Delta merge for activationStates (only update changed indices)
      setActivationStates(prev => {
        // Start with all existing states (preserve everything)
        const next = { ...prev };
        
        // Apply delta (only changed indices)
        for (const [k, v] of Object.entries(activationMapDelta)) {
          const idx = Number(k);
          if (idx >= start && idx <= end) {
            next[idx] = v as 'active' | 'placeholder';
          }
        }
        
        // Prune for indices outside bufferRange only
        for (const i of Object.keys(next).map(Number)) {
          if (i < start || i > end) {
            delete next[i];
          }
        }
        
        // Only update if changed
        const prevStr = JSON.stringify(prev);
        const nextStr = JSON.stringify(next);
        if (prevStr !== nextStr) {
          const nextKeys = Object.keys(next).map(k => Number(k)).sort((a, b) => a - b);
          const finalActive = nextKeys.filter(idx => next[idx] === 'active');
          const finalPlaceholder = nextKeys.filter(idx => next[idx] === 'placeholder');
          SCVJSLog(`activationStates changed: ${nextKeys.length} total (active: ${finalActive.length}, placeholder: ${finalPlaceholder.length})`);
          SCVJSStateLog(`activationStates update: ${nextKeys.length} indices, bufferRange=[${start}, ${end}]`);
          return next;
        }
        return prev; // No change, return previous to prevent re-render
      });
    });
  }, []);
  
  // Handle native request for more items (backward compatibility)
  const handleRequestItems = useCallback((event: NativeSyntheticEvent<RequestItemsEvent>) => {
    const { indices } = event.nativeEvent;
    setRenderedIndices(prev => {
      const newSet = new Set([...prev, ...indices]);
      return Array.from(newSet).sort((a, b) => a - b);
    });
    
    // Call user's handler if provided
    if (onRequestItems) {
      onRequestItems(event);
    }
  }, [onRequestItems]);
  
  // Helper to get estimated size for an index
  const getEstimatedItemSize = useCallback((index: number): {width: number, height: number} => {
    // FlatList default: 50x50 if nothing provided
    const flatListDefault = { width: 50, height: 50 };
    
    if (!estimatedItemSize) {
      return flatListDefault;
    }
    
    // If it's a function, call it with item and index
    if (typeof estimatedItemSize === 'function') {
      if (index >= 0 && index < data.length) {
        return estimatedItemSize(data[index], index);
      }
      return flatListDefault;
    }
    
    // If it's an object, use it directly
    return estimatedItemSize;
  }, [estimatedItemSize, data]);

  // Only render items whose indices are in renderedIndices
  // Use SmartCollectionItemWrapper with activationState
  // IMPORTANT: Only call renderItem for active indices to avoid creating component trees for placeholders
  // Phase 3: Memoize with children cache to prevent element recreation when only activationStates change
  const itemsToRender = useMemo(() => {
    return renderedIndices
      .filter(index => index >= 0 && index < data.length)
      .map(index => {
        const activationState = activationStates[index] || 'placeholder';
        
        // Phase 3: Use children cache to reuse element references for unchanged items
        let item: React.ReactElement | null = null;
        if (activationState === 'active') {
          const dataItem = data[index];
          // Cache key: index + item.id (or item reference if no id) to handle item updates
          // This ensures cache is invalidated when item data changes
          const cacheKey = `${index}:${dataItem?.id ?? dataItem}`;
          
          // Check cache first
          if (!childrenCacheRef.current.has(cacheKey)) {
            // Cache miss: create new element and cache it
            const newElement = renderItem({ item: dataItem, index });
            childrenCacheRef.current.set(cacheKey, newElement);
            item = newElement;
          } else {
            // Cache hit: reuse existing element reference
            item = childrenCacheRef.current.get(cacheKey)!;
          }
        } else {
          // Placeholder: no children needed, SmartCollectionItemWrapper will render placeholder
          // Optional: could cache placeholder elements too, but not necessary
        }
        
        // Get estimated size for this index (for placeholder sizing)
        const itemEstimatedSize = getEstimatedItemSize(index);
        
        return (
          <SmartCollectionItemWrapper
            key={index}
            index={index}
            activationState={activationState}
            estimatedItemSize={itemEstimatedSize}
          >
            {item}
          </SmartCollectionItemWrapper>
        );
      });
  }, [renderedIndices, activationStates, data, renderItem, getEstimatedItemSize]);
  
  // Log summary of what's being rendered
  useEffect(() => {
    if (itemsToRender.length > 0) {
      const activeCount = itemsToRender.filter((_, i) => {
        const idx = renderedIndices[i];
        return activationStates[idx] === 'active';
      }).length;
      const placeholderCount = itemsToRender.length - activeCount;
      SCVJSLog(`=== Render Summary ===`);
      SCVJSLog(`Total itemsToRender: ${itemsToRender.length}`);
      SCVJSLog(`  → active: ${activeCount}`);
      SCVJSLog(`  → placeholder: ${placeholderCount}`);
      SCVJSLog(`renderedIndices: [${renderedIndices.join(', ')}]`);
    }
  }, [itemsToRender.length, renderedIndices, activationStates]);
  
  const nativeProps: SmartCollectionViewNativeProps = {
    totalItemCount: data.length,
    initialNumToRender,
    maxToRenderPerBatch,
    overscanCount,
    overscanLength,
    shadowBufferMultiplier,
    ...(initialMaxToRenderPerBatch !== undefined && { initialMaxToRenderPerBatch }),
    ...(initialOverscanCount !== undefined && { initialOverscanCount }),
    ...(initialOverscanLength !== undefined && { initialOverscanLength }),
    ...(initialShadowBufferMultiplier !== undefined && { initialShadowBufferMultiplier }),
    ...(visibleRangeScrollThreshold !== undefined && { visibleRangeScrollThreshold }),
    horizontal,
    estimatedItemSize,
    onRequestItems: handleRequestItems,
    onUpdateIndices: handleUpdateIndices,
    onVisibleRangeChange,
    onScroll,
    onScrollBeginDrag,
    onScrollEndDrag,
    onMomentumScrollBegin,
    onMomentumScrollEnd,
    onScrollEndDecelerating,
    style,
    ...props,
  };
  
  return (
    <SmartCollectionViewNative {...nativeProps}>
      {itemsToRender}
    </SmartCollectionViewNative>
  );
};

export default SmartCollectionView;
