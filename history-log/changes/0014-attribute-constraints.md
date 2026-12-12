# 0014 · bnum 属性约束层（阶段 A）

- **状态**：已接受
- **日期**：2026-12-10
- **修改**：`stable/07-rt-lang.md`、`stable/08-pipeline.md`、`stable/12-modules.md`
- **关联**：`07 §2`、`08 §3`、`T5 §6`、`notes/archive/rt-syntax-ast-reference.md` 第 18/19 条

## 决定

1. 整数类型统一表示为 `bnum(width, signed?)`：
   - `width ∈ {8,16,32,64}`
   - `signed? ∈ {#t,#f}`
   - `b8/s8/...` 只是规范实例；`bnum` 是内部族名，不是表面类型。

2. 两个整数类型“本质相同”当且仅当 `width` 和 `signed?` 都相同。
   - 不做隐式整数提升、不混合宽度、不混合符号。
   - 换宽度/符号只能走 `truncate` / `zext` / `sext` / `bitcast`。

3. 整数字面量创建受限属性变量：
   - 只能绑定到 `bnum`，不能变成 `bool`/`ptr`/`val`/`struct`/`array`/`lambda-ptr`。
   - 未约束时默认 `s64`。
   - 收口后检查 literal 值是否落在推断出的 `(width, signed?)` 范围内；超出范围要求显式 `truncate`/`bitcast`。

4. 转换约束：
   - `truncate τ e`：`e`、`τ` 都是 bnum；`τ.width <= e.width`。
   - `zext τ e`：`e` 是 unsigned bnum；`τ` 是 bnum；`τ.width > e.width`。
   - `sext τ e`：`e` 是 signed bnum；`τ` 是 bnum；`τ.width > e.width`。
   - `bitcast τ e`：`e`、`τ` 都是 bnum；`τ.width = e.width`。

5. 算术、位运算、比较、赋值、传参、返回、`load`/`store` 继续要求“完全同类型”；
   `join` 也走同一套统一规则，不再对 `IntVar` 做特殊放行。

## 理由

- 旧 `IntVar` 实际可以和任意类型统一；例如非 return 位置的 `(if c struct-value 1)`
  可能把 literal 静默绑成 struct。属性变量必须带域。
- `truncate/zext/sext/bitcast` 之前只检查“源是整数”，没有检查宽度/符号关系。
- 字面量默认 `s64` 后，如果上下文是 `b8`，需要检查值是否真的能放进 `b8`。
- 显式转换是 `rt` 不引入隐式提升/符号混合的唯一出口，必须由类型层约束。

## 不在本变更内

- backend 的无符号比较（`sltu`）、无符号除法（`divu/remu`）。
- `b8/b16/b32` 算术结果的宽度规范化/回绕。
- `shl/shr/sar` 的额外 signedness 限制。
- 泛型 `bnum` 表面类型或函数级多态。

这些属于阶段 B，见 `T5 §6`。

## 影响

- `common/type.rkt`：bnum 显式属性、`bnum-width` / `bnum-signed?` / `type-bnum-attr`。
- `rt/typecheck.rkt`：
  - `unify!` / `join` 统一走属性域检查；
  - `never` 作为 bottom 吸收；
  - 转换宽度/符号检查；
  - literal 范围检查。
- 不改变 BIR/后端指令；现有比较/除法的有符号行为仍是阶段 B 的已知缺口。
