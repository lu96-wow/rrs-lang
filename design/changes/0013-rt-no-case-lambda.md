# 0013 · `rt` 明确不做 `case-lambda`

- **状态**：已接受
- **日期**：2026-12-10
- **修改**：`stable/07-rt-lang.md`、`rejected.md`
- **关联**：`01`（v1 core form）、`04`（code-desc / arity）、`06`（原语）、`08`（define-fun）、`12`（procedure 类型）、`T1`

## 决定

1. `rt` 不实现 `case-lambda`，也不实现多 arity `define-fun`。
   函数定义保持一组 formals + 一个返回类型；需要多个入口时用不同 `define-fun` 名字或显式 wrapper。
2. `lambda-ptr` 继续只携带单一精确签名，不引入 arity mask / 多 arity 分派。
3. `case-lambda` 是 `scheme` profile 的语言能力；将来在 `scheme` 层实现，不反向要求 `rt` 的函数 ABI 支持多 arity。

## 理由

- `rt` 没有一等函数 / 闭包；`case-lambda` 的主要价值（一个过程值按 arity 分派）在 `rt` 里被削弱为静态直接调用的语法糖。
- 直接调用在编译期已知 arity；不同函数名或 wrapper 已足够。
- 间接调用经 `lambda-ptr`；当前调用者按 code-desc / layout 建帧。多 arity 需要改 code-desc、frame layout 和调用协议，收益不足。
- 变参 / rest 还需要参数 list 分配与 GC，属于更大的改动，v1 已明确不做。

## 不做

- 多 arity `lambda-ptr`；
- rest / 变参 / `apply`（继续由 `T1` 跟踪）；
- 为 `case-lambda` 增加新的 core-expr 节点或 BIR 指令。

## 影响

- `rt` 继续把 `case-lambda` 当作非法 / 未知形式报错。
- 不改变任何不变量；`04 §3` 的 `N == rn` 单 arity 检查保持不变。
