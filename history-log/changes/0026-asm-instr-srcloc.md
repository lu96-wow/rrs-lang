# 0026 · asm 内部逐条指令的 source

- **状态**：已实现
- **日期**：2026-12-11
- **修改**：`common/bir.rkt`、`lang/rt/parse.rkt`、`asm-region/`、`vasm/elaborate.rkt`、
  `backend/emit.rkt`、`tests/srcloc-test.rkt`
- **关联**：`0025`、`design/notes/srcloc-mapping.md` 阶段 7

## 0. 一句话

把 `asm` 块内每条 raw 指令的 `srcloc` 从 parse 一直带到 native listing；同一
`i-asm` 展开出的不同 native 指令不再共享唯一的块级 `src`。

## 1. 数据

```text
asm-expr.instrs / f-asm.instrs / i-asm.instrs : (listof asm-instr)
asm-instr(datum, src)
ar-region.instrs : (listof asm-instr)
ar-instr(datum, reads, writes, required, src)
```

- `asm-instr` 放在 `common/bir.rkt`，因为 parse、BIR、asm-region、vasm、emit 都要用；
- parse 对每条指令写 `(asm-instr (stx->datum i) (src-of i))`；
- 宏生成、没有 srcloc 的指令通过 `src-of` 继承当前 asm 表达式的来源；
- asm-region 的 `ar-instr` 保存 `asm-instr.src`；
- vasm 用 `native-fn` 把一条 raw 指令展开成多条 native 时，每条 native
  包装成 `(asm-instr native raw-src)`；
- `fixed-reg` 不产生 native，仍不进入 listing。

## 2. 发射

`emit-asm-lines` 返回：

```text
(values native-insns lines)
lines : (listof native-line)
native-line(rel, datum, src)
```

- raw 指令展开出的 native 使用该 raw 指令的 `src`；
- region 边界的 `in` / `out` load/store 由 emitter 生成，继承 `i-asm.src`；
- `emit-bir-code` 把 `lines` 直接放进 mark；每条 native 行是 `native-line`，
  不再使用 `(rel native src)` tuple；
- `asm-listing` 继续使用 mark 的行级 `src`，因此每条 native 指令可独立定位；
- `code-position` 仍是 BIR 粒度，`i-asm` 的 position 使用 `i-asm.src`；
- 非 asm 的 BIR 指令展开出的 native 行也统一表示为 `native-line`，
  当前都继承该 BIR 指令的 `src`。

## 3. 测试

`tests/srcloc-test.rkt` 现在使用包含两条 raw 指令的 asm 块，并断言：

- 两条 `asm-instr` 的 `src` 都是 `direct`，且解析出的 `srcloc` 不同；
- 对应 mark 的 native 行 source 按顺序等于 `i-asm-instrs` 的 source；
- 所有 mark 的 native 行都是 `native-line(rel, datum, src)`，不再使用 tuple；
- 原有全链路 source、确定性、反向分组测试继续通过。

## 4. 非目标

- 不改变 `code-map` 的 key（仍是 `(code-label, BIR instr)`）；
- 不把 asm region 内部拆成 machine SlotIndex / CFG；
- 不为 emitter 生成的边界 load/store 伪造 raw srcloc；它们继承 asm 表达式来源。
