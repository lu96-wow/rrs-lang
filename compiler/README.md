# compiler/ — 0019 three-stream front-end

Clean rebuild of the front end described in
`design/changes/0019-three-stream-frontend.md`.

The previous implementation is archived in git:

```
git show archive/pre-three-stream:compiler/api.rkt
```

`compiler/` is intentionally independent of the archived compiler.  Do not add a `profile`
callback that lets the common expander call a language parser/type checker.
The boundary is data:

```text
read
  -> common expander
       -> syntax-stream
       -> interface-stream
       -> protocol-stream
  -> scheme / rt / asm / layout consumers
```

## Current state

Implemented:

- `common/`: copied from the historical snapshot; language-neutral scope,
  syntax, key, type, module-symbol, hash/graph helpers.
- `common/source.rkt`: source provenance (`loc` / `origin` / `parent`),
  carried by core-expr, flow, BIR, machine, and code positions.
- `common/check-type.rkt`: check-time core projection and equality.  Front-end
  types (`addr`, struct labels, lambda signatures) remain distinct; `addr` and
  `b64` share the same bnum check core.
- `syntax/reader.rkt`: copied; text -> syntax.
- `syntax/phase1-env.rkt`, `syntax/eval.rkt`, `syntax/prim.rkt`,
  `syntax/syntax-pattern.rkt`, `syntax/syntax-rules.rkt`,
  `syntax/syntax-case.rkt`: copied; phase-1 macro language.
- `syntax/env.rkt`: new language-neutral phase-0 environment.  Phase 0 only
  knows the module protocol and `define-syntax`; phase 1 keeps the Scheme-like
  macro language.
- `syntax/prelude.rkt`: phase-0 installation is restricted to
  `define-syntax` / `define-syntax/override`; language sugar stays out of the
  common expander.
- `syntax/expand.rkt`: new generic macro expander.  It expands macros in
  arbitrary s-expression positions, handles module protocol, and leaves all
  language forms untouched.
- `modules/interface.rkt`: macro exports, provide-spec resolution,
  `module-interface`.
- `modules/require-spec.rkt`: require-spec parsing, macro-space resolution,
  `require-spec-may-import-macro?`.
- `modules/protocol.rkt`: explicit `link-protocol` / `protocol-entry`
  aggregation.
- `driver/expand-program.rkt`: expand-driven module graph, on-demand provider
  expansion, macro import installation, macro-cycle detection, deterministic
  expansion order.
- `tests/generic-expand-test.rkt`, `tests/expand-program-test.rkt`: first
  vertical slices.
- `lang/rt/declare.rkt`: first language consumer slice.  It consumes the
  syntax stream, collects rt declarations, parses type expressions, and
  creates module-level bindings.
- `lang/rt/provide.rkt`: rt value/type export resolution.
- `lang/rt/scope.rkt`: rt local binder scopes (`define-fun` formals, `let`,
  block-local `define-var`, `lambda`).
- `lang/rt/parse.rkt`: rt body parser (core forms, field/index, get-addr,
  load/store, conversions, lambda-ptr, layout-addr, asm).
- `lang/rt/prelude.rkt`: rt prelude macro data (`cond`), installed by `lang`
  through the common expander's prelude-scope mechanism.
- `lang/rt/typecheck.rkt`: rt typechecker slice.
- `lang/rt/optimize.rkt`: constant folding after typecheck (pure primitives,
  `sizeof` family); constant `cond`/`if` tests are eliminated before BIR.
- `lang/rt/flow.rkt` / `core-cfg.rkt`: flow blocks, reachability, definite
  assignment, full-path return and tail-shape checks.
- `bir/`: BIR lower/verify/CFG/slot-regs copied from the historical snapshot,
  re-pointed at `compiler/lang/rt`.
- `machine/`: BIR -> flat positions, CFG liveness and live intervals; BIR slot
  allocation uses machine intervals.
- `asm-region/`: per-asm region local validation/liveness/colouring; `vasm/`
  connects each `i-asm` to it and rewrites vregs to physical registers.
- `vasm/`, `layout/`, `backend/`: BIR slot allocation, asm elaboration and
  flat-image generation are exercised by `rt-vasm-test`, `rt-asm-ext-test`,
  `machine-test` and `image-test`.
- `driver/image.rkt`: first full-image driver.  It consumes
  `program-analysis`, lowers/allocates/elaborates BIR, handles `layout-bind`
  pinned globals, includes asm text sections, collects and measures sections,
  elaborates the expanded layout module, resolves `(entry …)`, and emits a flat
  image.
- `driver/program.rkt`: file-level entry with runtime auto-linking
  (`rt.mem`, `rt`, optional `alloc`, optional `rt.boot`).  `examples/rt/app.rt`
  compiles through the new front end and runs in QEMU.
- `driver/cli-rt.rkt`: rt CLI (`-o`, `--qemu`).
- Full rt example audit: all single-module `examples/rt/*.rt` compile and run
  under QEMU with the expected serial output; `app.rt` and `uart-bind.rt`
  multi-module programs also run.  Only `scheme` consumer parity is still
  missing.
- `lang/asm/`: asm module consumer (labels + historical instruction subset).
- `driver/analyze-program.rkt`: fills value/type exports into interfaces,
  annotates rt bodies, parses/typechecks rt, computes runtime order, checks
  `layout-bind` / `bind-rt-entry` targets, and detects runtime value/type
  cycles.

Not implemented yet:

- runtime value/type graph: language consumers must resolve actual value/type
  imports and order declaration/typecheck/init.
- `lang/scheme`, `lang/asm`, `lang/layout`: consumers of the three streams;
  binder scopes; language declaration/parse/typecheck.
- scheme consumer.
- full asm instruction set (branch/load/store).
- deeper runtime/layout-bind procedure support.
- `lang/rt`: field/index/asm/lambda-ptr parsing.
- `layout` / `link` / backend integration.

## Run

`compiler/tests/run.rkt` precompiles the selected tests with `raco make`, then
runs every test in its own process with a bounded worker pool.  Each test has a
hard 30s wall-clock limit; the runner kills the process group on timeout.  Test
categories live in `compiler/tests/manifest.rkt`.

```sh
# all tests: precompile + run in parallel
racket compiler/tests/run.rkt

# inspect / focus the classification
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c syntax,rt          # categories
racket compiler/tests/run.rkt -j 4 rt-cond image    # individual tests
racket compiler/tests/run.rkt --no-compile -v       # assume compiled, show output

# compile + run in QEMU
racket compiler/driver/cli-rt.rkt -o /tmp/app.bin \
  examples/rt/app.rt examples/rt/lib.rt examples/rt/uart-map.rt
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel /tmp/app.bin
```

## Rules

1. The phase-0 expander must not require `scheme/`, `rt/`, `asm/`, or
   `layout/`.
2. `syntax-stream` contains no macro calls and no module protocol forms.
3. Language binders are scoped by the language declaration pass, not by the
   common expander.
4. `require` / `provide` may be macro-generated.  The module dependency graph
   is discovered during expansion; a static pre-scan is only an optimization
   for literal `require`.
5. Macro and runtime dependency graphs are separate.
