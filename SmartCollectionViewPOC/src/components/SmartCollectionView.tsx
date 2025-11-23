import React, { useState, useCallback, useEffect } from 'react';
import { requireNativeComponent, ViewStyle, NativeSyntheticEvent, View } from 'react-native';
import { SmartCollectionItemWrapper } from './SmartCollectionItemWrapper';

// JS Debug logging - separate from native logs
const SCV_JS_DEBUG = false; // Enable JS debug logs

const SCVJSLog = (message: string, ...args: any[]) => {
  if (SCV_JS_DEBUG) {
    console.log(`[SCVJS] ${message}`, ...args);
  }
};

interface RequestItemsEvent {
  indices: number[];
}

interface UpdateIndicesEvent {
  requestedIndices: number[];
  activationMap: Record<number, 'active' | 'placeholder'>;
  bufferRange: [number, number]; // [start, end] inclusive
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
  
  // Reset when data changes
  useEffect(() => {
    setRenderedIndices([]);
    setActivationStates({});
  }, [data.length]);
  
  // Handle native update indices (new primary event)
  const handleUpdateIndices = useCallback((event: NativeSyntheticEvent<UpdateIndicesEvent>) => {
    const { requestedIndices, activationMap, bufferRange } = event.nativeEvent;
    const [start, end] = bufferRange;

    // Change detection: Only update state if values actually changed
    setRenderedIndices(prev => {
      const next = new Set(prev);
      // Add all indices from activationMap (these are all indices in buffer range)
      Object.keys(activationMap).forEach(key => {
        const idx = parseInt(key, 10);
        if (idx >= start && idx <= end) {
          next.add(idx);
        }
      });
      // Also add requested indices (in case they're not in activationMap yet)
      requestedIndices.forEach(i => next.add(i));
      // Prune indices outside bufferRange
      const result = Array.from(next).filter(i => i >= start && i <= end).sort((a, b) => a - b);
      
      // Only update if changed
      const prevStr = prev.sort((a, b) => a - b).join(',');
      const resultStr = result.join(',');
      if (prevStr !== resultStr) {
        SCVJSLog(`renderedIndices changed: [${prevStr}] -> [${resultStr}]`);
        return result;
      }
      return prev; // No change, return previous to prevent re-render
    });

    // Update activationStates: prune outside buffer, merge new states
    setActivationStates(prev => {
      const pruned: Record<number, 'active' | 'placeholder'> = {};
      // Keep only states within buffer range
      Object.keys(prev).forEach(key => {
        const idx = typeof key === 'string' ? parseInt(key, 10) : key;
        if (idx >= start && idx <= end) {
          pruned[idx] = prev[idx];
        }
      });
      // Merge new activation states (activationMap contains all indices in buffer range)
      const merged: Record<number, 'active' | 'placeholder'> = { ...pruned };
      Object.keys(activationMap).forEach(key => {
        const idx = typeof key === 'string' ? parseInt(key, 10) : key;
        if (idx >= start && idx <= end) {
          merged[idx] = activationMap[key as any];
        }
      });
      
      // Only update if changed
      const prevStr = JSON.stringify(prev);
      const mergedStr = JSON.stringify(merged);
      if (prevStr !== mergedStr) {
        const mergedKeys = Object.keys(merged).map(k => parseInt(k, 10)).sort((a, b) => a - b);
        const finalActive = mergedKeys.filter(idx => merged[idx] === 'active');
        const finalPlaceholder = mergedKeys.filter(idx => merged[idx] === 'placeholder');
        SCVJSLog(`activationStates changed: ${mergedKeys.length} total (active: ${finalActive.length}, placeholder: ${finalPlaceholder.length})`);
        return merged;
      }
      return prev; // No change, return previous to prevent re-render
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
  const itemsToRender = renderedIndices
    .filter(index => index >= 0 && index < data.length)
    .map(index => {
      const activationState = activationStates[index] || 'placeholder';
      
      // Only call renderItem for active indices
      // For placeholders, pass null - SmartCollectionItemWrapper will handle it
      const item = activationState === 'active' 
        ? renderItem({ item: data[index], index })
        : null;
      
      // Get estimated size for this index (for placeholder sizing)
      const itemEstimatedSize = getEstimatedItemSize(index);
      
      // Reduced logging - only log on first render or when state changes
      // (Removed per-item logging to reduce verbosity)
      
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
