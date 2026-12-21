# 与 history 旧数据形状的对照与迁移原则

本文件用于实际重构时对照 `history/` 代码。旧形状是有价值的功能参考，但不再作为新契约。

## 1. 总原则

1. **保留语义，替换组织方式**：旧 pass 的算法可以逐步搬迁，但输入/输出改成 Entity/Facet + 强类型记录。
2. **拆大对象**：旧的 `macro-program`、`rt-program-analysis`、`storage-plan-module`、`backend-result` 等大包裹，拆成按实体/函数/模块的 facet。
3. **统一两个标准**：
   - 所有位置/报错统一用 `srcloc`/`origin`；
   - 所有名称/绑定身份统一用 scope/hname 解析后的 `symbol-id`/`local-id`/`field-id`。
4. **打印分离**：旧的 `->datum` 习惯改为注册 view；`sexp` 仅用于调试/测试快照。
5. **禁止重新引入隐式状态**：旧 context hash、mutable scope table、lowering state 只留在 translator 内部，不跨层传递。

## 2. 旧形状映射表

| history 旧形状 | 新架构落点 | 迁移说明 |
|---|---|---|
| `(srcloc source start end)` | `srcloc` | 成为全项目唯一位置类型 |
| `(src source start end)` | `srcloc`（AST 节点字段） | 不再维护第二套 src 标签 |
| `(stx datum scopes srcloc props)` | `syntax-node` 实体 + `syntax/tree` facet | datum/children 用 ID 图；scope/span/props 保留 |
| `(scope-set ...)` / `(scope ...)` | `scope-set` / `scope` 记录 | 身份模型保留，作为统一卫生标准 |
| `(hname space id spelling)` | `hname(space, key, spelling)` | 身份相等忽略 spelling |
| `(module-ref path phase defined-sym)` / `(local-ref ...)` | `symbol-id` / `local-id` / `field-id` | 解析后的稳定 ID 进入语言/core 层 |
| `(module ...)` 语法 form | `module-header` + `module-draft` + `syntax/tree` | 模块身份与语法树分离 |
| `#%utf8/#%string/#%bytes/#%vector` | `literal-syntax` 节点 / `char-value` 等 | 保留归一化字面量语义，不作为打印契约 |
| `(module-graph ...)` | `module-graph` 记录 + 索引 facet | 保留完整节点/边；集合顺序显式 |
| `(macro-graph ...)` | `macro-edge` 派生索引 | 从 module-graph 投影，可重算 |
| `(macro-program ...)` | 多个 module facets：`module/expanded-syntax`、`macro/interface`、`module/graph`、`expansion/order`、`phase/values` | 不再由单一巨大对象承载 |
| `(macro-module ...)` | `expanded-module` + `macro-def`/`macro-interface`/`module/protocol` facet | 语法/宏/协议信息分离 |
| `(phase-store ...)` | `phase-value` 实体索引 | 值仍是不透明叶子；打印只用 `opaque-datum` |
| `(rt-declarations ...)` | `declaration-index` + 每 symbol 的 `symbol/declaration` facet | 类型/函数/全局/结构/导出/导入按实体拆分 |
| `(struct-decl key size align fields)` | `struct-decl` + `struct-field` 实体 | field 身份用 `field-id` |
| 类型 `(bnum/ptr/struct/array/vector/...)` | 强类型 type records | 保留类型身份；投影到 core type 显式化 |
| `(rt-module path globals funs)`（raw/checked/typed） | 每 function/global 的 `raw-ast`、`typed-ast`、`optimized-ast` facet | 不再用同一外层容器表示三个阶段 |
| `(ast tag src type fields...)` | `ast-node` + 变体 payload 记录 | 保持 tag 语义，位置统一 srcloc，引用用 ID |
| `(place ...)` | `place-node` 变体记录 | 字段/变量/下标/解引用保持语义 |
| `(typed-fun ...)` / `(typed-formal ...)` | `function-id` + `local-id`/`param` 记录 | 函数/形参身份实体化 |
| `(storage-plan-module ...)` / `(storage-plan ...)` | `(function, function/storage)` | per-function 存储计划；vreg/slot/param 记录 |
| `(rt-program-analysis ...)` | 模块索引 + entry facet + provider decl 查询 + core 索引 | 按需查询，不再整体拷贝 |
| `(core-module path globals funs)` | `core-module-index` + `function/core` + `global/core` | 跨实体只引用 ID |
| `(core-fun ... vregs slots blocks ...)` | `core-function` / `core-block` / `core-instr` 记录 | operand 用 variant 记录 |
| `(v/s/g/c/i/p ...)` operand | `vreg-operand`/`slot-operand`/... 记录 | 不再用 tagged list |
| `(cfg/live-info/weights/ra-problem/allocation/spill-map/spill-plan)` | 同语义的记录 + per-function facet | 保留分析逻辑，按函数按需查询 |
| `(backend-result ...)` | 各分析 facet 的按需集合 | 不再作为阶段大结果 |
| `(frame-layout ...)` / `(frame-map ...)` | `frame-layout` + `(function, function/frame)` | 函数级帧布局 facet |
| `(asm (label/insn/raw ...))` | `asm-program` + asm item 变体 | 保留机器汇编语义，不用 s-exp tag |
| `(world-artifact ...)` / `(section ...)` | `world-artifact` / `section` 记录 | 保留 artifact 边界；正式 encode/decode |
| `(export/import/code-abi/param/ret ...)` | L1 export/import/code-abi 记录 | 保留 raw ABI 规则，不变 |
| `(image-plan ...)` / `(ref ...)` | `image-plan` / `image-ref` 记录 | 保留 L3 组合规则 |
| `(image base entry segments symbols bytes)` | `image` 记录 | 保留镜像字段；bytes 视图摘要 |
| `(compilation ...)` | `compile-store` + 请求的最终 `image` facet | driver 不再返回单一大结构作为核心契约 |
| `diagnostic` 大结构 | `diagnostic` 记录 + 独立 store | kind/severity/owner/srcloc/origin/code/message/data 规范化 |

## 3. 旧实现中需要特别清理的点

1. **同一 tag 兼多阶段**：旧 `rt-module`、`ast`、`core-fun` 阶段区分靠外部 flow key。新架构按 facet 区分（如 `raw-ast`/`typed-ast`/`optimized-ast`、`core`/`final`）。
2. **内部/展示 alist 双视图**：旧 `macro-program` 的原始 modules 与 `->datum` 视图不一致。新架构只用强类型记录，view 单独定义。
3. **位置类型混杂**：旧 `srcloc`、`src`、diagnostic srcloc、compiler-site 多套。新架构统一 `srcloc` + `origin`；编译实现位置仅调试字段。
4. **身份/展示混杂**：旧代码里多处 display name/spelling 与 key/label 并存。新架构在语言层入口就解析为稳定 ID，下游只传 ID。
5. **重复信息**：旧 `macro-module.protocol` + `macro-module.interface` + `module-graph` 重复；旧 declarations + AST types 重复。新架构规定每个 facet 单一所有者，其他层按引用查询。
6. **大对象包裹**：旧 `backend-result` 把每阶段完整分析串一起，但下游只用少数字段。新架构按 function-id 提供 facet，按需取用。
7. **全局可变/隐式上下文**：旧 `scope-world`、pctx、lstate 只在 translator 内部使用；不进入 store value 或跨层数据。
8. **打印即契约**：旧代码有大量 `->datum` 被测试/流程依赖。迁移时将这些改成 view，并确保语义逻辑不解析 view 输出。

## 4. 推荐迁移顺序（保持可测试的功能等价）

1. 先实现 `core/source` 的 `srcloc`/`source-unit` 和 `core/info` 的 Entity/Facet/CompileStore/Schema/View 基础；
2. 把 rt reader 改为产生 `module-header`/`module-draft`/`syntax/tree`/`module/protocol-forms` facet；
3. 把 macro 前端改为产生 `module/expanded-syntax`/`macro/interface`/`module/graph`/`expansion/order` facet；
4. 把 rt declare/parse/check/optimize/storage/lower 逐 pass 改成 facet 输入输出，保持旧算法；
5. 把 core IR/backend 改为记录 + per-function facet；先保持分析算法不变；
6. 把 world/link/image 改为记录 artifact 和正式 encode/decode；
7. 在此过程中同步补 view 注册表和打印测试，作为每层的 golden/调试能力。

## 5. 不变量

| ID | 不变量 |
|---|---|
| MG1 | 迁移过程中不得重新用 s-exp 作为层间输入契约 |
| MG2 | 旧算法语义可保留，但数据归属/身份/位置按新模型重构 |
| MG3 | 每迁移一层，补该层 facet schema、validator、view 与诊断 |
| MG4 | 兼容性仅通过 view/导出工具提供，不保留旧内部形状作为主数据路径 |
