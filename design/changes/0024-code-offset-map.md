# 0024 · BIR 指令到镜像地址的映射

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：`compiler/backend/emit.rkt`、`compiler/backend/api.rkt`、`compiler/driver/image.rkt`
- **关联**：`13`、`0023`

## 0. 一句话

发射时为每条 BIR 指令记录 code-relative mark；link 后解析为绝对地址、section offset 和 flat image offset，并暴露在 `image-result.code-map`。

## 1. 决定

1. `b-section` 增加 `marks`：
   - text section 的每个 mark 是 `(code-label bir-instr code-relative-offset)`；
   - data/asm section 的 marks 为空。
2. `emit-bir-code` 在发射每条 BIR 指令时记录 mark：
   - `i-label` 的 mark 指向同一位置；
   - `i-asm` / call 等多 native 指令项的记录点是该项的起始位置；
   - 指令大小用 `instruction-size` 逐条计算，label 占 0。
3. `code-offset-map`：
   - 从 link 表解析 code label 和 section head 的地址；
   - 输出 `code-position(code, instr, address, section-offset, image-offset)`；
   - key 为 `(list code-label bir-instr)`。
4. `image-result` 增加 `code-map` 字段。

## 2. 边界

- 当前 key 是 BIR 指令对象，不是源位置；
- source loc → BIR 指令的映射还未接入；
- asm 模块 section 没有 per-instruction mark；
- `i-asm` 内部 native 指令还没有细化 mark。

## 3. 测试

`compiler/tests/machine-test.rkt` 现在验证：

- `image-result-code-map` 非空；
- machine 中的一条 BIR 指令可以通过 `(code-label, instr)` 找到 `code-position`；
- absolute / section / image offset 都是有效整数。

`compiler/tests/run.rkt` 15 项全通过。
