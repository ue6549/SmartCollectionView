import React, { useState, useCallback, useEffect, useMemo, useRef, startTransition } from 'react';
import { requireNativeComponent, ViewStyle, NativeSyntheticEvent, View } from 'react-native';
import { SmartCollectionItemWrapper } from './SmartCollectionItemWrapper';

// JS Debug logging - separate from native logs
const SCV_JS_DEBUG = false; // Enable JS debug logs
const SCV_JS_FLICKER_DEBUG = true; // Enable flicker diagnostics
const SCV_JS_RENDER_DEBUG = false; // Enable render tracking
const SCV_JS_STATE_DEBUG = false; // Enable state change tracking
const SCV_JS_SEQ_DEBUG = false; // Enable sequence/ordering debug
const SCV_JS_HIERARCHY_DEBUG = false; // Reduced now that single-window is default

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
  jsMargin?: number;                  // Small JS hysteresis margin around overscan (single-window mode)
  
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
  jsMargin = 1,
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
  const estimatedSizeCacheRef = useRef(new Map<number, {width: number; height: number}>());
  
  const lastSeqIdRef = useRef<number>(-1);
  const lastBatchIdRef = useRef<number>(-1); // Track last batch ID for ordering
  
  // Instrumentation: Track render causes (only if enabled)
  const renderCountRef = SCV_JS_RENDER_DEBUG ? useRef(0) : null;
  const lastRenderReasonRef = SCV_JS_RENDER_DEBUG ? useRef<string>('initial') : null;
  
  // Reset when data changes
  useEffect(() => {
    setRenderedIndices([]);
    lastSeqIdRef.current = -1;
    lastBatchIdRef.current = -1;
    estimatedSizeCacheRef.current.clear();
  }, [data]); // Changed from data.length to data reference
  
  // Instrumentation: Track render causes (only if enabled)
  useEffect(() => {
    estimatedSizeCacheRef.current.clear();
  }, [getItemSize]);
  
  // Instrumentation: Track render causes (only if enabled)
  useEffect(() => {
    if (!SCV_JS_RENDER_DEBUG || !renderCountRef || !lastRenderReasonRef) return;
    renderCountRef.current++;
    SCVJSRenderLog(`Render #${renderCountRef.current} - Reason: ${lastRenderReasonRef.current}`);
  });
  
  // Handle native update indices (new primary event)
  const handleUpdateIndices = useCallback((event: NativeSyntheticEvent<UpdateIndicesEvent>) => {
    const { 
      bufferRange, 
      overscanRange,
      batchId,
      sequenceId,
      reasonCode,
      scrollOffset,
      viewportSize,
      scrollVelocity,
    } = event.nativeEvent;
    const [start, end] = bufferRange;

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

    if (SCV_JS_SEQ_DEBUG) {
      SCVJSLog(`Applying seq=${sequenceId}, batch=${batchId}, reason=${reasonCode}, buffer=[${start}, ${end}], overscan=[${overscanRange[0]}, ${overscanRange[1]}], velocity=(${scrollVelocity.x.toFixed(1)}, ${scrollVelocity.y.toFixed(1)}) offset=(${scrollOffset.x.toFixed(1)}, ${scrollOffset.y.toFixed(1)}) viewport=(${viewportSize.width}x${viewportSize.height})`);
    }

    // Single-window: overscan ± jsMargin
    const [overscanStart, overscanEnd] = overscanRange;
    const jsStart = Math.max(0, overscanStart - jsMargin);
    const jsEnd = Math.min(data.length - 1, overscanEnd + jsMargin);
    const nextRendered: number[] = [];
    for (let i = jsStart; i <= jsEnd; i++) {
      nextRendered.push(i);
    }

    if (SCV_JS_SEQ_DEBUG || SCV_JS_DEBUG) {
      SCVJSLog(
        `SingleWindow apply seq=${sequenceId}, reason=${reasonCode}, overscan=[${overscanStart},${overscanEnd}], jsMargin=${jsMargin}, renderWindow=[${jsStart},${jsEnd}] (${nextRendered.length} items)`,
      );
    }

    startTransition(() => {
      setRenderedIndices(prev => {
        if (prev.length === nextRendered.length && prev.every((v, i) => v === nextRendered[i])) {
          return prev;
        }
        return nextRendered;
      });
    });
  }, [data.length, jsMargin]);
  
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
        const activationState: 'active' | 'placeholder' = 'active';
        
        const children = renderItem({ item, index });
        
        // Get estimated size for this index (kept for consistency, though placeholders are removed)
        const itemEstimatedSize = getEstimatedItemSize(index);
        
        return (
          <SmartCollectionItemWrapper
            key={key} // Use keyExtractor result, NOT index
            itemKey={key}
            index={index}
            activationState={activationState}
            estimatedSize={itemEstimatedSize}
          >
            {children}
          </SmartCollectionItemWrapper>
        );
      });
  }, [renderedIndices, data, keyExtractor, renderItem, getEstimatedItemSize]);
  
  // Log summary of what's being rendered
  useEffect(() => {
    if (itemsToRender.length > 0) {
      const activeCount = itemsToRender.length;
      const placeholderCount = 0;
      SCVJSLog(`=== Render Summary ===`);
      SCVJSLog(`Total itemsToRender: ${itemsToRender.length}`);
      SCVJSLog(`  → active: ${activeCount}`);
      SCVJSLog(`  → placeholder: ${placeholderCount}`);
      SCVJSLog(`renderedIndices: [${renderedIndices.join(', ')}]`);
    }
  }, [itemsToRender.length, renderedIndices]);
  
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

