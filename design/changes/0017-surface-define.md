# 0015 · 表面 `define`：自动归一为 `define-var` / `define-fun`

- **状态**：已接受
- **日期**：2026-12-10
- **修改**：`stable/07-rt-lang.md`（§3.1 糖）、`stable/08-pipeline.md`（§2.1 块与作用域）、`compiler/rt/desugar.rkt`（新增）、`compiler/rt/`（scope/parse 调用）、`compiler/rt/README.md`、`examples/rt/`
- **关联**：`07 §3`、`08 §2.1`、`0011`（Q10）

## 问题

`rt` 的 core-expr 只应认识 `define-var` / `define-fun`；这是 `0011` Q10 的结论，也是
scope/parse/typecheck 能保持简单的关键。但用户写代码时不应该被迫记住两个名字。
希望表面只写一个 `define`，由编译器判断它是变量还是函数。

## 决定

1. **core 不变**：`define-var` / `define-fun` 仍是 core-expr 的唯一变量/函数声明形式。
   类型检查、flow、BIR 及其后的所有层都不认识表面 `define`。

2. **增加一层纯语法归一**，只在**声明位置**调用：

   ```scheme
   (define (τ name) [init])                     ; 变量（init 可省略）
     ══> (define-var (τ name) [init])

   (define (f (τ x) ...) τ body ...)            ; 函数
     ══> (define-fun f ((τ x) ...) τ body ...)

   (define f (lambda ((τ x) ...) τ body ...))   ; 函数的 lambda 写法
     ══> (define-fun f ((τ x) ...) τ body ...)
   ```

   归一发生在模块体/块顶层的声明扫描里；`parse-expr` 及以下只见到 core form，不会见到 `define`。

3. **声明位置由上下文决定，不由宏模式决定**：
   - 模块体顶层：`define` 可以归一成 `define-var` 或 `define-fun`；
   - 块顶层（`define-fun`/`define` 的函数体、`begin`、`when`、`while`、`let` 的 body）：
     `define` 只能归一成 `define-var`；块内函数定义报错（`08 §2.1`）。

4. **判定顺序**：
   1. 第二个元素是 `(f (τ x) ...)`、后面跟返回类型 → 函数；
   2. `(define f (lambda ...))` → 函数；
   3. 第二个元素是 `(τ name)`、`name` 是符号、`τ` 能解析成已声明类型 → 变量；
   4. 否则报错。

   `τ` 必须是已声明类型；与类型名同名的函数定义仍然报错。判定使用类型环境，
   不靠“长得像类型”猜测。

5. **不恢复裸声明**：不重新引入 `(τ name)` 这种上下文敏感形式。
   表面声明必须写 `define`、`define-var` 或 `define-fun` 之一。

## 为什么不是宏

- `rt` 的 v1 前端不走 expander（`compiler/rt/parse.rkt` 头注释）；把这条糖放进
  prelude 宏会要求先把 rt 接到完整展开器。
- 变量/函数判定需要“当前是否在声明位置”和“`τ` 是否已声明”，两者都是上下文信息，
  宏模式匹配看不到（`07 §3.1` 已明确禁止由宏判定）。
- 因此单独放在 `compiler/rt/desugar.rkt`，由 scope/parse 在声明扫描时调用：归一是纯语法变换，
  不引入 phase、卫生或宏展开；`desugar.rkt` 只接收一个“类型能否解析”的回调，不反向依赖 scope。

## 测试

- 模块级三种表面 `define` 分别得到 `define-var` / `define-fun`；
- 块顶层 `define` 的 letrec 绑定与源码顺序初始化；
- 块内函数定义、未知类型名、多个 initializer、函数名与类型名同名均报错；
- 归一后的 `rt-module` 可继续通过 typecheck；
- `examples/rt/` 全部改用表面 `define`，由 QEMU e2e 覆盖完整编译/运行链路。

## 不在本变更内

- 从 initializer 推断变量类型（`rt` 仍要求显式 `τ`）；
- `(define name : τ expr)` 之类的替代变量语法；
- 把 `define` 接入 `scheme` profile 的 expander / prelude；
- 宏、用户自定义声明形式。
