# rt 编译器

`design/stable/07-rt-lang.md` / `08-pipeline.md` / `13-backend.md` 的可运行实现。
`rt` 是“无 GC 的系统语言”，目标是写 Scheme 运行时本身。

```
text
  │ reader
  ▼
syntax
  │ modules/scan + rt/scope
  ▼
rt-module（名字全部绑定；初始化源码序）
  │ parse
  ▼
core-expr
  │ typecheck
  ▼
typed core-expr
  │ flow（ANF）
  ▼
flow-core
  │ core-cfg（可达性 / 定值 / 全路径返回 / tail?）
  ▼
core CFG
  │ bir/lower-rt
  ▼
BIR（显式 blocks）
  │ bir/slot-regs（全函数槽寄存器分配 + call spill/reload）
  │ bir/bir-cfg（结构 / 可达性）
  │ vasm（asm 校验 / 函数级 liveness / 图着色）
  ▼
BIR + 已分配 asm
  │ backend
  ▼
段字节 + flat 镜像
```

> 层边界见 `design/stable/14-engineering.md`：本目录只到 BIR 之前；
> emit 在 `compiler/backend/`，编排在 `compiler/driver/program.rkt`。

## 状态

| 阶段 | 状态 |
|---|---|
| reader | ✔ 复用 `compiler/syntax/reader.rkt` |
| 模块协议 | ✔ 顶层任意位置 `require`/`provide`/`layout-bind`；module 顶层 `begin` 展平 |
| scope | ✔ module/local letrec 绑定；类型前向引用；初始化源码序；表面 `define` 归一 |
| parse | ✔ `define`（自动归一为 `define-var` / `define-fun`）、struct/layout-struct、array、`let`、`asm` bind（类型从 rt 变量推断） |
| typecheck | ✔ IntVar、join、return/调用/字段/下标；定值交给 core CFG |
| flow / core CFG | ✔ ANF、结构校验、可达性、定值、全路径返回、尾位置、`never` 传播、tailcall 类型 |
| lower → BIR | ✔ 显式 blocks；参数/局部/临时槽；全局 init；尾调用 |
| 全函数 RA | ✔ 所有 raw 标量/ptr/lambda-ptr/bool 非取址槽/参数；home canonical；s0/s1/a1–a7/t4/t5；call spill/reload |
| BIR CFG | ✔ block/目标/fallthrough 校验、可达性 |
| vasm | ✔ 静态直线块、函数级 vreg、图着色、`fixed-reg` |
| 模块系统 | ✔ graph / provide / require / signature / layout-bind |
| layout | ✔ region / symbol / place / size provider / link |
| 后端 | ✔ 固定寄存器、大偏移、块切分、code-desc/layout、flat 镜像 |
| 函数指针 | ✔ `lambda-ptr` 取值/赋值/间接调用/间接尾调用；✘ 闭包 |
| 运行时库 | ✔ `rt` + `rt.mem` 自动链接；`alloc` 按需；`trap`/`memcpy`/`memset` 已外置 |
| GC / boot / syscall | ✘ 见 `design/todo/T2`/`T3` |

## 文件

| 文件 | 内容 |
|---|---|
| `model.rkt` | core-expr 节点（类型/key/frame 在 `common/`） |
| `prims.rkt` | 原语名表与 arity |
| `desugar.rkt` | 表面 `define` → core `define-var` / `define-fun` 的纯语法归一 |
| `scope.rkt` | module/local scope、类型解析、导入、decls 源码序（var/fun 交错保留） |
| `parse.rkt` | 表面语法 → core-expr；provide spec 是 tagged union |
| `typecheck.rkt` | 类型检查；定值由 core CFG 完成 |
| `flow.rkt` | core-expr → ANF/flow-core；块永远显式终止 |
| `core-cfg.rkt` | flow-core 的结构校验、CFG、定值、全路径返回、不可达块裁剪 |
| `api.rkt` | 层门面 |

`core-expr → BIR` 在 `compiler/bir/lower-rt.rkt`；槽寄存器分配在
`compiler/bir/slot-regs.rkt`；asm 在 `compiler/vasm/`。

## asm 语法（当前）

```scheme
(asm
  (bind ((in x a)
         (out y r)
         (inout z q)
         (temp t (s64))))
  (effects :memory)
  <instr> ...)
```

- `in` / `out` / `inout` 是操作数约束；类型从 rt 变量推断。
- `temp` 没有 rt 绑定，类型显式。
- asm 是静态直线块：不允许 label/branch/call。
- asm 属于一个 BIR 基本块；`temp` 可在同一基本块内多个 asm 块之间携带，
  跨 BIR 块报错。
- asm 不提供 `la`：取地址用 `get-addr` / `layout-addr` / `layout-bind`。
- asm bind 支持局部、全局、导入、`layout-bind` 变量；全局访问在 asm 前后
  落成 load/store。

## 用

```sh
# 编译 + QEMU
racket compiler/driver/cli-rt.rkt -o hello.bin examples/rt/hello.rt
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel hello.bin

# 停在某一层（read / parse / typecheck / lower / emit）
racket compiler/driver/cli-rt.rkt --emit lower examples/rt/hello.rt

# 测试
racket compiler/tests/run.rkt --fast          # 跳过 QEMU
racket compiler/tests/run.rkt -j 8 e2e
```

## 当前脚手架 / 已知边界

| 编号 | 做法 | 位置 |
|---|---|---|
| P1 | 调用用 `jump-auipc-jalr`；不做分支松弛 | `backend/emit.rkt` |
| P2 | 不发射压缩指令 | `backend/emit.rkt` |
| P3 | 每个调用点一个 return label | `backend/emit.rkt` |
| P4 | flat 镜像；无 ELF / `.map` | `backend/emit.rkt` |
| P5 | 除零/`INT_MIN/-1` 检查 → `(rt trap)` | `backend/emit.rkt` |
| P6 | 帧槽按类型真实宽度；类型感知 load/store | `backend/emit.rkt` |
| P7 | BIR 寄存器分配覆盖所有 raw 标量；value/聚合/取址槽留在帧内 | `bir/slot-regs.rkt` |
| P8 | 着色失败 = 整个 live range 留内存；call 点用 spill/reload | `bir/slot-regs.rkt` |
| P9 | `alloc` 在 `runtime/alloc/`；仅 bump，不检查 `lim`，无慢路径/GC | `runtime/alloc/alloc.rt` |
| P10 | `call` 结果留在 `a0`，由 `i-call` 的 `dst` 接收 | `bir/lower-rt.rkt` |

仍未做：

- `rt.init` / `runtime/rt/boot.rt` / 模块 `__init` 生成；
- GC、真实段溢出/下溢路径、syscall；
- 模块级初值仍只允许字面量；
- 类型描述符表（`d.types`）；
- `asm` 跨 BIR 基本块（有意禁止）；
- vasm 的 spill（当前寄存器不足直接报错）。

## 关键实现约定

- **flow-core 块**：每个块都有显式 `jump/branch/return/trap/tailcall` 终结指令；不存在 fallthrough term。BIR 里 branch 的 then 由“紧接在后的 block”表达，core CFG 与 lower 都会校验这个物理顺序。
- **模块声明序**：`module-scope.decls` 按源码顺序保存 `module-var-decl` / `module-fun-decl`；`rt-module.defs` 直接按这个顺序生成，不再把 global 与 function 分成两段。
- **局部定义区**：`parse-block` / `parse-let` 先用 `local-decl(name, binding, init-form)` 完成全部绑定，再按源码顺序解析 initializer；不再用并行列表/位置 cons 传中间态。
- **赋值/asm 中间态**：`parse-assign-target` 显式区分 field/index 与旧 `(τ x)` 写法；`parse-asm-bind` 用 `asm-bind-spec` 在 parse 内表达 bind，离开 parse 时转回 BIR/vasm 的 `(vreg mode key type)` 列表契约。
- **槽**：raw 区按类型真实 size/align 布局；value 区在 raw 之后，每槽 8B；frame-size 16 对齐。
- **帧头**：`SFP[0]` 返回地址、`SFP[1]` layout、`SFP[2]` 父帧段内偏移。
- **调用**：调用者建帧、复制参数、推进 `sfp`，然后 `jump-auipc-jalr`。
- **返回**：`ld r,0(sfp); ld p,16(sfp); add sfp,seg,p; jr r`。
- **BIR 槽寄存器**：`bir-code.regs : slot -> preg`；backend 的 `slot-load/store`
  优先使用 home；`i-spill` / `i-reload` 强制走帧槽。
- **asm coalescing**：槽有 home 时，vasm 把 bind 的 vreg 固定到同一寄存器；
  `emit-asm` 省略同寄存器的边界 move。
- **`riscv-compiler` native 顺序**：load `(ld rd rs1 imm)`，store `(sd imm rs1 rs2)`，
  `beq` 为 `(beq (l) rs1 rs2)`。
- **`layout-bind`**：pinned 变量不进 `data`/`bss`；`(get-addr uart)` 就是符号地址。
