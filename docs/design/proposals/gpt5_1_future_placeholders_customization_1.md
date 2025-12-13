## Future: Placeholders & Transition Customization

- In the simplified SCV core, we **do not use placeholders** for virtualization; rows are either rendered or not based on `renderWindow + jsMargin`. In a future phase, we can add an opt‑in API for **customizable placeholders and transitions** (skeleton styles, fade/slide between placeholder and real content, per‑row control) implemented entirely inside row components, without re‑introducing a global placeholder state machine that drives mount/unmount.


