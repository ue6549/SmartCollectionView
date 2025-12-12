import React, { useState, useCallback, useEffect, useMemo, useRef, startTransition } from 'react';
import { requireNativeComponent, ViewStyle, NativeSyntheticEvent, View } from 'react-native';
import { SmartCollectionItemWrapper } from './SmartCollectionItemWrapper';

// JS Debug logging - separate from native logs
const SCV_JS_DEBUG = false; // Enable JS debug logs
const SCV_JS_FLICKER_DEBUG = false; // Enable flicker diagnostics
const SCV_JS_RENDER_DEBUG = false; // Enable render tracking
const SCV_JS_STATE_DEBUG = false; // Enable state change tracking
const SCV_JS_SEQ_DEBUG = false; // Enable sequence/ordering debug
const SCV_JS_HIERARCHY_DEBUG = true; // Investigation: track state updates that may cause view hierarchy changes

// Sticky eviction tuning (JS-side)
const JS_EVICTION_DELAY_MS = 150; // time-based hysteresis before eviction
const JS_EVICTION_MARGIN_ITEMS = 2; // distance-based hysteresis beyond buffer
const JS_FLICKER_WINDOW_MS = 200; // window to flag unmount/remount flicker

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

const SCVJSHierarchyLog = (message: string, ...args: any[]) => {
  if (SCV_JS_HIERARCHY_DEBUG) {
    console.log(`[SCVJS-Hierarchy] ${message}`, ...args);
  }
};

// Module-level constant for default estimated size (stable reference for React.memo)
const FLAT_LIST_DEFAULT_SIZE = { width: 50, height: 50 };

interface RequestItemsEvent {
  indices: number[];
}

interface UpdateIndicesEvent {
  requestedIndices: number[];
  activationMapDelta: Record<number, 'active' | 'placeholder'>; // Delta (only changed indices)
  bufferRange: [number, number]; // [start, end] inclusive
  overscanRange: [number, number]; // [start, end] inclusive
  visibleRange: [number, number]; // [start, end] inclusive
  batchId: number; // Monotonic batch ID for ordering
  sequenceId: number; // Monotonic sequence ID for range emissions
  reasonCode: string; // Reason emitted by native (diagnostic)
  scrollOffset: { x: number; y: number };
  viewportSize: { width: number; height: number };
  scrollVelocity: { x: number; y: number };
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
  defaultItemSize?: {width: number, height: number};
  
  // Events
  onRequestItems?: (event: NativeSyntheticEvent<RequestItemsEvent>) => void;
  onUpdateIndices?: (event: NativeSyntheticEvent<UpdateIndicesEvent>) => void;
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
  /**
   * Render function for each item.
   * 
   * @recommendation For optimal performance, wrap your row component in React.memo:
   * 
   * ```tsx
   * const Row = React.memo(({ item, index }) => {
   *   return <YourRowComponent item={item} />;
   * });
   * 
   * const renderItem = useCallback(
   *   ({ item, index }) => <Row item={item} index={index} />,
   *   [] // or with stable dependencies
   * );
   * ```
   * 
   * This ensures that even if SmartCollectionView recreates element references,
   * your row component won't re-render unnecessarily.
   */
  renderItem: (info: {item: any, index: number}) => React.ReactElement;
  keyExtractor: (item: any, index: number) => string; // Required: stable identity for items
  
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
  /**
   * Default size for all items.
   * Used as fallback when getItemSize is not provided or returns null.
   * This is the uniform size applied to every item by default.
   */
  defaultItemSize?: {width: number, height: number};
  /**
   * Per-index sizing function (follows FlatList's getItemLayout pattern).
   * Called for each item to get its estimated size.
   * Return null to use defaultItemSize for that item.
   * 
   * @param item - The data item at this index
   * @param index - The index of the item
   * @returns Size object or null to use default
   */
  getItemSize?: (item: any, index: number) => {width: number, height: number} | null;
  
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
  keyExtractor,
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
  defaultItemSize = {width: 100, height: 80},
  getItemSize,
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
  
  // Cache for per-index getItemSize results (ensures stable references for React.memo)
  const estimatedSizeCacheRef = useRef(new Map<number, {width: number, height: number}>());
  const mountedSetRef = useRef<Set<number>>(new Set());
  const pendingEvictionsRef = useRef<Map<number, number>>(new Map());
  const lastUnmountRef = useRef<Map<number, number>>(new Map());
  const lastSeqIdRef = useRef<number>(-1);
  const lastBatchIdRef = useRef<number>(-1); // Track last batch ID for ordering
  const visibleRangeRef = useRef<[number, number]>([0, -1]);
  
  // Instrumentation: Track activation flips per index (only if enabled)
  const activationFlipCounts = SCV_JS_FLICKER_DEBUG 
    ? useRef<Map<number, { count: number; lastFlip: number; flips: number[]; lastState: 'active' | 'placeholder' | null }>>(new Map())
    : null;
  
  // Instrumentation: Track render causes (only if enabled)
  const renderCountRef = SCV_JS_RENDER_DEBUG ? useRef(0) : null;
  const lastRenderReasonRef = SCV_JS_RENDER_DEBUG ? useRef<string>('initial') : null;
  
  // Reset when data changes
  useEffect(() => {
    setRenderedIndices([]);
    setActivationStates({});
    estimatedSizeCacheRef.current.clear(); // Clear size cache when data changes
    mountedSetRef.current.clear();
    pendingEvictionsRef.current.clear();
    lastUnmountRef.current.clear();
    lastSeqIdRef.current = -1;
    lastBatchIdRef.current = -1;
    visibleRangeRef.current = [0, -1];
    if (SCV_JS_FLICKER_DEBUG && activationFlipCounts) {
      activationFlipCounts.current.clear();
    }
  }, [data]); // Changed from data.length to data reference
  
  // Clear size cache when getItemSize prop changes
  useEffect(() => {
    estimatedSizeCacheRef.current.clear();
  }, [getItemSize]);
  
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
      visibleRange,
      batchId,
      sequenceId,
      reasonCode,
      scrollOffset,
      viewportSize,
      scrollVelocity,
    } = event.nativeEvent;
    const [start, end] = bufferRange;
    const [visibleStart, visibleEnd] = visibleRange;
    const now = Date.now();

    // Sequence ordering (primary guard)
    if (lastSeqIdRef.current >= sequenceId) {
      if (SCV_JS_SEQ_DEBUG) {
        SCVJSLog(`Ignoring out-of-order seq ${sequenceId} (last seq=${lastSeqIdRef.current}, reason=${reasonCode})`);
      }
      return;
    }
    lastSeqIdRef.current = sequenceId;

    // Batch ordering (secondary guard)
    if (lastBatchIdRef.current >= batchId) {
      if (SCV_JS_SEQ_DEBUG) {
        SCVJSLog(`Ignoring out-of-order batch ${batchId} (last batch=${lastBatchIdRef.current}, seq=${sequenceId})`);
      }
      return;
    }
    lastBatchIdRef.current = batchId;
    visibleRangeRef.current = visibleRange;
    if (SCV_JS_SEQ_DEBUG) {
      SCVJSLog(`Applying seq=${sequenceId}, batch=${batchId}, reason=${reasonCode}, buffer=[${start}, ${end}], visible=[${visibleStart}, ${visibleEnd}], velocity=(${scrollVelocity.x.toFixed(1)}, ${scrollVelocity.y.toFixed(1)}) offset=(${scrollOffset.x.toFixed(1)}, ${scrollOffset.y.toFixed(1)}) viewport=(${viewportSize.width}x${viewportSize.height})`);
    }

    // Instrumentation: Track state change reason (only if enabled)
    if (SCV_JS_RENDER_DEBUG && lastRenderReasonRef) {
      lastRenderReasonRef.current = 'batched state update from onUpdateIndices';
    }

    const mounted = mountedSetRef.current;
    const pendingEvictions = pendingEvictionsRef.current;
    const lastUnmounts = lastUnmountRef.current;

    const evictionStart = Math.max(0, start - JS_EVICTION_MARGIN_ITEMS);
    const evictionEnd = end + JS_EVICTION_MARGIN_ITEMS;
    const hasVisibleRange = visibleStart <= visibleEnd;

    // Promote additions from buffer/requested into mounted set
    const promoteIndex = (idx: number) => {
      if (!mounted.has(idx)) {
        const lastUnmountAt = lastUnmounts.get(idx);
        if (lastUnmountAt && now - lastUnmountAt <= JS_FLICKER_WINDOW_MS) {
          SCVJSFlickerLog(`Flicker candidate: index ${idx} remounted within ${now - lastUnmountAt}ms (reason=${reasonCode}, seq=${sequenceId})`);
        }
      }
      mounted.add(idx);
      pendingEvictions.delete(idx);
    };

    for (let i = start; i <= end; i++) {
      promoteIndex(i);
    }
    requestedIndices.forEach(promoteIndex);
    
    // Sticky eviction: only remove when outside buffer+margin for delay AND not visible
    for (const idx of Array.from(mounted)) {
      const inBuffer = idx >= start && idx <= end;
      const inVisible = hasVisibleRange && idx >= visibleStart && idx <= visibleEnd;
      if (inBuffer || inVisible) {
        pendingEvictions.delete(idx);
        continue;
      }

      const pendingSince = pendingEvictions.get(idx);
      if (!pendingSince) {
        pendingEvictions.set(idx, now);
        continue;
      }

      const withinMargin = idx >= evictionStart && idx <= evictionEnd;
      if (withinMargin) {
        continue;
      }

      if (now - pendingSince >= JS_EVICTION_DELAY_MS) {
        mounted.delete(idx);
        pendingEvictions.delete(idx);
        lastUnmounts.set(idx, now);
      }
    }

    const nextRendered = Array.from(mounted)
      .filter(i => (i >= evictionStart && i <= evictionEnd) || (hasVisibleRange && i >= visibleStart && i <= visibleEnd))
      .filter(i => i >= 0 && i < data.length)
      .sort((a, b) => a - b);

    // INVESTIGATION: Log state update that will trigger React reconciliation
    SCVJSHierarchyLog(`📤 State update starting: seq=${sequenceId}, reason=${reasonCode}, nextRendered=[${nextRendered.slice(0, 5).join(',')}${nextRendered.length > 5 ? '...' : ''}] (${nextRendered.length} items), deltaKeys=[${Object.keys(activationMapDelta).join(',')}]`);

    // BATCH STATE UPDATES: Use startTransition to batch both state updates together
    // This reduces renders by ~50% by combining both updates into a single render cycle
    startTransition(() => {
      setRenderedIndices(prev => {
        if (prev.length === nextRendered.length && prev.every((v, i) => v === nextRendered[i])) {
          SCVJSHierarchyLog(`📥 renderedIndices: NO CHANGE (${prev.length} items)`);
          return prev;
        }
        // Find what changed
        const added = nextRendered.filter(i => !prev.includes(i));
        const removed = prev.filter(i => !nextRendered.includes(i));
        SCVJSHierarchyLog(`📥 renderedIndices: CHANGED - added=[${added.join(',')}], removed=[${removed.join(',')}], total: ${prev.length} -> ${nextRendered.length}`);
        if (SCV_JS_DEBUG) {
          const prevStr = [...prev].join(',');
          const nextStr = nextRendered.join(',');
          SCVJSLog(`renderedIndices changed: [${prevStr}] -> [${nextStr}]`);
        }
        return nextRendered;
      });

      // Step 3: Delta merge for activationStates (only update changed indices, keep only mounted)
      setActivationStates(prev => {
        // Start with all existing states (preserve everything)
        const next = { ...prev };
        
        // Apply delta (only changed indices) but only if still mounted
        for (const [k, v] of Object.entries(activationMapDelta)) {
          const idx = Number(k);
          if (mounted.has(idx)) {
            next[idx] = v as 'active' | 'placeholder';
          }
        }
        
        // Prune for indices that are no longer mounted
        for (const i of Object.keys(next).map(Number)) {
          if (!mounted.has(i)) {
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
          // Find activation changes
          const flippedToActive = Object.entries(activationMapDelta).filter(([k, v]) => v === 'active' && prev[Number(k)] !== 'active').map(([k]) => k);
          const flippedToPlaceholder = Object.entries(activationMapDelta).filter(([k, v]) => v === 'placeholder' && prev[Number(k)] !== 'placeholder').map(([k]) => k);
          SCVJSHierarchyLog(`📥 activationStates: CHANGED - flipped to active=[${flippedToActive.join(',')}], flipped to placeholder=[${flippedToPlaceholder.join(',')}], total active=${finalActive.length}, placeholder=${finalPlaceholder.length}`);
          SCVJSLog(`activationStates changed: ${nextKeys.length} total (active: ${finalActive.length}, placeholder: ${finalPlaceholder.length})`);
          SCVJSStateLog(`activationStates update: ${nextKeys.length} indices, bufferRange=[${start}, ${end}]`);
          return next;
        }
        SCVJSHierarchyLog(`📥 activationStates: NO CHANGE`);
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
  // CRITICAL: Must return stable object references for React.memo to work
  // Caches per-index results from getItemSize function
  const getEstimatedItemSize = useCallback((index: number): {width: number, height: number} => {
    // Check per-index cache first
    if (estimatedSizeCacheRef.current.has(index)) {
      return estimatedSizeCacheRef.current.get(index)!;
    }
    
    // Try per-index sizing function first
    if (getItemSize && index >= 0 && index < data.length) {
      const perIndexSize = getItemSize(data[index], index);
      if (perIndexSize) {
        // Cache per-index result to ensure stable reference
        estimatedSizeCacheRef.current.set(index, perIndexSize);
        return perIndexSize;
      }
    }
    
    // Fall back to defaultItemSize (stable from props) or internal default
    return defaultItemSize ?? FLAT_LIST_DEFAULT_SIZE;
  }, [getItemSize, defaultItemSize, data]);

  // Render items using keyExtractor for stable identity
  // React.memo on SmartCollectionItemWrapper will prevent re-renders when props haven't changed
  const itemsToRender = useMemo(() => {
    return renderedIndices
      .filter(index => index >= 0 && index < data.length)
      .map(index => {
        const item = data[index];
        const key = keyExtractor(item, index); // Use keyExtractor for stable identity
        const activationState = activationStates[index] || 'placeholder';
        
        // Only call renderItem for active items
        // React.memo on consumer's row component should handle optimization
        const children = activationState === 'active' 
          ? renderItem({ item, index })
          : null;
        
        // Get estimated size for this index (for placeholder sizing)
        const itemEstimatedSize = getEstimatedItemSize(index);
        
        return (
          <SmartCollectionItemWrapper
            key={key} // Use keyExtractor result, NOT index
            index={index}
            activationState={activationState}
            estimatedSize={itemEstimatedSize}
          >
            {children}
          </SmartCollectionItemWrapper>
        );
      });
  }, [renderedIndices, activationStates, data, keyExtractor, renderItem, getEstimatedItemSize]);
  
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
  
  // Convert getItemSize to object for native (native only accepts object)
  // Use first item's size or defaultItemSize as representative value
  const nativeDefaultItemSize = useMemo(() => {
    if (getItemSize && data.length > 0) {
      const firstItemSize = getItemSize(data[0], 0);
      if (firstItemSize) {
        return firstItemSize;
      }
    }
    return defaultItemSize ?? FLAT_LIST_DEFAULT_SIZE;
  }, [getItemSize, defaultItemSize, data]);
  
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
    defaultItemSize: nativeDefaultItemSize,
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

