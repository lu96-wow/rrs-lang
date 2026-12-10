# 0015 · 整数属性的 BIR/后端骨架

- **状态**：已接受（骨架已落地）
- **日期**：2026-12-10
- **修改**：`stable/08-pipeline.md`、`stable/13-backend.md`
- **关联**：`0014`、`07 §2`、`T5 §6`、`common/bir.rkt`

## 决定

把 `0014` 的 bnum 属性继续传到 BIR 和后端：

1. BIR 增加 `i-norm`：

   ```racket
   (struct i-norm (dst src type))
   ```

   把 `src` 的低 `bnum.width` 位按 `signed?` 规范化后写入 `dst`；
   `width = 64` 时是 no-op。

2. `i-binop` 的 `op` 增加 `divu` / `remu`。
   `lower` 根据结果类型选择：
   - `b* / b*` → `divu`
   - `b* rem b*` → `remu`
   - `s* / s*` → `div`
   - `s* rem s*` → `rem`

3. `i-cmp` 的 `cc` 增加 `ltu/leu/gtu/geu`。
   `lower` 根据操作数属性选择：
   - `b*`、`ptr` → `ltu/leu/gtu/geu`
   - `s*` → `lt/le/gt/ge`

4. `lower` 在窄整数（width < 64）上插入规范化：
   - 算术/位运算/`neg`/`bnot`/`shl`：结果 `i-norm`；
   - `shr`：源先按 unsigned 规范化，再逻辑右移；
   - `sar`：源先按 signed 规范化，再算术右移；
   - `truncate/zext/sext/bitcast`：按 source/target width 和 signedness 展开。

5. 后端：
   - `divu/remu` 发 `divu/remu`；
   - `ltu/leu/gtu/geu` 发 `sltu` 系列；
   - `i-norm` 发 `slli` + `srli`/`srai`。

## 当前边界

- 这是**结构化骨架**，不改变 `rt` 的帧布局、调用约定或 code-desc。
- `INT_MIN / -1` / 除零 / 溢出按 `0016` 不做运行时检查；`0015` 只保留 BIR/后端骨架。
- `i-norm` 每处窄整数运算增加 2 条指令；后续可合并/消除冗余 norm。
- e2e 仍只覆盖既有样例；新增用例目前是 BIR 级断言。

## 影响

- `common/bir.rkt`：新增 `i-norm`，扩展 binop/cmp 名字集合。
- `bir/lower-rt.rkt`：属性选择 + 规范化插入 + 转换 lowering 修正。
- `bir/slot-regs.rkt`：`i-norm` 的 use/def。
- `backend/emit.rkt`：`divu/remu`、无符号比较、`i-norm` 发射。
- 测试：`lower-test` 断言 `i-norm`、`divu/remu`、`ltu/lt`、指针比较。
