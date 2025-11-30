import React, { memo } from 'react';
import { requireNativeComponent, View, ActivityIndicator, StyleSheet } from 'react-native';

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
}

const NativeItem = requireNativeComponent<SmartCollectionItemNativeProps>('SmartCollectionItem');

export const SmartCollectionItemWrapper = memo(function SmartCollectionItemWrapper({ 
  index, 
  activationState, 
  children,
  estimatedItemSize
}: {
  index: number;
  activationState: 'active' | 'placeholder';
  children?: React.ReactNode;
  estimatedItemSize: { width: number; height: number };
}) {
  const willRenderChildren = activationState === 'active';
  
  // Reduced logging - removed per-item logging to reduce verbosity
  // Only log if needed for debugging specific issues
  
  // Placeholder component with visible background, gradient effect, and spinner
  // Using multiple layers to create a subtle gradient effect without external dependencies
  const placeholderContent = (
    <View style={[styles.placeholderContainer, { width: estimatedItemSize.width, height: estimatedItemSize.height }]}>
      {/* Base background */}
      <View style={styles.placeholderBackground} />
      {/* Gradient effect using overlay layers */}
      <View style={styles.gradientOverlay1} />
      <View style={styles.gradientOverlay2} />
      {/* Spinner */}
      <ActivityIndicator size="small" color="#999" style={styles.spinner} />
    </View>
  );
  
  return (
    <NativeItem 
      index={index} 
      activationState={activationState}
      style={{ position: 'absolute' }}
    >
      {willRenderChildren ? children : placeholderContent}
    </NativeItem>
  );
}, (prevProps, nextProps) => {
  // Custom comparison: only re-render if props actually changed
  return (
    prevProps.index === nextProps.index &&
    prevProps.activationState === nextProps.activationState &&
    prevProps.estimatedItemSize.width === nextProps.estimatedItemSize.width &&
    prevProps.estimatedItemSize.height === nextProps.estimatedItemSize.height &&
    prevProps.children === nextProps.children
  );
});

const styles = StyleSheet.create({
  placeholderContainer: {
    position: 'relative',
    overflow: 'hidden',
  },
  placeholderBackground: {
    position: 'absolute',
    top: 0,
    left: 0,
    right: 0,
    bottom: 0,
    backgroundColor: '#f5f5f5', // Light gray base background
  },
  gradientOverlay1: {
    position: 'absolute',
    top: 0,
    left: 0,
    right: 0,
    height: '50%',
    backgroundColor: '#e8e8e8', // Darker gray for gradient effect
    opacity: 0.3,
  },
  gradientOverlay2: {
    position: 'absolute',
    bottom: 0,
    left: 0,
    right: 0,
    height: '30%',
    backgroundColor: '#ffffff', // Light overlay
    opacity: 0.2,
  },
  spinner: {
    position: 'absolute',
    top: '50%',
    left: '50%',
    marginTop: -10, // Half of spinner size (20/2)
    marginLeft: -10,
    zIndex: 10, // Ensure spinner is on top
  },
});

