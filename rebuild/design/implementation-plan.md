# rebuild rt 实施边界与分层契约（迁移期）

本文件把 `rebuild/design/` 的信息模型落到当前 rt 侧重构的实施边界。
`history/` 保持冻结；迁移期把旧实现复制到 `rebuild/compat/` 作为 translator
内部算法参考/适配内核。新层的**对外契约**只能是：

- CompileStore 中的 `(entity, facet)` 强类型记录；
- `rebuild/core/` 下的 typed records；
- 通过 `rebuild/core/info/view.rkt` 注册的只读 view。

`compat` 中的 s-exp / mutable scope-world 只能存在于 translator 内部或
`compile-session` 的 `legacy` 私有状态中，不能写入 facet value。

## 基础（已完成）

- `rebuild/core/info/`：Entity ID、scope/hname、srcloc/origin、diagnostic、
  CompileStore、facet schema、view registry、通用 printable。
- `rebuild/core/syntax.rkt`：`syntax-tree`/`syntax-node` + payload。
- `rebuild/core/module.rkt`：module header/draft/protocol/graph/expanded/
  declarations index/core index 等记录。
- `rebuild/core/types.rkt`：语言类型、core type、struct-layout 记录。
- `rebuild/core/declaration.rkt`：`symbol-declaration`/`fun-decl`/`global-decl`/
  `type-decl`。
- `rebuild/core/ast.rkt`：`function-ast`/raw/typed/optimized wrapper、AST/place
  节点与 payload 变体。
- `rebuild/core/storage.rkt`：storage plan 记录。
- `rebuild/core/ir.rkt`：core IR 记录与 operand/asm/init 变体。
- `rebuild/core/artifact.rkt`：section/world artifact/ABI/image/frame/asm/data。
- `rebuild/driver/session.rkt`：`compile-session`（store + registry + legacy
  私有状态）；`session-legacy-box/ref/set!` 只用于 translator 内部状态
  （例如 legacy `scope-world`、legacy 对象缓存），不是层间输入契约。
- `rebuild/compat/`：旧 rt compiler/frontend 的只读复制（仅内部 require）。

## 统一约定

1. 每个层模块导出 `register-<layer>-facets! session`，幂等注册本层 schema 和
   view（view-id 至少 `sexp`/`summary`）。
2. translator 只向 session store 写自己拥有的 facet；诊断通过
   `store-commit!`/`store-add-diagnostic!` 写入 store。
3. 用户源位置一律用 `rebuild/core/info/srcloc.rkt` 的 `srcloc`/`origin`；
   身份一律用 `rebuild/core/info/id.rkt` 的 `symbol-id`/`local-id`/
   `field-id`/`function-id` 等。
4. 跨模块/多阶段调用通过 store 查询 facet；确实需要 legacy mutable 算法状态
   时只通过 `compile-session` 私有 legacy hash 传递。
5. legacy 诊断转新诊断：`kind` 取 legacy `diagnostic-kind`，`severity='error'`，
   `message` 取 legacy `diagnostic-msg`，`srcloc`/`origin` 从 legacy srcloc 转，
   `code` 用 `infer-error-kind`/`who` 对应稳定 symbol。

## 层 1：frontend reader + macro（owner: frontend agent）

文件：

- `rebuild/frontend/reader/rt.rkt`
- `rebuild/frontend/macro/shared.rkt`
- `rebuild/frontend/bridge-syntax.rkt`
- `rebuild/frontend/views.rkt`

职责与输出 facet：

- reader：
  - `(source-id, source/unit)` -> `source-unit`
  - `(module-id, module/header)` -> `module-header`
  - `(module-id, module/draft)` -> `module-draft`
  - `(module-id, module/protocol-forms)` -> `(listof protocol-form)`
  - `(module-id, module/deps)` -> `source-deps`
  - `(module-id, syntax/tree)` -> generation=0 的 `syntax-tree`
  - reader 把 legacy module stx 放入 session legacy key
    `(list 'legacy-reader-module module-id)`；`read-legacy-module-file` 同时
    注册被加载依赖的 reader facets。
- macro：
  - `(module-id, module/expanded-syntax)` -> `expanded-module`
  - `(module-id, binding/scope)` -> `module-binding-index`
  - `(module-id, macro/definitions)` -> `(listof macro-def)`
  - `(module-id, macro/interface)` -> `macro-interface`
  - `(module-id, module/protocol)` -> `module-protocol`
  - `(module-id, module/graph)` -> `module-graph`
  - `(module-id, expansion/order)` -> `(listof module-id)`

必须导出：

```racket
;; rebuild/frontend/reader/rt.rkt
(register-reader-facets! session)
(read-rt-source! session source-unit #:module-path [mp #f])
  ;; -> (values module-ids entry-module-id-or-#f)
(read-rt-file! session path)
  ;; -> (values module-ids entry-module-id-or-#f)
(read-legacy-module-file session dep-module-path)
  ;; -> legacy module stx；同时把该依赖模块 reader facets 写入 store

;; rebuild/frontend/macro/shared.rkt
(register-macro-facets! session)
(expand-rt-program! session module-ids #:entry-module [entry-id #f])
  ;; -> (values module-ids expansion-order)
(expanded-module->legacy-macro-module store module-id)
  ;; 只从 store facets 重建 legacy macro-module（legacy scope 对象从新
  ;; scope-set 重建，scope-world 由调用方传入/不需要）
(module-entry-function-facet-helper ...) ;; 可选

;; rebuild/frontend/bridge-syntax.rkt
(legacy-stx->syntax-tree tree-id legacy-stx-list)
(legacy-stx->syntax-node! builder legacy-stx [scopes-cache])
(syntax-tree-node->legacy-stx tree node-id)
(syntax-tree->legacy-stx tree)
(legacy-module-stx->expanded-module module-id legacy-module)
(legacy-scope-set->scope-set legacy)
(scope-set->legacy-scope-set new)
```

注意：`legacy-stx->syntax-tree` 必须保留 legacy srcloc 到新 `srcloc`，
顶层 form id 顺序与 legacy 一致；`syntax-tree->legacy-stx` 必须能还原
scope-set/srcloc/props 供 macro/declare 继续使用。`expanded-module` 的
`form-ids` 为宏展开后顶层 form 的 node-id 列表（不含 module header 包装，
与 legacy `macro-module-syntax` 一致）。

## 层 2：rt language frontend（owner: rt-frontend agent）

文件：

- `rebuild/rt/frontend/bridge-data.rkt`
- `rebuild/rt/frontend/declare-layer.rkt`
- `rebuild/rt/frontend/parse-layer.rkt`
- `rebuild/rt/frontend/check-layer.rkt`
- `rebuild/rt/frontend/optimize-layer.rkt`
- `rebuild/rt/frontend/storage-layer.rkt`
- `rebuild/rt/frontend/lower-layer.rkt`
- `rebuild/rt/frontend/program-layer.rkt`
- `rebuild/rt/frontend/views.rkt`

职责与输出 facet：

- declare：
  - `(module, module/declarations)` -> `declaration-index`
  - `(symbol, symbol/declaration)` -> `symbol-declaration`
  - `(type-id, type/definition)` -> `type-definition`
  - `(type-id, struct/layout)` -> `struct-decl`
  - `(module, module/exports)` -> `(listof export-decl)`
  - `(module, module/imports)` -> `(listof import-decl)`
  - `(module, module/entry)` -> `module-entry`
  - `(module, binding/language)` -> `language-binding-index`
- parse：
  - `(function, function/raw-ast)` -> `raw-function-ast`
  - `(global, global/raw-init)` -> `raw-init-ast`
- check：
  - `(function, function/typed-ast)` -> `typed-function-ast`
- optimize：
  - `(function, function/optimized-ast)` -> `optimized-function-ast`
  - `(function, function/constness)` -> `constness-fact`
- storage：
  - `(function, function/storage)` -> `storage-plan`
  - `(function, function/address-taken)` -> `(listof local-id)`（顺序确定）
- lower：
  - `(function, function/core)` -> `core-function`
  - `(global, global/core)` -> `core-global`
  - `(module, module/core)` -> `core-module-index`
  - `(program, program/core-index)` -> `program-core-index`

必须导出：

```racket
;; rebuild/rt/frontend/program-layer.rkt
(register-rt-facets! session)
(analyze-rt-program! session module-ids entry-module-id
                     #:image-init? [image-init? #t])
  ;; 多模块 provider-first：按 module-graph runtime value/type 顺序执行，
  ;; 结果写入 store；返回 program-id
;; 单模块/分层 helper 也可按旧 API 暴露，但 driver 只用 analyze-rt-program!
```

实现方式：读取 `(module, module/expanded-syntax)` 和 `(module, binding/scope)`
等 facets，通过 `rebuild/frontend/macro/shared.rkt` 的
`expanded-module->legacy-macro-module` 还原 legacy macro-module，再调用
`rebuild/compat/frontend` 的旧算法；每层输出用 `bridge-data.rkt` 转成新记录
写 store，下一层把自己关心的 facet 还原成 legacy 输入（或以 store 值为主）。
多模块 imports 投影使用 compat `project-rt-imports`，provider declarations 尽量
从 store 新声明还原（或 session 私有 cache，但输出 facet 必须完整可打印）。
`scope-world` 从 session legacy key `'legacy-scope-world` 获取/创建并贯穿
declare/parse。

## 层 3：shared backend（owner: backend agent）

文件：

- `rebuild/backend/bridge-core.rkt`
- `rebuild/backend/engine.rkt`
- `rebuild/backend/views.rkt`

职责：

- 从 store 读 `(program, program/core-index)` + 每个 `function/core` +
  `global/core`，转 legacy core module；
- 对每个模块（或组合程序）运行 compat backend flow
  `run-backend-module-flow/profile`；
- 输出 facet：
  - `(function, function/final)` -> `core-function`
  - `(function, function/frame)` -> `frame-layout`
  - `(module, module/asm)` -> `asm-program`
  - `(module, module/data)` -> `(listof data items)`（artifact 记录）
  - `(module, module/metadata)` -> `(listof data items)`
  - 可选 program 级汇总 facet 便于 world 层读取
- `register-backend-facets! session`
- `run-backend-for-program! session program-id` -> void，写 facets
- `bridge-core.rkt` 提供新/旧 core、frame、asm、data 的双向转换。

## 层 4：world/link/image + driver（owner: world-driver agent）

文件：

- `rebuild/link/world-image.rkt`
- `rebuild/driver/print.rkt`
- `rebuild/driver/driver.rkt`
- `rebuild/driver/main.rkt`
- `rebuild/driver/api.rkt`
- `rebuild/tests/run.rkt` + 测试

职责与输出 facet：

- `(world-id, world/sections)` -> `(listof section)`
- `(world-id, world/exports)` -> `(listof export)`
- `(world-id, world/imports)` -> `(listof import)`
- `(world-id, world/abi-layout)` -> abi-layout 数据
- `(world-id, world/artifact)` -> `world-artifact`
- `(image-id, image/plan)` -> `image-plan`
- `(image-id, image)` -> `image`

driver：

- `compile-rt-source` / `compile-rt-file` 完整流水线：
  reader -> macro -> rt frontend -> backend -> world/image；
  诊断先进入 store，边界处转异常（同时提供 `analyze-*` 返回 session）。
- `--print` / `--print-layer` / `--print-store` 使用 view registry。
- 提供兼容 helper：`compilation-image`/`compilation-core-module` 等从 store
  查询，方便旧测试迁移。
- 编写 `rebuild/tests/run.rkt` 与分层测试：
  - info/store/view 测试；
  - reader/macro facets + 每层打印测试；
  - rt frontend 正/负例（至少覆盖 base pipeline、struct、asm、cond、多模块）；
  - 如有 QEMU 环境，执行至少 1 个 image smoke，否则至少校验 image bytes 非空。

## 验收标准

1. `racket rebuild/tests/run.rkt` 通过。
2. 任一已实现 facet 可通过 view registry 打印 `sexp`/`summary`，且输出确定。
3. `rebuild/rt/**` 与 `rebuild/backend/**` 不 require `history/...`；
   只可 require `rebuild/compat/...`、`rebuild/core/...`。
4. 层间 facet value 不包含 legacy tagged-list contract（只允许 legacy 在
   translator 内部/ session 私有状态）。
