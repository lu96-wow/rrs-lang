# RV64 后端设计

> 本文定义 RV64 后端基础设施、帧元数据、分段栈、runtime helper 契约与当前缺口。
> rt raw ABI 见 `design/rt-abi.md`，scheme ABI 见 `design/scheme-abi.md`，
> rt 后端实现细节见 `design/rt-backend.md`，rt 编译器接口见
> `design/rt-interface.md`。

## 0. 目标与边界

- 平台：RV64GC + Zicsr/Zifencei，裸机单 hart，QEMU `virt`；
- 镜像：flat image，固定加载基址 `0x80000000`；
- rt 与 scheme 编译器语义独立；共享硬件平台与机器层设施，跨语言调用通过
  `rt-interface` + `design/rt-abi.md` raw 契约协作；
- 后端输入为 binding-resolved typed AST/LIR，不直接消费模块语法和源名字；
- 复用 `refs/racket-s-compiler/riscv/riscv-compiler` 做指令编码/布局/镜像组装；
- 层间数据使用 struct/variant/vector/hash；pass 之间不使用 tagged list/s-exp/打印文本；
  `riscv-compiler` 的 asm items/rich-data/layout-spec 是显式外部边界，由
  `image.rkt` 适配。

## 1. 后端分层

```text
rt typed AST
        ↓ lower.rkt
  rt LIR（block/vreg/operand；显式 param 与 terminator）
        ↓ optimize.rkt
  typed LIR（局部常量折叠/传播、常量分支、死块/死纯 def 删除）
        ↓ liveness.rkt + regalloc.rkt + assign.rkt
  located LIR（operand 为 preg/slot/imm/global/label；无 vreg）
        ↓ emit.rkt
  asm items + rodata descriptors
        ↓ image.rkt + external riscv-compiler encode
  flat image
```

当前目录：

```text
compiler/backend/rt/
  ir.rkt             ; LIR structs / operand / asm descriptor
  analyzer.rkt       ; inst-info + analyze-instr/analyze-term（唯一 use/def/effect 源）
  asm-analysis.rkt   ; inline asm 方向/覆盖/fixed/clique 分析
  lower.rkt          ; typed rt AST -> 基本块 LIR
  optimize.rkt       ; 小型确定性 LIR 优化
  liveness.rkt       ; CFG + 块级 bitset live-in/out + 逐指令 live 边界
  regalloc.rkt       ; 干涉图 + fixed 预着色 + spill cost/move hint + 图着色
  assign.rkt         ; vreg -> preg/slot、帧布局、call-live slot map
  emit.rkt           ; located LIR -> RV64 asm/metadata/boot helpers
  compile.rkt        ; rt backend facade

compiler/backend/rv64/
  target.rkt          ; 平台 profile、内存区布局、寄存器角色/emitter scratch
  frame.rkt           ; frame-builder、slot class、frame-desc
  metadata.rkt        ; code-desc / code-map / frame-desc / descriptor data
  jump.rkt            ; 显式长条件分支/长跳转
  runtime-abi.rkt     ; runtime helper 名称与契约
  layout.rkt          ; 帧大小对齐与函数入口标签工具
  asm.rkt             ; asm-program 容器
  image.rkt           ; 多段布局 -> flat bytes
```

## 2. 内存图

QEMU `virt` 固定布局（见 `target.rkt` / `design/rt-abi.md`）：

| 区域 | 起始 | 上限 | 用途 |
|---|---:|---:|---|
| code | `0x80000000` | `0x80010000` | 代码 |
| rodata | `0x80010000` | `0x80020000` | descriptor、常量、只读数据 |
| data | `0x80020000` | `0x80030000` | 已初始化全局/模块槽 |
| bss | `0x80030000` | `0x80040000` | 零初始化全局/模块槽 |
| stack reserve | `0x80100000` | +0x10000 | 初始段/栈保留区 |
| segment arena | `0x80200000` | `0x80600000` | overflow 新段分配（固定 64KiB/段，bump） |

rt arena 与后续平台区域在 profile 中扩展；scheme heap/stack 属于 scheme 侧布局。

## 3. 帧与 slot

- rt 帧头 16 字节：`SFP[0]` 返回地址，`SFP[1]` 父帧段内偏移；
  scheme v2 帧头 24 字节（新增 `return_gc_info`，见
  `design/scheme-abi.md §6.1`、`design/scheme-gc.md §3.1`），使用 scheme 侧常量
  `abi-scheme-frame-*`；
- frame 大小按 16 字节对齐；
- `slot index i` 字节偏移：rt 为 `16 + i*8`；scheme v2 为 `24 + i*8`；
- slot class 定义为 `raw | ptr | value`；
  - rt 当前所有 slot 都是 `raw`；
  - scheme 未来按 liveness/类型标注使用 `ptr/value`；
- 参数槽固定为 `0 .. n-param-1`，由调用者按 raw ABI/frame 布局写入；
- rt LIR 参数由入口显式 `lir-param` 读到分配 home（preg 或参数槽之后的帧槽）；
- regalloc 以 liveness 干涉图着色到物理寄存器；跨 call 仍活的 register-home
  vreg 由 assign 分配跨调用复用的 caller-save 槽，emit 在调用点 save/reload；
  spilled vreg 通过干涉图 slot coloring 复用 `n-param` 之后的 raw 槽；
- `frame-desc` 由实际 slot 数、slot class 向量和 frame size 生成；
  `frame-builder` 保留为手工/测试构造接口。

## 4. 元数据描述符

> 范围说明：§4.1–§4.4 描述 rt 侧当前发射的 v1 共享结构
> （code-desc 64B 含 code-map、frame-layout 88B、type-desc 40B）。
> scheme 侧已实现 v2（24B 帧头、48B `gc_info`、`live_mask`、112B
> `frame_layout`、56B `type_desc` + `object_layout`、ctx metadata version），
> 见 `design/scheme-abi.md §6` 与 `design/scheme-gc.md`。

### 4.1 `frame-desc`

- `size`：帧总字节数（16 对齐）；
- `nparams`：参数槽个数；
- `used-slots` / `capacity`；
- `slot-classes`：按 slot index 的 class 向量。

### 4.2 `code-desc`（rodata，固定 64 字节）

scheme ABI 常量见 `compiler/abi/scheme.rkt`。

```text
+0   entry                 (b64, code address)
+8   frame-size            (b64)
+16  n-param               (b64)
+24  param-slot-offsets    (b64, -> param_slots_<fn>)
+32  flags                 (b64)
+40  code-map              (b64, -> code_map_<fn>)
+48  name                  (b64, -> code_desc_name_<fn>, NUL-terminated UTF-8)
+56  frame-layout          (b64, -> frame_layout_<fn>)
```

`param_slots_<fn>`：`(b64 offset)...`，长度 `n-param`。
`code_map_<fn>`：`(b64 count)` 后跟 `count` 条 `(pc, live-mask-ptr)`；
每个 `live_mask_<fn>_<i>` 是长度为 `ceil(capacity/64)` 的 `b64` 位图。
rt 当前发射调用返回点 live slots 供工具/调试使用；scheme safepoint 语义由
scheme 编译器定义，code-map 作为 ABI 结构可复用。

### 4.3 `frame-layout`（rodata，v1 固定 88 字节）

```text
+0  size        +8  align
+16 ptr-base    +24 ptr-n
+32 raw-base    +40 raw-n
+48 val-base    +56 val-n
+64 n-param     +72 param-slots ptr
+80 flags
```

- 三种 class 槽各自形成连续窗口；空窗口 `base=0,count=0`；
- 非连续 class 向量在编码前报错；
- 精确偏移见 `compiler/abi/scheme.rkt`。

### 4.4 `type-desc`（rodata，v1 固定 40 字节）

```text
+0   type                  (b64, object header type code)
+8   kind                  (b64, abi-type-desc-kinds)
+16  ptr-off               (b64, object-relative word offset or -1 explicit)
+24  n-ptr                 (b64, count or negative dynamic rule)
+32  name                  (b64, -> type_desc_name_<type>, NUL-terminated UTF-8)
```

- 动态 n-ptr 编码：`-1` 由对象 size 推导，`-2` closure n-free，`-3` record fields，
  `-4` 特殊显式扫描类型；
- `type_desc_table`：`(b64 count)` 后跟每个内置类型 `type_desc_<type>` 指针；
- `type-desc` 是 scheme ABI 对象元数据；`metadata.rkt` 当前为共享描述符发射提供
  这组数据，rt 运行时和 `rt-interface` 不消费它；
- rt 编译器对 scheme 的结构化输出是 `rt-interface`（raw 函数/global/init/frame/
  section/布局），scheme 侧转换规则不进入 rt。

## 4.5 长跳转/分支策略

外部 `riscv-compiler` 不做 relaxation：短分支/短跳转越界会报 `out-of-range`。
因此 backend 显式选择：

- 条件分支：统一使用 `(branch-jal cond rs1 rs2 target)`（反向短分支 + `jal`，当前
  code segment 64 KiB 内安全，范围约 ±1 MiB）；
- 无条件跳转/直接调用/尾调用：统一使用 `(jump-auipc-jalr x0 scratch target)`；
- 不使用裸 `beqz`/`blt`/`j`/`jal` 作为代码生成控制转移；
- 间接跳转使用 `jalr`，由调用协议保证目标与链接寄存器。

## 5. runtime helper 契约

runtime helper 名称集中在 `runtime-abi.rkt`，codegen 不写裸字符串：

```text
rt_boot / rt_halt
rt_stack_overflow / rt_stack_underflow
rt_arena_alloc_slow                ; 目标 helper
rt_memcpy / rt_memmove / rt_memset ; 目标 helper
rt_trap                            ; 目标 helper
```

boot/trap/underflow/overflow adapter 由 backend 生成；arena/mem/module-init
helper 用 rt 语言实现并由同一后端编译（raw 帧）。

## 6. 当前状态与缺口

| 项 | 状态 | 位置 / 说明 |
|---|---|---|
| rt LIR / lowering | 已完成标量基线 | `rt/ir.rkt`、`rt/lower.rkt`：block/vreg、显式 param/terminator、typed prim、global/call/tailcall/when/while/let/set! |
| 统一 analyzer | 已完成 rt 基线 | `rt/analyzer.rkt`、`rt/asm-analysis.rkt`：use/def/effects/clobbers/fixed/clique |
| 活跃性 | 已完成 rt 基线 | `rt/liveness.rkt`：块级 bitset fixpoint + 逐指令 live 边界 |
| 寄存器分配 | 已完成 rt 图着色基线 | `rt/regalloc.rkt`：fixed 预着色、spill cost/move hint、Chaitin simplify/select；call-live caller-save 由 assign 负责 |
| 帧与 metadata | 已完成 rt 基线 | `rt/assign.rkt`、`rt/emit.rkt`、`rv64/{frame,metadata}.rkt` |
| optimize | 已完成 rt 小型基线 | `rt/optimize.rkt`：常量折叠/窄整数回绕、同块传播、常量分支、死块/死纯 def |
| 长分支/长跳转 | 已完成当前范围 | `rv64/jump.rkt` |
| 尾调用 | 已完成 rt 基线 | `rt/emit.rkt`：复用当前帧、安全复制、overflow underflow 链 |
| stack overflow/underflow | 已完成 rt 基线 | `rt/emit.rkt`、`rv64/target.rkt`、`runtime-abi.rkt` |
| data/bss/global/module init | 已完成 rt 基线 | `lang/rt/parse.rkt`、`rt/lower.rkt`、`rt/emit.rkt`、`rv64/image.rkt` |
| rt 类型/前端 | 已完成标量基线 | 全整数宽度/bool/addr/void/never + ptr/array/lambda-ptr/struct 声明；scheme literal form 报错；显式 cast/内存/聚合待补 |
| inline asm | 分析/分配基线 | `rt/asm-analysis.rkt`、`rt/analyzer.rkt`、`rt/regalloc.rkt`；spilled materialization 待补 |
| rt-interface | v1 已落 | `lang/rt/interface.rkt`、`interface-io.rkt`、`lang/scheme/rt-import.rkt` |
| rt 内存/聚合/place/load-store | 待实现 | 后续阶段 |
| fn-ptr/call-descriptor/tailcall-ptr | 待实现 | 后续阶段 |
| raw link artifact/image | 待实现 | 后续阶段 |
| runtime helpers/arena/mem/trap | 待实现 | 后续阶段 |

## 7. 不变量

- ABI 常量只来自 `compiler/abi/{raw,scheme,riscv64}.rkt` 与 `target.rkt`，codegen 不写魔数；
- 后端不依赖模块宏语法，只消费 resolved typed AST/LIR；
- rt 帧无 GC 根；scheme 帧由 scheme 编译器按 live-map 精确管理；
- 镜像输出确定、可打印、可复现；
- ABI/描述符变化同步更新对应 ABI 文档、ABI 表和测试。
