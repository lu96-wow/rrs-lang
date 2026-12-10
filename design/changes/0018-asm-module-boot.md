# 0018 · asm module、bind-rt-entry 与静态 boot

- **状态**：已落地（asm + 静态 boot；examples/e2e 已迁移；旧 `_start` 已删除）
- **日期**：2026-12-10
- **修改**：`compiler/asm/`（新增）、`compiler/modules/`（scan/rt-entry/graph）、`compiler/driver/program.rkt`、`compiler/backend/emit.rkt`、`compiler/layout/`、`README.md`
- **关联**：`09 §1.2`、`11 §2`、`12`、`14`

## 决定

1. **asm 是独立 module profile**，不是 rt 的 naked function：
   ```scheme
   (module boot asm
     (require app)
     (provide start)
     (label start)
     (la s7 (d arena))
     (addi s11 s7 64)
     (j boot))
   ```
   - 扁平指令流，没有 prologue/参数/局部槽/return；
   - 不产生 code-desc，不定义 data；
   - 只产生 text section；
   - 本地 label 优先，require 进来的 label 次之；`(a b c)` 是显式 label chain。

2. **rt 入口显式声明**：
   ```scheme
   (bind-rt-entry boot)
   ```
   - 必须是当前 module 的零参数 `define-fun`；
   - 全程序唯一；
   - 不从 asm 的 `j` 目标反推 rt entry。

3. **layout 声明镜像入口**：
   ```scheme
   (entry (boot start))
   ```
   - entry 是 label chain；
   - `layout` 纯数据版本升到 2，并带 `(entry …)`。

4. **静态 boot data**：
   - layout 有 entry 且存在 `bind-rt-entry` 时，backend 不再生成 `_start`；
   - 生成 `(d arena)` 段头 + 首帧（SFP[0] = `(rt underflow)`，SFP[1] = rt entry 的 layout 指针）；
   - `(d heap)` 也在静态 data 中；
   - asm entry 只负责把 `s7/s8/s9/s10/s11` 指向这些静态区域并跳到 rt entry。

5. **通用 boot.asm 自动链接**：
   - 程序里出现 `bind-rt-entry` 时，自动链接 `runtime/rt/boot.asm`；
   - asm 里的 `rt-entry` 是编译器提供的别名，解析到全程序唯一的
     `bind-rt-entry` label chain；
   - boot.asm 只设置 `s7/s8/s9/s10/s11`，然后 `j rt-entry`。

6. **兼容路径**：
   - 没有 `(entry …)` 或 `bind-rt-entry` 的程序现在直接报错；
   - `examples/rt/*` 与新 e2e 已迁移到 asm entry；
   - 新路径由 `asm-boot` 与其余 QEMU e2e 覆盖。

## 当前切片

- `asm` module：`la` / `li` / `addi` / `add` / `j`；
- 模块图把 asm 纳入顺序，但 asm 不参与 rt 初始化拓扑序；
- asm text section 参与 `measure-sections`、layout 默认 placement 与显式 `place`；
- boot.asm 不写死 arena/heap 大小：static boot data 提供 `(d arena-end)` / `(d heap-end)`；
- `layout entry` 的地址从最终 link 表解析；
- static boot data 只生成 arena/heap + 首帧，不含 module init。

## 未完成

- 无 layout entry / bind-rt-entry 的程序现在直接报错；
- 用户可见 `data` module；
- module init / bss 清零 / GC 初始化进入 rt boot；
- asm 指令集扩展（branch/load/store）。
