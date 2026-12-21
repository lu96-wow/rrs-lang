# 每层可打印：视图注册表与 s-exp 投影

在新架构中，s-exp 不再是层间契约，而是编译器的一个**可观察能力**：任何已注册 facet 都可以被投影成确定性的可打印视图。

## 1. 定位与原则

```text
CompileStore
   │  (entity, facet) -> 强类型 value
   ▼
View Registry
   │  view-id (sexp / summary / deps / ...)
   ▼
Printable Tree / Text
```

原则：

1. **打印只读**：view 不能修改 store，不能成为 translator 输入。
2. **打印是派生**：同一 value 可以有多个 view；`sexp` 只是其中一种。
3. **确定性**：输出字段顺序、集合顺序固定；禁止输出 hash 遍历顺序、指针/宿主对象地址。
4. **按需粒度**：可按实体、按 facet、按依赖树打印子图，不要求先组装整个阶段结果。
5. **不承诺可逆**：调试 view 不是持久化格式；持久化 artifact 用专门的 encode/decode。
6. **不透明对象显式化**：phase transformer、box、Racket 过程、编译会话 mutable 状态只能打印为稳定占位/摘要。

## 2. View 注册结构

```racket
(struct view-spec
  (id              ; view-id：sexp | summary | deps | tokens | ...
   facet           ; 适用 facet symbol；或 'any
   entity-kind     ; 适用 entity 类型；或 'any
   run             ; (value store -> printable)
   deterministic?)
  ...)

(struct view-registry
  (specs)          ; hash[(view-id . facet) -> view-spec]
  ...)
```

注册入口示例（语义示意）：

```racket
(register-view!
  '(sexp . module/expanded-syntax)
  (lambda (value store)
    ...))
```

## 3. 公共可打印树约定

`s-expr` 视图输出普通 Racket datum（list/symbol/number/string/boolean/byte 摘要），但它是 view 的返回值，不是内部数据模型：

- 每个 view 顶层包含稳定的 `view` 标记、facet、实体身份；
- 身份（hname/symbol-id/local-id/label）按规范结构打印，spelling 作为附加显示项；
- 位置统一打印为 `srcloc` 的视图；未知位置打印 `#f`；
- 集合按语义顺序打印；
- 大 bytes/image 使用长度 + 摘要，默认不展开完整字节；
- 循环依赖引用打印为 ID 引用，不无限展开。

推荐的顶层形状（仅作为各 view 的约定）：

```text
(view <view-id> <facet> <entity> <payload>)
```

例如：

```text
(view sexp module/expanded-syntax
      (module (/ abs lib util.rt) rt)
      ...)

(view summary function/frame
      (function <function-id>)
      ((size 96) (align 16) (header 24) ...))
```

后续具体打印格式可以按可读性调整，但必须保持“稳定、确定、不依赖内部对象布局”。

## 4. 各层建议视图

| 层 / facet | `summary` | `sexp` | 其他 |
|---|---|---|---|
| `module/header` | 模块路径/语言/源 | 身份与 header 位置 | — |
| `syntax/tree` | 顶层 form 数/错误 | 节点树（kind/children/srcloc） | 可按 node-id 打印子树 |
| `module/protocol-forms` | require/provide 数 | form 索引 + 解析路径 | — |
| `module/graph` | 节点/边数量、环诊断摘要 | 节点 + require edges | 按 from/to/phase 查询 |
| `macro/interface` | 导出数量 | 导出/导入身份（hname） | — |
| `phase/values` | entry 数 | hname + opaque 占位 | 不展开过程 |
| `symbol/declaration` | 名称/类型/标签 | 身份 + 声明 payload + srcloc | — |
| `(type-id, struct/layout)` | 大小/对齐/字段数 | 字段 field-id/offset/type | — |
| `function/raw-ast` / `typed-ast` / `optimized-ast` | 节点数/函数名 | 按 ast-id 递归树（引用 ID） | 可按 ast-id 打印子树 |
| `function/storage` | vreg/slot/param 数 | vreg/slot/param/sret 表 | — |
| `function/core` | blocks/instrs 数 | block 列表 + 指令/operands | 可按 block 打印 |
| `function/cfg` | block/edge 数 | entry/labels/blocks/rpo/positions | — |
| `function/live-info` | barrier/dead 数 | 每 block live-in/out bitset（ID 列表） | 可按 position 查询（若实现） |
| `function/ra-problem` | k/nvregs/candidates | adj/cost/moves/fixed/spillable | — |
| `function/allocation` | colored/spilled 数 | colors/spilled/stats | — |
| `function/spill-map` / `spill-plan` | slots/homes/segments 数 | 完整映射/segments | — |
| `function/frame` | size/align/header | params/slots offset | — |
| `function/final` | 指令数 | 最终指令（含 preg） | — |
| `module/asm` | item 数 | label/insn/raw 序列 | 可按 label 查询 |
| `module/data` / `metadata` | item 数 | data items | bytes 摘要 |
| `world/artifact` | sections/exports/imports 数 | sections + export/import + items 摘要 | 可按 section 打印 |
| `world/link-table` | export/import 数 | 已解析表 | — |
| `image/plan` | worlds/entry 摘要 | refs + section-order | — |
| `image` | base/entry/size | segments/symbols + bytes 摘要 | 可只打印 symbols |
| `diagnostic` | `kind/code/srcloc` | 完整诊断字段 | `text` 渲染面向用户 |

## 5. 命令行/调试入口（设计）

建议 driver 提供统一打印请求，而不是每层写独立 dump：

```text
--print <entity-kind>:<entity-id>[:<facet>][@<view-id>]
--print-deps <entity-kind>:<entity-id>[:<facet>]
--print-layer <reader|macro|rt-declare|rt-parse|rt-check|rt-storage|rt-lower|backend|world|image>
--print-store <facet-pattern>
```

示例：

```text
--print module:/abs/lib/util.rt:module/graph@sexp
--print function:<fn-id>:function/core@sexp
--print function:<fn-id>:function/frame@summary
--print function:<fn-id>:function/cfg@sexp
--print-deps function:<fn-id>:function/final
```

`--print-deps` 沿 `info-entry.deps` 反向遍历，用于回答：

- 这个 frame 布局依赖哪些函数/类型/声明？
- 这个 core 指令来自哪个 AST 节点和 `srcloc`？
- 这个 world export 依赖哪些函数/布局信息？

## 6. 与诊断文本的关系

- 面向用户的错误输出由 `diagnostic` 的 `kind`/`code`/`message` + `srcloc` 渲染；
- 默认输出“错误类型 + 用户源位置”；
- `--debug-errors` 可附加 translator-id、`origin` 链和编译实现位置（compiler-site），但后者不是语义数据的一部分；
- 打印的 `sexp` view 不参与诊断决定，只帮助调试/测试快照。

## 7. 不变量

| ID | 不变量 |
|---|---|
| PR1 | 打印/视图是派生只读能力，不能回灌为 translator 输入 |
| PR2 | 每个 facet 至少注册一种确定性视图；`sexp`/`summary` 为推荐默认视图 |
| PR3 | 视图输出顺序确定；不泄漏 hash 顺序、对象地址、可变宿主对象 |
| PR4 | 不透明 phase 值/过程只打印占位；不在视图中序列化 |
| PR5 | 需要交换/持久化的 artifact 必须使用显式 encode/decode，不能依赖调试视图 |
| PR6 | 所有诊断/视图中的源位置统一来自 `srcloc`/`origin` |
