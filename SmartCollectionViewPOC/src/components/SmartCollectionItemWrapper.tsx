import React, { memo } from 'react';
import { requireNativeComponent } from 'react-native';

// JS Debug logging
const SCV_JS_DEBUG = false;

const SCVJSLog = (message: string, ...args: any[]) => {
  if (SCV_JS_DEBUG) {
    console.log(`[SCVJS] ${message}`, ...args);
  }
};

interface SmartCollectionItemNativeProps {
  index: number;
  activationState: 'active' | 'placeholder';
  children?: React.ReactNode;
  style?: any;
}

const NativeItem = requireNativeComponent<SmartCollectionItemNativeProps>('SmartCollectionItem');

export const SmartCollectionItemWrapper = memo(function SmartCollectionItemWrapper({ 
  index, 
  activationState, 
  children,
  estimatedSize,
  itemKey,
}: {
  index: number;
  activationState: 'active' | 'placeholder';
  children?: React.ReactNode;
  estimatedSize: { width: number; height: number };
  itemKey: string;
}) {
  return (
    <NativeItem 
      index={index} 
      activationState={activationState}
      style={{ position: 'absolute', width: estimatedSize.width, height: estimatedSize.height }}
    >
      {children}
    </NativeItem>
  );
}, (prevProps, nextProps) => {
  // Custom comparison: only re-render if props actually changed
  // Note: We don't compare children because renderItem creates new element references
  // on every render, which would break memoization. React's key-based reconciliation
  // ensures the correct children are rendered even if we skip this comparison.
  return (
    prevProps.index === nextProps.index &&
    prevProps.itemKey === nextProps.itemKey &&
    prevProps.activationState === nextProps.activationState &&
    prevProps.estimatedSize.width === nextProps.estimatedSize.width &&
    prevProps.estimatedSize.height === nextProps.estimatedSize.height
  );
});

