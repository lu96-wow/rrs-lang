# modules/ — interface and protocol streams

Implemented:

- `interface.rkt`: `module-interface`; concrete macro exports; provide-spec
  macro resolution (`macro`, `rename-out`, `prefix-out`, `except-out`,
  `all-defined-out`, `all-from-out`).
- `require-spec.rkt`: require parsing/resolution for the macro space;
  `require-spec-may-import-macro?`; macro import conflict detection.
- `protocol.rkt`: explicit `link-protocol` / `protocol-entry` aggregation for
  `layout-bind` / `bind-rt-entry`.

Still planned:

- `graph.rkt`: runtime value/type graph; macro graph is currently discovered by
  `driver/expand-program.rkt`.

Rules:

- A provider's interface is fixed before a dependent's language declaration
  pass.
- A macro-only require does not create a runtime init edge.
- `interface` macro bindings are in-memory transformers; serialization waits
  for boot-0/boot-1.
