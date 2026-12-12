# 0005 · 前端语法 API 与 Racket 对齐

- **状态**：已接受
- **日期**：2026-12-09
- **修改**：`stable/01-syntax.md`（`datum->syntax` 契约；P1 增加 `syntax-local-context` / `syntax-local-phase-level`；明确 `syntax-local-introduce` 与 `local-expand` 的语义）

## 动机

boot-0/boot-1（`syntax-case`、`syntax-rules`、`syntax` 模板）需要两件事：

1. 在构造输出时，**保留模式变量对应的输入 syntax 的 scope**；
2. 用 `#f` 上下文构造“只在初始环境解析”的引入标识符。

旧实现中 `datum->syntax` 会先把整棵树 `syntax->datum` 再重建，嵌套 syntax 的 scope 全部丢失；且 ctx 必须是 syntax，宏作者无法得到空 scope。两者都会让用户级宏无法正确构造“部分输入 + 部分引入”的语法。

同时，P1 缺少读取当前展开上下文的标准入口，`syntax-local-introduce` 只翻转最内层 introduction scope，与 Racket 行为不一致。

## 决定

- `datum->syntax(ctx, d)` 采用 Racket 语义：
  - `d` 已是 syntax → 原样返回；
  - 非 syntax 的 pair/vector/原子 → 用 ctx 的 scopes、srcloc、properties 包装；
  - `ctx = #f` → 空 scope set、`#f` srcloc、空 properties。
- P1 增加：
  - `syntax-local-context()` → `'expression | 'module | 'top-level`（内部 `'top` 映射为 `'top-level`）；
  - `syntax-local-phase-level()` → 当前 phase。
- `syntax-local-introduce(s)` 翻转当前**全部** introduction scope（Racket 的 `flip-introduction-and-use-scopes` 去掉 use-site scope 部分；v1 尚未单独跟踪 use-site scope）。
- `local-expand(id, ctx)` 的 `ctx` 接受内部 `ectx`、`#f`，或 Racket 风格的 `'expression` / `'module` / `'top-level`。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S1** | 不变；`datum->syntax` 仍只产生 syntax 树 |
| **S3** | 不变；空 scope set 仍然回退到 initial env |
| **S4** | 不变；双重 flip 机制未改 |
| **S9** | 不变；新增的是 P1，不是编译器内置语法知识 |

## 兼容性

- `datum->syntax` 的调用方（`prim.rkt`、`generate-temporaries`、测试）行为不变；只有“传入含嵌套 syntax 的 datum”与“ctx = #f”两种情况获得新语义。
- 现有 `local-expand(id, ectx|#f)` 调用保持可用。
- `syntax-local-introduce` 在没有嵌套 introduction scope 时行为不变。

## 未解决

- `syntax-case` / `syntax-rules` / `with-syntax` 仍未实现；本变更只补齐其所需的语法构造与上下文读取原语。
- `let-syntax` / `letrec-syntax` 仍需要展开器支持局部语法绑定。
- use-site scope 尚未单独跟踪，`syntax-local-introduce` 只翻转 introduction scope。
