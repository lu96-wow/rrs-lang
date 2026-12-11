# 0021 · rt `cond`：语言 prelude 宏与常量分支消除

- **状态**：已接受
- **日期**：2026-12-12
- **修改**：`syntax/expand.rkt`（语言 prelude 数据安装）、`driver/expand-program.rkt`
  （按 `lang` 选择 prelude）、`lang/rt/prelude.rkt`、`lang/rt/optimize.rkt`、
  `lang/rt/flow.rkt`、`driver/analyze-program.rkt`、`stable/07`、测试
- **关联**：`01 §7`、`07 §3`、`0019`

## 问题

`rt` 需要 `cond`。它不应成为 parser 的 core form：`07 §3.1` 已把
`cond` 归入 prelude 糖，`0019` 又规定通用展开器不认识语言 core form。
但当前实现只有 phase-1 的通用 `cond` transformer，phase 0 只安装
`define-syntax`，因此 rt 模块用不到它。

另外，`cond` 的 test 经常是编译期可判定的（例如 `(= (sizeof S) 8)`）。
如果在 BIR 里留下比较和条件分支，`cond` 就失去了静态选择的意义。

## 决定

1. **`cond` 放在 rt language prelude，不放进通用 expander，也不进 `rt/parse.rkt`。**
   - `lang/rt/prelude.rkt` 暴露 `rt-prelude-macros`（名字到 transformer 的表）。
   - `expand-module` 接受 `#:prelude-macros`；这些宏安装在 module scope 之外的
     独立 prelude scope 上。用户模块定义按 scope-set 子集关系遮蔽 prelude 名。
   - `expand-program` 按模块 `lang` 选择 prelude 数据。展开器仍不调用任何语言
     parser/typechecker；prelude 只是数据。

2. **语义按 Chez/Racket 的 clause 形状，落在 rt 的 core form 上。**
   - `[test expr ...]` → `(if test (begin expr ...) rest)`；
   - `[test]` → 用带 `bool` 类型的 `let` 临时量返回 test；
   - `[test => recv]` → 同一临时量，命中时 `(lambda-ptr-call recv t)`；
   - `[else expr ...]` 必须最后；无 clause 或无 `else` 落空为 `void`。
   - `rt` 没有隐式真值，test 必须是 `bool`；`=>` 的 receiver 必须是 lambda-ptr。

3. **常量 test 在 typecheck 后折叠，在 flow 中去掉分支。**
   - `rt/optimize.rkt` 折叠操作数全为字面量的纯原语，包括
     `sizeof` / `alignof` / `offsetof` / `array-bytes`、整数算术/比较、布尔运算、
     转换。
   - `flow.rkt` 把 test 为字面布尔值的 `f-branch` 改成 `f-jump`；core CFG
     的可达性分析随后裁剪死块。非恒定分支保持原 `then`-fallthrough 顺序。
   - 只折叠可证明无副作用的表达式；除零、越界移位等不能安全确定的情况保持原样。

## 不变量

- 通用 `syntax/` 仍不依赖 `rt`；rt prelude 由 driver 作为数据传入。
- 用户模块定义可以遮蔽 `cond`；prelude 宏不进入 `provide` / module graph。
- `cond` 不再出现在 syntax-stream；语言 consumer 只看到 `if` / `begin` / `let`。
- 全常量 test 的 `cond` 不产生 BIR 条件分支。

## 测试

- `compiler/tests/rt-cond-test.rkt`：展开形状、test-only、`=>`、else 位置、
  非 bool test、分支 join、局部 `define`、用户遮蔽、常量 test 无 `i-brz`、
  运行时 test 保留分支。
- `compiler/tests/run.rkt` 纳入该测试；完整测试与 QEMU 样例通过。
