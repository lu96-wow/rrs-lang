# compiler-rebuild

Clean rewrite of the compiler frontend.  This tree does not try to be
compatible with `compiler/`; it preserves the core design ideas while using a
single, explicit module model.

设计记录在 `../design-rebuild/`；原 `compiler/` 的文档继续留在 `design/`。

## Current slice

```text
text
  -> reader.rkt                 default reader: syntax objects + srcloc (nil spine)
  -> expand.rkt                 generic macro expander + module walker
  -> expand-program.rkt         on-demand module expansion + typed graph
  -> program                    pure module data + explicit phase1-store
```

`frontend/` file map:

| 文件 | 作用 |
|---|---|
| `reader.rkt` | 默认 reader（语言 reader 独立实现，不用这里的 normalizer） |
| `head.rkt` | `classify-head`：protocol / macro / core / variable / primitive / opaque |
| `binding.rkt` | `def-req` / `binding-event` / `assign-identities` / `lookup-binding` |
| `interface.rkt` | `require-req` / `provide-req` / `resolve-imports` / `resolve-provides` |
| `diagnostic.rkt` | diagnostic 数据 |
| `error.rkt` | `syntax-exn` / `raise-diagnostics!` |
| `phase1-store.rkt` | `phase1-store`：hname -> opaque transformer value |
| `host-module.rkt` | 用 Racket 过程实现的内建模块（interface + phase1-store） |
| `expand.rkt` | 宏展开器 + 模块遍历 |
| `expand-program.rkt` | 模块图 + 按需展开 |
| `model.rkt` | `program` / `module` / graph 数据 |
| `spec.rkt` | require/provide 规格解析（纯数据） |
| `initial-env.rkt` | core / primitive / prelude 初始环境 |
| `context.rkt` / `phase1-*.rkt` / `syntax-*.rkt` | phase-1 宏语言 |

`lang/rt/reader.rkt` is an independent rt reader: it normalizes surface datum
to core s-exp (so `"..."`, `#\...`, `#x...`, `#(...)` do not survive) and
injects `(require rt-syntax)` into every rt module it reads.  `#%...` forms
are explicit compiler-evaluation forms that become atoms; they are not macros.

`lang/rt/syntax.rkt` is the `rt-syntax` host module.  rt is a compiled,
statically typed language, so its built-in macros are written as **Racket
transformer procedures**, not as rt/Scheme source.  `expand-program` resolves
the reader-injected path through an explicit `#:host-modules` table; there is
no per-language prelude table.

Also present:

- `spec/` — executable shape spec for the module front half: explicit
  `def-req` / `require-req` / `provide-req` / `binding-event` /
  `export-event` / `module-interface` data, plus three pure passes
  (`assign-identities`, `resolve-imports`, `resolve-provides`), plus an
  explicit phase page (`phase1-store`, `phase-body`, `phase-plan`,
  `syntax-local-value`), a head classifier (`protocol` / `macro` / `core` /
  `variable` / `opaque`), a reader-normalization page (core datum is
  `symbol / integer / boolean / nil`; everything else becomes a reserved
  `#%...` form), and a diagnostics-to-`exn:fail` boundary.  Every product has a `->datum` view;
  `spec/binding/golden.rkt` / `spec/phase/golden.rkt` assert the products and
  `spec/binding/dump.rkt` / `spec/phase/dump.rkt` print them.  The production
  shapes and passes live in `frontend/binding.rkt`, `frontend/interface.rkt`,
  `frontend/diagnostic.rkt`, and `frontend/error.rkt`.

  Wired into the front end so far: head classification
  (`frontend/head.rkt`), `exn:fail` syntax errors, explicit
  `module-definitions` / `module-bindings` from `assign-identities`, macro
  imports through `resolve-imports`, and macro exports through
  `resolve-provides` (all with `#:spaces '(macro)`; value/type stay deferred
  to language consumers).  A module carries the assembled macro interface
  (`module-iface`) instead of a namespace, and the program carries an explicit
  `phase1-store` instead of a mutable macro table.  Module-local names are a
  letrec environment: all `begin-for-syntax` forms are one phase-1 body, and
  macros may be used before their definitions.  Language built-in macros are ordinary modules: the
  rt reader injects `(require rt-syntax)`, and `rt-syntax` is a host module
  whose transformer procedures are Racket code.

Implemented:

- custom reader (lists, vectors, bytes, quote, comments, fixnums)
- `nil` is the only empty list; syntax spines are nil-terminated
  (`syntax-nil?` / `syntax-end?` / `make-syntax-nil`)
- the default reader is in `frontend/reader.rkt`; language readers are
  independent (no shared tokenizer/normalizer).  `lang/rt/reader.rkt` has its
  own tokenizer and emits core s-exp only: explicit `#%...` evaluation forms,
  injected `require`, and character literals that keep their surface name
- explicit `phase1-store` is threaded through module expansion; transformer
  closures are not hidden in a mutable hash
- explicit `host-module` support: a compiler-provided module has the same
  `module-interface` + `phase1-store` shape as a source module, and is reached
  through a reader-injected ordinary `require`
- `lang/rt/syntax.rkt`: `rt-syntax` host module; ports the original rt `cond`
  prelude macro (`else`, test-only, `=>`).  `#%...` literal forms are NOT
  macros: the expander leaves them opaque and the core evaluator turns them
  into atoms.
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
  - `module` / `begin` / `require` / `provide` / `replace`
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
  - explicit definitions / bindings / import-bindings, source order
  - protocol requests
  - assembled macro interface (`module-iface`)
- typed dependency graph:
  - edges carry kinds (`macro`, `value`, `type`, `label`, `protocol`)
  - separate expansion and runtime order
  - macro cycles are detected during expansion
- module protocol checks:
  - protocol forms are rejected outside module top level
  - provide conflicts are rejected unless `replace`
  - layout module / profile / bind-rt-entry count checks

Not yet implemented in this tree:

- language consumers (`rt`, `asm`, `scheme`)
- value/type/label export materialization by language consumers
- backend / code generation
- rt reader surface coverage will grow with the language (for example the
  string/bytevector split)
- rt literal support (char / string / bytes / vector) in the rt consumer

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
7. Module interfaces are pure data.  Transformer procedures live in the
   program's explicit `phase1-store`, keyed by hname.
8. Expansion order and runtime order are derived from different edge kinds;
   they are not the same order.
9. Module-local names are letrec.  All definitions are installed before body
   expansion, so macros and variables are position-independent.  Macro
   transformers are forced lazily, so a macro may use a later macro.
10. Surface require/provide use bare names.  value/type/macro/label are separate
   internal spaces; users do not write `(macro x)` or `(value x)`.
11. There is no silent shadowing.  Same-name conflicts are errors; explicit
    `(replace ...)` is the only way to supersede an existing binding, import,
    definition, or export.  `replace` updates both the scope table and the
    printable module data (`effective-defs`).

## Run

```sh
racket compiler-rebuild/tests/frontend-test.rkt
racket compiler-rebuild/tests/run.rkt
```
