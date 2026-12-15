# s-exp 形状约定

> 目标：每个阶段只携带它实际需要的信息；跨阶段数据可打印、可 diff、可 golden；
> 能拆开的事实不重复存，能在 driver 组合的输入不强行揉成大对象。

---

## 1. 两种编码

### Record

用于阶段边界、模块/函数/声明、分析产物、表：

```scheme
(tag (field value) ...)
```

- 字段按 key 访问，不依赖位置；
- 字段顺序固定输出，便于 diff/golden；
- 例：`rt-declarations`、`rt-module`、`cfg`、`live-info`、`weights`、
  `ra-problem`、`allocation`、`spill-map`、`spill-plan`、`frame-layout`、
  `backend-result`。

### Node

用于固定 schema 的递归树节点、指令、操作数：

```scheme
(tag field ...)
```

- 位置语义固定；
- 例：AST `(ast tag src type field ...)`、place、core 指令 `(op src arg ...)`、
  core operand `(v id)` / `(s id)` / `(g label)` / `(c label)` / `(i n)` / `(p preg)`。

### 列表与引用

- 模块路径是 Linux 绝对路径的 s-exp 分量：`/a/b/c` -> `(/ a b c)`；
  路径字符串解析、相对路径解析、文件读取与依赖列表收集都在 reader/loader 层，
  核心只比较/携带绝对 s-exp 路径标识；
- 入口模块标识是独立数据：`(entry-module <module-path>)`，由 reader 产生；
  入口函数信息由语言核心从入口模块的第一个函数声明产生：`(entry-function <key> <label>)`；
- 列表是有序序列：源码顺序或显式 id/排序顺序；
- 表/entries 用 `((key value) ...)` 或 record 字段表示；
- 阶段之间不用 hash/vector/struct 作为契约；struct 只做 pass 内部状态；
- 诊断由 `(values output diags)` 单独返回，不塞进数据；
- 一个事实只存一处：`fun.slots` 是槽类型/名字的 source of truth，param 只引用 slot-id。

---

## 2. 前端形状

### `rt-declarations`（模块环境/接口）

```scheme
(rt-declarations
  (path m)
  (types   ((type-decl key name type) ...))
  (funs    ((fun-decl key label ret param-types) ...))
  (globals ((global-decl key label type) ...))
  (structs ((struct-decl key size align fields) ...))
  (exports ((export name space key) ...))
  (imports ((import name space key) ...)))
```

- 只描述声明/环境，不携带模块定义体或 global initializer。

### `rt-module`（模块实现）

```scheme
(rt-module
  (path m)
  (globals ((rt-global key label type init) ...))
  (funs    ((typed-fun label name formals ret body src) ...)))
```

- raw 与 typed 使用同一形状；raw 的 AST type 字段为 `#f`，typed 全部收口；
- parse/check/lower 显式接收 `rt-declarations`，不把其内容复制进 module。

### AST / place

```scheme
(ast tag src type field ...)
(place tag src type field ...)
```

固定位置字段，保持递归树紧凑。

### `storage-plan-module`

```scheme
(storage-plan-module
  (entries ((fun-label . storage-plan) ...)))

(storage-plan
  (vregs  ((plan-vreg id key type kind name) ...))
  (slots  ((plan-slot id key kind type name) ...))
  (params ((plan-param index key slot-id) ...))
  (sret   (slot-id ...)))
```

### lower 的组合输入

driver 组合：

```scheme
(rt-lowering
  (module typed-module)
  (declarations rt-declarations)
  (storage-plan storage-plan-module))
```

pass 本身仍拆开接收三部分，输出 `core-module`。

---

## 3. core IR

```scheme
(module (path m) (globals (...)) (funs (...)))

(fun
  (label f) (name f)
  (params ((param slot-id) ...))
  (ret τ)
  (vregs ((vreg id type kind name key) ...))
  (slots ((slot id type kind name) ...))
  (entry label)
  (blocks ((block label instrs term src) ...))
  (src src))

(block label instrs term src)
(op src arg ...)
```

- `param` 只保存 slot-id；槽类型/名字从 `fun.slots` 查；
- `core-vreg` / `core-slot` 保存自己的身份/类型/名字；
- final IR 与 core IR 同形，但 `vregs` 为空；materialize 不引入新形状；
- 前端 `(struct label)` 在 core 投影为 `(struct label size align)`，使 frame/emit
  在不知 declarations 时也能算 size/align；聚合表达式结果是指向存储的 `(ptr τ)` vreg，
  聚合复制/清零用 `copy-bytes` / `zero-bytes`；
- 聚合 global runtime init 仅进入 `#%image-init` 合成函数，其数据是普通 core fun；
  全局存储从 `(emit-module-data module)` 发射为 data items；`#:image-init?` 控制
  wrapper 是否生成/是否作为 boot 入口。

---

## 4. 后端分析产物

每个分析产物只保存自己的数据：

```scheme
(live-info
  (nvregs n)
  (live-in (bits ...))
  (live-out (bits ...))
  (call-live (v ...))
  (barrier-sites ((pos kind (v ...)) ...))
  (dead-pure (pos ...)))

(spill-map
  (slots ((slot id type kind name) ...))   ; newly created home slots
  (homes ((vreg slot-id) ...))             ; vreg -> home slot id
  (remat ((vreg const-operand) ...)))
```

- `cfg` 是独立 leaf，不再内嵌到 `live-info`；
- 需要 cfg 的消费者显式接收 `fun + cfg + live-info`；
- `backend-result` 组合 `final / cfg / live / weights / ra-problem / allocation /
  spill-map / spill-plan / diagnostics` 这些 leaf，不重复存；
- `frame-layout` 是每函数单独 record，`frame-map` 为 `((fun-label frame-layout) ...)`。

---

## 5. 组合原则

- 单 pass 输入尽量只含需要的 leaf：例如 `interference fun cfg live weights`；
- 模块级 driver 负责把 leaf 组合成 `rt-analysis` / `backend-result` /
  `module-backend-result`；
- 任何产物都可用 `equal?` golden，并且不依赖 hash 迭代顺序；
- 可选边界产物（scheme boundary adapter 等）不进入 rt trunk 的核心形状。

---

## 6. 当前落地状态

已按本文收敛：

- rt 前端：`rt-declarations` 与 `rt-module` 拆分；global 声明/定义拆成
  `global-decl` / `rt-global`；lower 显式接收 declarations/module/storage-plan；
- core IR：`(param slot-id)` 只引用 slot，不再复制 type/name；
- backend：`live-info` 去掉内嵌 `cfg`，消费 stage 显式接收 `fun + cfg + live-info`；
  `spill-map` 拆成 `slots` 槽定义、`homes` vreg→slot-id、`remat`。

已按本文收敛（macro 边界）：

- `macro-program` / `macro-module` / `macro-def` / `macro-binding` / `macro-*`、
  `module-graph` / `module-node` / `require-edge`、`macro-graph` / `macro-edge`、
  `phase-store` 都改为 tagged-list 数据；`phase-store` 的 opaque transformer
  value 是唯一显式 opaque leaf；
- `->datum` 视图继续把 syntax/scope/hname 投影成可打印数据。

syntax-layer（common）：

```scheme
(srcloc source start end)
(stx e scopes srcloc props)                 ; props = sorted alist
(scope id key kind interned?)
(scope-set scopes ids count code)
(key name id)
(module-id path phase defined-sym)
(hname space id spelling)
(binding kind payload hname)
```

- scope 的可变 binding table 是 expander 运行时状态，按 scope-id 放在侧表里；
  scope 数据本身是可打印 s-exp；
- `phase-store` 的 transformer/phase-language value 是唯一显式 opaque leaf；
- syntax `props` 用确定排序的 alist，构造器仍兼容 hash 输入。

待迁移：

- `common/module-spec` 的 `require-spec` / `provide-spec` 以及
  `macro/interface` 的 request/result 仍是 Racket struct；它们目前位于解析/协议
  内部，后续可继续收敛为 tagged-list。
