# rt/ — language consumer

rt consumer: consume syntax + interface; declare types/functions/globals and binders; parse/typecheck; fill value/type signatures.

No language-specific code may be called from `compiler/syntax/`.


## Implemented

- `declare.rkt`: consumes the expanded syntax stream and imports; collects
  `struct` / `layout-struct`, `define-var`, `define-fun`, and surface `define`;
  parses type expressions; creates module-level value/type bindings; returns
  `rt-declarations`.
- `provide.rkt`: resolves rt `provide` specs into value/type export tables.
- `scope.rkt`: local binder scope pass for `define-fun` formals, `let`,
  block-local `define-var`, and `lambda`; installs local value bindings in the
  common scope tables.
- `parse.rkt`: body parser.  Consumes annotated syntax and declarations;
  builds `rt-module` with `define-fun` / `define-var` / expression nodes.
  Supports field/index/get-addr/sizeof/offsetof/array-bytes, load/store,
  conversions, lambda-ptr/call, layout-addr/size/align, and asm blocks.
- `prelude.rkt`: rt language prelude macros selected by module `lang`.  `cond`
  expands to `if` / `begin` / typed `let`; test-only clauses and `=>`
  (via `lambda-ptr-call`) evaluate the test once.
- `typecheck.rkt`: fills expression front-end types and performs all
  unify/join/return/primitive checks on `type->check-core`.  `addr` remains an
  independent front-end type but shares b64's `bnum(64,#f)` check core.
- `optimize.rkt`: post-typecheck constant folding for pure primitive
  applications, including `sizeof` / `alignof` / `offsetof` / `array-bytes`.
  Constant `cond` tests therefore become literal booleans.
- `flow.rkt` / `core-cfg.rkt`: ANF flow blocks plus structure, reachability,
  definite-assignment, full-path-return and tail shape checks.  Constant
  `if`/`cond` branches become jumps and dead blocks are pruned before BIR.
- `driver/analyze-program.rkt` uses these to fill the interface, annotate rt
  bodies, parse, typecheck, build runtime order, and detect value/type cycles.

Not implemented yet:

- surface `trap`;
- scheme / layout consumers.

`layout-bind` / `bind-rt-entry` target checks are implemented in
`driver/analyze-program.rkt` using the declaration tables.


## BIR

`compiler/bir/lower-rt.rkt` consumes the checked `rt-module` and produces BIR.
It was copied from the historical snapshot and re-pointed at
`compiler/lang/rt/api.rkt`.  `compiler/bir` also contains `bir-cfg`, `slot-regs` and
`verify`.


## Example parity

All single-module `examples/rt/*.rt` now compile through
`compiler/driver/program.rkt` and run in QEMU with the historical serial output
(`alloc` A, `array` abc, `asm` A, `asm-global` AB,
`asm-coalesce` B, `count` D, `lambda-ptr` 6;5, `mem` B, `scope-order` AB,
`tail` A, `width` 4q92A). 跨 asm temp 已删除；asm 块之间不共享 vreg。  `app.rt` and `uart-bind.rt` multi-module programs
also run.
