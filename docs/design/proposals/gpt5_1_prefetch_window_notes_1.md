## Prefetch Window & Layout Warm-Up (Future Idea)

- Native `rangeToRequest` / bufferRange can act as a **wider prefetch window** than `renderWindow` (overscan), used only on the native side to (a) trigger data prefetch for indices likely to be needed soon and (b) optionally precompute layout when we have reliable early size information (e.g., from `getItemSize` or metadata).
- JS virtualization continues to use only `renderWindow + jsMargin` for `renderedIndices`; the prefetch window is a future optimization layer that does **not** change the JS rendering contract.


