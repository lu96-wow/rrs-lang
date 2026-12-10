# rt 编译器（v1 切片）

`design/stable/07-rt-lang.md` / `08-pipeline.md` / `13-backend.md` 的可运行实现。
目标不是把 `rt` 做完，而是把**整条架构**先跑通：

```
text --reader--> syntax --parse--> rt-module --typecheck--> rt-module
     --lower--> BIR --emit--> code + data-items --riscv-compiler--> 段字节 --flat--> 镜像
```

现在可以编译一个 `rt` 模块并在 QEMU 上看到串口输出（`compiler/tests/rt/e2e-test.rkt`）。

> 层边界见 `design/stable/14-engineering.md`：本目录只到 **BIR 之前**（parse/typecheck/lower）；
> emit 在 `compiler/backend/`，编排在 `compiler/driver/rt-compile.rkt`。

## 状态

| 阶段 | 文档 | 状态 |
|---|---|---|
| reader | `01 §2` | 复用 `../syntax/reader.rkt` |
| parse | `07 §3–§4`、`08 §2` | ✔ 单 module；`let`/`define` 糖；struct/layout-struct；array；asm **未做** |
| typecheck | `08 §3` | ✔ IntVar 统一、join、`return`/调用/字段/下标规则、局部定值数据流 |
| 槽分类与帧布局 | `02 §2`、`03 §1`、`08 §4` | ✔ raw/value 两区（rt 没有 ptr 类槽）、聚合按 `align`、`param-slot` |
| lower → BIR | `08 §5–§6` | ✔ 一个 code 一列指令 + label；无虚拟寄存器 |
| 后端 → 镜像 | `13 §4–§7` | ✔ 固定寄存器、大偏移展开、块切分、code-desc/layout、flat 镜像 |
| 编码/尺寸/label 绑定 | `riscv-compiler` | ✔ 通过 `riscv-compiler/api.rkt` |
| asm（vasm） | `07 §5` | ✘ 明确报错 |
| 模块系统 / image-map | `11`/`12` | ✔ v1 子集：多 module `require`/`provide`、`region`/`symbol`、`(image-addr name)` |
| GC / 段溢出 / 逃逸 | `03`/`04`/`T2` | ✘ 切片：固定 arena、bump 分配、不检查 `lim` |
| 运行时库 | `06`/`07` | ✔ `runtime/rt/rt.rt` 自动链接（put-char/exit/trap/underflow） |

## 文件

| 文件 | 内容 |
|---|---|
| `model.rkt` | 类型（复用 `common/module-symbol.rkt` 的 `type`）、key、core-expr、槽与帧布局、类型环境 |
| `prims.rkt` | 原语名表与 arity（签名在 typecheck） |
| `parse.rkt` | 表面语法 → core-expr；`let` 展开为 `begin` + `define-var` |
| `typecheck.rkt` | 类型检查 + 局部定值数据流 |
| `api.rkt` | 层门面（只到 BIR 之前） |

`core-expr → BIR` 的 lowering 在 `compiler/bir/lower-rt.rkt`（阶段 2 移出）；
`model.rkt` 现在只放 core-expr 节点，类型/key/frame 在 `compiler/common/`。

## 用

```sh
# 编译（默认入口函数 main，参数必须为空；v1 限制）
racket compiler/driver/cli-rt.rkt -o hello.bin examples/rt/hello.rt

# 跑 QEMU virt（-bios none 时镜像从 0x80000000 开始）
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel hello.bin

# 停在某一层看产物（read / parse / typecheck / lower / emit）
racket compiler/driver/cli-rt.rkt --emit lower examples/rt/hello.rt

# 端到端测试（无 qemu 时自动跳过）
racket compiler/tests/rt/e2e-test.rkt
```

## 当前的脚手架决定

这些都是 `13 §8` / `changes/0010` 里登记的临时取舍，不是最终设计：

| 编号 | 做法 | 位置 |
|---|---|---|
| P1 | 调用用 `jump-auipc-jalr`，函数内跳转用 `jal`；不做松弛 | `backend/emit.rkt` |
| P2 | 不发射压缩指令 | `backend/emit.rkt` |
| P3 | 每个调用点一个 return label（`la-pcrel` 取） | `backend/emit.rkt` |
| P4 | flat 镜像；无 ELF、无 `.map` | `backend/emit.rkt` |
| P5 | 除零/`INT_MIN/-1` 显式检查 → `rt.trap` | `backend/emit.rkt` 的 `div/rem` |
| P7 | 帧内标量统一 8 字节读写；字段/元素按自然宽度 | `backend/emit.rkt` |
| P8 | scratch 固定轮转（`t0–t3`、`t6`），无寄存器分配 | `backend/emit.rkt` |
| P9 | `alloc` 内联 bump；不检查 `lim`、无慢路径、无 GC | `bir/lower-rt.rkt`/`backend/emit.rkt` |
| P10 | `call` 结果按 C9 留在 `a0`，由 `i-call` 的 `dst` 接收 | `bir/lower-rt.rkt` |

此外，切片阶段还没有的东西（都在 `design/todo/`）：

- 段溢出/下溢的真实路径：`rt.trap` / `rt.underflow` 现在只是写 'E' 后自旋；
- `_start` 用固定 32 KiB arena 与 heap（`d.arena` / `d.heap`），没有 syscall；
- 模块级初值只允许字面量；
- `asm` 块与 vasm 的 `fixed-reg` 校验；
- 类型描述符表（`d.types`）与 GC。

## 关键实现约定

- **槽**：raw 区 = 8 字节固定槽 ‖ 聚合（按 `align`）；value 区在 raw 之后，每槽 8 字节（`08 §4.1`）。
- **帧头**：`SFP[0]` 返回地址、`SFP[1]` layout、`SFP[2]` 父帧段内偏移（`M6`）。
- **调用**：`04 §3` 六步；调用者写 `SFP[0..2]`、复制参数、**推进 `sfp`**，然后 `jump-auipc-jalr`。
- **返回**：`04 §4` 四条（`ld r,0(sfp); ld p,16(sfp); add sfp,seg,p; jr r`）。
- **`asm` 的 `(τ x)`**：只在 `asm` 的 `bind` 里当"带类型的变量引用"（`07 §3.1` 的例外，见 `changes/0010` 未解决项）。
- **`riscv-compiler` 的 native 顺序**：load 是 `(ld rd rs1 imm)`，store 是 `(sd imm rs1 rs2)`；`beq` 是 `(beq (l) rs1 rs2)`。
- **`(image-addr name)` 与 pinned 变量**：lower 只产出 `(i-const (cons 'image sym))`，
  地址在 emit 时从 `image-layout` 取，并用固定 16B 的 `li`+`nop` 序列（measure 与 encode 尺寸一致）。
- **`layout-bind`**：pinned 变量不进 `data`/`bss`，`(& uart)` 就是符号地址（`examples/rt/uart-bind.rt`）。
