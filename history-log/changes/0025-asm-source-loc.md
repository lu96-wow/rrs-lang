# 0025 · asm 表达式源位置进入 code-map

- **状态**：已实现（阶段 1–7；逐条 asm 指令见 `0026`）
- **日期**：2026-12-11
- **修改**：`asm-expr` / `f-asm` / `i-asm` / `ar-region` 增加 `src`；`code-position` 增加 `src`
- **关联**：`0024`、`13`

## 0. 一句话

先把 `asm` 表达式的 `srcloc` 从表面语法带到 `i-asm`，再进入 `code-position.src`；
后续 `0026` 把粒度细化为 asm 块内逐条 raw 指令。

## 1. 数据

```text
asm-expr(type bind effects instrs src)
f-asm(type bind effects instrs src)
i-asm(bind effects instrs src)
ar-region(id binds fixed effects instrs src)
code-position(code instr address section-offset image-offset src)
```

- parse: `(stx-srcloc s)` 写入 `asm-expr.src`；
- typecheck / flow / lower / vasm / asm-region 逐层保留；
- `code-offset-map` 从 `i-asm.src` 写入 `code-position.src`。

## 2. 当前覆盖范围

- 一个 `(asm ...)` 表达式对应一个 `srcloc`；
- 该 srcloc 可以通过 `(code-label, i-asm)` 从 `image-result-code-map` 查到；
- asm 块内部逐条 raw instruction 的 srcloc 已由 `0026` 接入；
- 非 asm 的 BIR 指令由 `design/notes/srcloc-mapping.md` 阶段 6 的 lower 边界盖章。

## 3. 测试

`compiler/tests/machine-test.rkt` 增加：

- 从 BIR 中找到 `i-asm`；
- `i-asm-src` 是 `srcloc?`；
- `code-map` 中对应 `code-position.src` 也是 `srcloc?`。

`compiler/tests/run.rkt` 全通过。
