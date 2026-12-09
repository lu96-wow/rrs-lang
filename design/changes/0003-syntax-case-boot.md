# 0003 · boot-0/boot-1 原型：syntax-rules / syntax-case

- **状态**：已接受
- **日期**：2026-12-09
- **修改**：无（未改动 `stable/` 条款；实现 `stable/01-syntax.md §7` 的 boot-0/boot-1 层）

## 动机

`01 §7` 规定 `syntax-case`、`syntax-rules`、`syntax` 由 boot-0/boot-1 提供，而不是由展开器内置（**S9**）。在自举加载机制（多 module / `require`）就绪前，先用宿主 Racket 实现一层语义等价的原型，验证 P1 是否足够，并让用户宏可以立即使用声明式模式。

## 决定

- `syntax-pattern.rkt`：只依赖 syntax 对象的模式/模板辅助层（`split-syntax-list`、`pattern-vars-syms`、`pattern-var-ids`、syntax list 构造）。
- `syntax-rules.rkt`：phase-1 `syntax-rules` 宏 + `syntax-rules-impl` 原语；支持 literals、`_`、datum pattern、proper/improper list、vector、一层 ellipsis。
- `syntax-case.rkt`：phase-1 `syntax-case`、`with-syntax`、`syntax` 宏。
  - `syntax-case` 展开为普通 phase-1 代码，模式变量是 `let` 绑定。
  - 当前模式变量 alist 保存在 phase-1 全局变量 `#%syntax-case-bindings`；嵌套展开 `append` 新绑定并保存/恢复旧值。
  - `(syntax tmpl)` 读取该 alist 并调用 `syntax-case-template`；因此内层 `with-syntax` 的模板仍能看到外层模式变量。
  - `with-syntax` 把表达式的值用 `datum->syntax` 包成 syntax list，再交给 `syntax-case` 匹配。
- `prelude.rkt` 只在 phase 1 安装 `syntax-rules`、`syntax-case`、`with-syntax`、`syntax`；phase 0 不暴露。
- `#%syntax-case-bindings` 是 phase-1 变量，在每个 phase-1 root frame 初始化为 `'()`。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S8** | 不变；这些名字只在 phase 1 安装，phase 1 代码不进入 parse |
| **S9** | 不变；实现是库/宿主 boot 层，不是展开器内置语法知识 |
| 新增 | 无 stable 级不变量；`#%syntax-case-bindings` 是内部 boot 变量 |

## 兼容性

- 现有 `#%define-syntaxes` + `(lambda (stx) ...)` transformer 继续可用。
- `syntax-rules` / `syntax-case` / `with-syntax` / `syntax` 目前是宿主原型，尚未被 prelude 自身使用；后续可把 prelude 的 `define`、`let`、`cond` 等改写为 `syntax-rules`。
- 不支持：嵌套 ellipsis 模板、fender、`quasisyntax`、自定义 ellipsis 标识符、`(... ...)` 转义。

## 未解决

- in-language boot-0/boot-1 自举仍需要多 module/`require` 或等价的加载机制。
- 嵌套 ellipsis 模板需要带深度的模板展开器；当前匹配侧可处理部分嵌套，模板侧只支持一层。
- `syntax-case` body 中若发生 phase-1 异常，`#%syntax-case-bindings` 的恢复会跳过；后续可改成宿主 `dynamic-wind` 包装的 `call-with-syntax-case-bindings`。
