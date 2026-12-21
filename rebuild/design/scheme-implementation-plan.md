# rebuild scheme 实施边界（迁移期）

`rebuild/compat/` 现在按镜像布局保存冻结的旧实现：

```text
rebuild/compat/
  rt/compiler -> 实际副本（相对 refs 路径已修正）
  rt/frontend -> 实际副本
  rt/runtime
  scheme/compiler
  scheme/runtime
  scheme/state/compiler
  scheme/state/runtime
  lang-lib/{rt-default-syntax.rt,scheme-default-syntax.scm}
  tests/support/qemu.rkt
```

新 scheme 层的向外契约与 rt 相同：store 中 `(entity, facet)` + `rebuild/core/`/
`rebuild/scheme/records.rkt` 的 typed records + view registry。compat 旧 tagged-list
只能存在于 translator 内部/session legacy 私有状态。

## 统一约定

1. 每个层导出 `register-<layer>-facets! session`，注册 schema + 确定性
   `sexp`/`summary` view。
2. 用户位置用 `core/info` 的 `srcloc`/`origin`；scheme 的 value identity 用
   `symbol-id`/`local-id`/`function-id`/`global-id`；record type 用 nominal
   `type-id` + scheme record facet。
3. 跨层通过 store 查询 facet；legacy macro-program / scope-world / rt world
   objects 等仅允许放 `compile-session` 私有 legacy hash。
4. diagnostics 一律 core `diagnostic`，translator 不抛宿主异常（driver 边界除外）。
5. rt 层不得 require scheme 层；scheme/state 不得 require scheme/frontend。

## Layer S1：scheme reader / mixed reader / macro（owner: scheme-reader agent）

文件：

- `rebuild/scheme/reader.rkt`
- `rebuild/scheme/mixed-reader.rkt`
- `rebuild/scheme/frontend/macro-layer.rkt`
- `rebuild/scheme/frontend/views-reader.rkt`

复用 `rebuild/frontend/bridge-syntax.rkt` 的 legacy stx <-> core syntax-tree 转换
（可 require 它，不要修改它）。共享宏前端已提供通用
`rebuild/frontend/macro/shared.rkt` 的 `(expand-program! session module-ids
#:load-module loader #:entry-module ...)`。

必须导出：

```racket
;; rebuild/scheme/reader.rkt
register-scheme-reader-facets! ; session
read-scheme-source!            ; session source-unit #:module-path -> (values module-ids entry-id/#f)
read-scheme-file!
read-mixed-source!             ; session source-unit #:module-path -> ...
read-mixed-file!
read-legacy-mixed-module-file  ; session dep-module-path -> legacy module stx，同时注册 reader facets
default-scheme-module-paths

;; rebuild/scheme/frontend/macro-layer.rkt
register-scheme-macro-facets!  ; session
expand-scheme-program!         ; session module-ids #:entry-module -> (values module-ids expansion-order)
```

Facet 与 rt reader/macro 相同：`source/unit`、`module/header`、`module/draft`、
`module/protocol-forms`、`module/deps`、`syntax/tree`、`module/expanded-syntax`、
`binding/scope`、`macro/definitions`、`macro/interface`、`module/protocol`、
`module/graph`、`expansion/order`。scheme 模块 `module-id.lang='scheme'`；
mixed-program 中 rt 模块 `lang='rt'`。legacy module stx 放 session key
`(list 'legacy-reader-module module-id)`；宏展开后 session key
`'legacy-macro-program` 保存旧 `macro-program`（schema 仍需完整）。
默认语法模块来自 `rebuild/lang-lib/scheme-default-syntax.scm`；为了与 compat
reader 默认注入一致，可使用 compat `mixed-reader.rkt` 的读取逻辑，但所有
facet 必须写入新 core records，srcloc 转新 srcloc。

## Layer S2：scheme 语言前端与 typed records（owner: scheme-frontend agent）

文件：

- `rebuild/scheme/records.rkt`（scheme 专用 typed records）
- `rebuild/scheme/frontend/bridge-data.rkt`
- `rebuild/scheme/frontend/declare-layer.rkt`
- `rebuild/scheme/frontend/parse-layer.rkt`
- `rebuild/scheme/frontend/closure-layer.rkt`
- `rebuild/scheme/frontend/lower-layer.rkt`
- `rebuild/scheme/frontend/program-layer.rkt`
- `rebuild/scheme/frontend/views.rkt`
- `rebuild/scheme/frontend/api.rkt`

typed records 至少覆盖：

- scheme declaration payloads：`scheme-fun-decl`（symbol-id, label, name, arity）、
  `scheme-global-decl`、`scheme-record-decl`（type-id/symbol-id/type-code/fields
  `scheme-record-field`）、`scheme-import-decl`（kind/space/symbol-id/label/
  source-module/export-name/srcloc/origin）、scheme entry。
- scheme raw AST：`scheme-function-ast`（function-id/label/name/formals（含 rest?）/
  body ast-id/nodes/places/srcloc/origin）、`scheme-global-ast`、
  `scheme-ast-node`（ast-id, kind, srcloc, origin, payload），payload 变体覆盖
  lit/const/local/global/fun-ref/prim-ref/if/begin/app/lambda/case-lambda/
  set-local/set-global/call/prim/boundary/record-new/record-pred/record-ref；
  constant descriptor typed（null/bool/int/char/symbol/string/bytes/vector/pair）。
- closure analysis result：lambda/case-lambda/boxed/mutated/free local-id 信息。
- scheme metadata：function meta(n-param n-env flags), live-map/code-desc/case-desc/
  app-args descriptor 等（若 backend 适配需要可放 lower/core facet 或 scheme/meta）。
- boundary-call 规格（用于 core IR 中 scheme boundary op 的 operand 转换）。

store facets：

- 复用 core/module/declaration：
  `(module,module/declarations)` -> `declaration-index`，
  `(symbol,symbol/declaration)` -> `symbol-declaration`（payload 可为 scheme
  fun/global/record payload），`(type-id,type/definition)` -> `type-definition`，
  `(module,module/exports)` -> `(listof export-decl)`，
  `(module,module/imports)` -> `(listof import-decl)`，`(module,module/entry)` ->
  `module-entry`，`(module,binding/language)` -> `language-binding-index`。
- scheme 专用 facet：
  - `(type-id, scheme/record-layout)` -> `scheme-record-decl`
  - `(module, scheme/imports)` -> `(listof scheme-import-decl)`
  - `(function, scheme/raw-ast)` -> `scheme-function-ast`
  - `(global, scheme/raw-init)` -> `scheme-global-ast`
  - `(module, scheme/closures)` -> `scheme-closure-info`
  - `(function, scheme/meta)` -> `scheme-function-meta`
  - `(function, function/core)` / `(global, global/core)` / `(module, module/core)` /
    `(program, program/core-index)` -> 复用 core/ir 记录（scheme core 里的
    scheme 专用 op 用 core op symbol + 适当 typed operand/spec 表达；bridge 必须
    保留 legacy boundary signature/flags/scheme metadata，不得把 legacy tagged-list
    写进 facet value；可在 core-function.meta 放 typed scheme metadata record）。
  - `(program, scheme/program)` -> scheme program 元信息（entry-label/start-label/
    module-ids/type-code-handout 等）。

必须导出：

```racket
;; rebuild/scheme/frontend/program-layer.rkt
(register-scheme-facets! session)
(analyze-scheme-program! session module-ids entry-module-id
                         #:rt-providers [rt-providers (hash)]
                         #:scope-world [scope-world #f])
  ;; -> program-id or #f; writes all above facets + diagnostics in store
;; 兼容/分层 helper：
(scheme-program-entry-label store program-id)
(scheme-program-start-label store program-id)
(scheme-program-entry-fn store program-id)
```

实现可以调用 compat `scheme/compiler` 的 declare/parse/closure/lower/program
算法，但必须用 session 中宏层 facets 重建 legacy macro-program/module（可使用
session legacy `'legacy-macro-program` 或从 store facets 重建），并把输出全部
转换成上面的 typed records/facets。多模块 provider-first 顺序与 program-wide
fun-value-labels、type-code counter、`__scheme-start` 合成保持旧语义。
跨世界 -> rt 的边界通过 `#:rt-providers` 的 L2 boundary manifest 提供。

## Layer S3：scheme state / boundary / layout 门面（owner: scheme-state agent）

文件：

- `rebuild/scheme/state/records.rkt`
- `rebuild/scheme/state/api.rkt`
- `rebuild/scheme/state/views.rkt`
- 可少量 wrapper 文件 `rebuild/scheme/state/{layout,meta,boundary,world}.rkt`，
  但算法可 require compat `compat/scheme/state/compiler/**`

职责：

- 复用/包装 compat layout/layout-table/layout-runtime/runtime-helpers/world-init/
  boundary-state/control-lower/snapshot-lower/gc-meta/gc-abi/roots-lower/lowering-state。
- 定义 typed records：`scheme-layout-table`/`scheme-abi-layout`（布局常量/偏移/
  type code/冻结块尺寸，必须从 compat 单一来源派生，不重复魔法数）、
  `scheme-boundary-manifest`/`scheme-boundary-entry`（symbol/args/ret/state-param/
  flags typed）、`scheme-runtime-helper-entry`、`scheme-function-meta`、
  `scheme-live-map-desc`、`scheme-code-desc`、`scheme-case-desc`、
  `scheme-global-roots`、`scheme-app-args-table`、`scheme-world-boot-desc`。
- 注册 facet/views：
  - `(program, scheme/boundary-manifest)` -> typed manifest
  - `(program, scheme/runtime-helpers)` -> helper manifest entries
  - `(world, scheme/abi-layout)` -> scheme abi layout
  - `(module, scheme/global-roots)`, `(function, scheme/live-map)`,
    `(function, scheme/code-desc)`, `(function, scheme/case-desc)`
    （可在 backend/scheme 驱动写入时通过本层转换函数产生）
- 导出：

```racket
(register-scheme-state-facets! session)
scheme-runtime-source-parts
scheme-runtime-source-paths ; rebuild-root -> (listof path)
scheme-boundary-manifest->typed ; legacy manifest/list -> typed record
scheme-typed-manifest->legacy   ; typed -> legacy compat manifest
scheme-combined-helper-manifest ; -> typed entries
validate-scheme-boundary-manifest-typed ; entries rt-export table -> (listof diagnostic)
scheme-abi-layout-typed         ; -> typed layout record
scheme-boot-items
scheme-boot-data-sections
scheme-world-init-code-items
scheme-world-init-desc-items
scheme-world-boot-sections
scheme-meta->typed / typed->legacy-meta
scheme-emit-boundary-call / scheme-emit-state-helpers ... ;; 可复用 compat 算法
```

要求不修改 compat；不依赖 `rebuild/scheme/frontend/**`。state runtime `.rt` 文件
保持在 `rebuild/scheme/state/runtime/` 可复制自 compat（若需要 driver 从
rebuild root 读取，可复制文件到新目录，注意与 compat 一致）。

## Layer S4：scheme backend + world/image + driver（owner: scheme-backend-driver agent）

文件：

- `rebuild/scheme/backend/engine.rkt`
- `rebuild/scheme/backend/views.rkt`
- `rebuild/scheme/backend/bridge-core.rkt`（如需 scheme ops/boundary/bridge extension）
- `rebuild/link/scheme-world-image.rkt`
- `rebuild/driver/scheme.rkt`
- `rebuild/driver/scheme-main.rkt`
- `rebuild/tests/scheme/**`（或由测试 agent 后续）

职责：

- 运行 compat scheme backend profile/flow：输入 store 的 scheme program core facets
  + `(program,scheme/boundary-manifest)`/rt-provider exports；输出 typed facets：
  - `(function,function/final)` -> core-function
  - `(function,function/frame)` -> frame-layout
  - `(module,module/asm)` -> asm-program
  - `(module,module/data)`, `(module,module/metadata)` -> data item lists
  - program 级汇总 facets 同 rt backend 策略
  - scheme metadata facets（live-map/code-desc/case-desc/global-roots）若可从
    backend 输出转换，写入 typed records/views。
- rt runtime world：允许编译 runtime `.rt` 源（`scheme-runtime-source-paths`）到
  rt world artifact（无 entry 要求，`#:image-init? #f`，导出所有 runtime 模块
  value exports + `underflow_entry` raw code export ABI 64/24/no params/void ret）。
  可在内部使用 compat `analyze-rt-runtime-program-analysis` / rt backend flow 或
  新 rt 层，但写 store 时用新 world artifact/section/export 记录并注册 views。
- scheme world artifact：boot/scheme-text/scheme-data/scheme-rodata/boundary-rodata/
  boot data sections；exports scheme-boot/__scheme-start/init-desc/world-context；
  imports rt world 所有 exports 转为 L1 import；L2 manifest 校验后再 emit。
- L3 image plan: worlds `(scheme rt)`，section order 完整；compose image 新 core
  artifact image 记录，写 facets：
  `(world-id,world/sections|exports|imports|artifact)` for `rt`/`scheme` worlds，
  `(image-id,image/plan)` + `(image-id,image)`。
- driver `rebuild/driver/scheme.rkt`:
  - `analyze-scheme-source`/`analyze-scheme-file` -> (values session diagnostics)
  - `compile-scheme-source`/`compile-scheme-file` -> session（有 error 时边界 raise）
  - 按序注册 reader/macro/scheme/scheme-state/backend/world-image facets；
    user mixed modules reader->macro->analyze-scheme-program! -> backend -> world/image。
  - 支持 options `#:module-path`, `#:base`, `#:rt-manifests`, `#:runtime-sources`.
  - `rebuild/driver/scheme-main.rkt` CLI 类似 rt main，支持
    `--print-layer`/`--print`/`--print-store`/`-o`/`--base`。
- expose compatibility helpers in driver api for scheme:
  `scheme-compilation-image` etc? Or in `rebuild/driver/api.rkt` add scheme helpers
  只在需要时；若修改 api.rkt 通知 lead（尽量放在 `rebuild/driver/scheme.rkt`）。
- tests: driver compile simple scheme source end-to-end image non-empty; print
  layers; deterministic image; negative diagnostics; boundary manifest validation.
  If QEMU works with existing tool maybe optional manual smoke, not default.

## 验收

1. `racket rebuild/tests/run.rkt` rt tests 全通过。
2. 新 scheme 测试通过，scheme compile end-to-end 产出非空 image，所有新 facets 可打印。
3. `rebuild/scheme/**` 与 `rebuild/link/scheme-*` 不 require history。
4. rt 层不 require scheme 层；scheme state 不 require scheme frontend。
