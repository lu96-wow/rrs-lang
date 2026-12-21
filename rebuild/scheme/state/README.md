# rebuild/scheme/state

Layer S3 typed facade for scheme state / boundary / layout.

## Files

- `records.rkt` — typed records (layout tables/ABI layout, boundary manifest/entry,
  runtime helper entry, function metadata, live-map/code-desc/case-desc,
  global roots, app-args table, world boot desc). Records never store compat
  tagged-list envelopes.
- `api.rkt` — public facade: compat converters, manifest validation (core
  diagnostics, never raises), deterministic layout derivation, boot wrappers,
  facet registration, and pass-through wrappers for lowering/state helpers.
- `views.rkt` — deterministic `sexp` / `summary` views for all S3 facets.
- `runtime/` — byte-identical copies of the scheme state `.rt` runtime modules
  from `compat/scheme/state/runtime/` (including generated `state-abi.rt`).

## Runtime source paths

`scheme-runtime-source-parts` is the canonical 19-module manifest (same logical
relative parts as compat `runtime-sources.rkt`). `scheme-runtime-source-paths`
maps it to the new rebuild layout:

- rt runtime `.rt` (`rt/runtime/*.rt`) -> `compat/rt/runtime/*.rt` (single frozen
  copy; no duplicate under `rebuild/rt/runtime`);
- scheme runtime `.rt` -> `rebuild/scheme/runtime/*.rt` (copied byte-identical);
- scheme state runtime `.rt` -> `rebuild/scheme/state/runtime/*.rt` (copied
  byte-identical).

Every returned path exists when the argument is the `rebuild` root (or the
repository root containing `rebuild/`).

## Facets registered

- `(program, scheme/boundary-manifest)` -> `scheme-boundary-manifest`
- `(program, scheme/runtime-helpers)` -> `(listof scheme-runtime-helper-entry)`
- `(world, scheme/abi-layout)` -> `scheme-abi-layout`
- `(module, scheme/global-roots)` -> `scheme-global-roots`
- `(function, scheme/live-map)` -> `(listof scheme-live-map-desc)`
- `(function, scheme/code-desc)` -> `scheme-code-desc`
- `(function, scheme/case-desc)` -> `scheme-case-desc`
