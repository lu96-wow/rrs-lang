# compiler-rebuild

Clean rewrite of the compiler frontend.  This tree does not try to be
compatible with `compiler/`; it preserves the core design ideas while using a
single, explicit module model.

## Current slice

```text
text
  -> reader.rkt                 syntax objects + srcloc
  -> expand.rkt                 generic macro expander + module walker
  -> expand-program.rkt         on-demand module expansion + typed graph
  -> program                    pure module data + macro implementation side table
```

Implemented:

- custom reader (lists, vectors, bytes, quote, comments, fixnums)
- Racket-style scope sets:
  - monotonic scope ids, stable hash keys
  - immutable, id-descending scope sets with count + xor code
  - binding tables `symbol -> scope-set -> binding`
  - maximal-subset resolution and ambiguity
- hygienic names:
  - `hname` is the single binding identity used by later passes
  - local bindings get fresh keys at binder time
  - module bindings use `module-id` = path + phase + defined symbol
  - module-level defined-symbol selection follows Racket's `def-id.rkt`
- phase 0 generic expander:
  - `module` / `begin` / `require` / `provide` / `override`
  - `layout-bind` / `bind-rt-entry`
  - `#%define-values` / `#%define-syntaxes` / `begin-for-syntax`
  - language forms remain opaque
- phase 1 macro language:
  - `#%app`, `#%datum`, `#%top`, `quote`, `quote-syntax`
  - `if`, `begin`, `lambda`, `set!`, `#%define-values`
  - host-backed `syntax-rules` with literals, `_`, ellipsis, custom ellipsis,
    nested ellipsis, `(... ...)` escape, lists, vectors
  - `syntax-case` with fenders, `with-syntax`, `syntax`
  - phase-1 prelude: `define`, `let`, `let*`, `cond`, `case`, `when`,
    `unless`, `and`, `or`, `not`, `begin0`
  - `quasiquote` / `unquote` / `unquote-splicing`
  - phase-1 internal value definitions with letrec semantics; definitions are
    rejected in expression positions
  - local macros (`let-syntax`, body-level `define-syntax`) are intentionally
    not supported; macros are module-level
- module model:
  - parsed require/provide specs
  - typed namespace (`value` / `type` / `macro` / `label`)
  - protocol requests
  - macro implementations in a side table
- typed dependency graph:
  - edges carry kinds (`macro`, `value`, `type`, `label`, `protocol`)
  - separate expansion and runtime order
  - macro cycles are detected during expansion
- module protocol checks:
  - protocol forms are rejected outside module top level
  - provide conflicts are rejected unless `override`
  - layout module / profile / bind-rt-entry count checks

Not yet implemented in this tree:

- language consumers (`rt`, `asm`, `scheme`)
- value/type/label export materialization by language consumers
- backend / code generation

## Design invariants

1. Binding-sensitive maps are keyed by `hname`, never by a bare symbol.
2. `spelling` in `hname` is only for display, export names, and diagnostics.
3. Local identity is a fresh key allocated by the binder.  Scope sets decide
   which binding a reference resolves to.
4. Module identity is `module-id(path, phase, defined-sym)`.  An identifier
   with extra scopes gets a generated defined symbol such as `x.1`.
5. `free-identifier=?` compares binding identities; `bound-identifier=?`
   compares symbol + scope set.
6. Macro expansion flips a fresh introduction scope on input and output, so
   macro-introduced bindings never collide with use-site bindings.
7. Module interfaces are pure data.  Transformer procedures live in
   `program-macro-impls`.
8. Expansion order and runtime order are derived from different edge kinds;
   they are not the same order.

## Run

```sh
racket compiler-rebuild/tests/frontend-test.rkt
racket compiler-rebuild/tests/run.rkt
```
