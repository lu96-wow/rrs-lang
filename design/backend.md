# RV64 后端设计（目标、边界与里程碑）

> 本文把 `design/rt-abi.md` / `design/scheme-abi.md` 的规范落到后端实现层。
> 两侧 ABI 定义必须遵守的约束；本文定义后端内部元数据、镜像布局、
> runtime 契约与实现顺序。
>
> **当前更新**：rt 后端已按 `design/rt-backend.md` 迁到 `compiler/backend/rt/`
> （LIR → analyzer → liveness → regalloc → assign → emit），`compiler/backend/rv64/`
> 只保留 target/frame/metadata/jump/runtime-abi/asm/image 等底层设施。
> 旧的 slot MIR、`backend/rv64/{liveness,codegen}.rkt` 与 scheme 后端
> （`scheme-lower.rkt`/`scheme-codegen.rkt`）已删除；下文 M1/M2 记录保留为历史。

## 0. 已确定目标

- 平台：RV64GC + Zicsr/Zifencei，裸机单 hart，先跑 QEMU `virt`；
- 镜像：flat image，固定加载基址 `0x80000000`；
- 两个 world：`rt` raw 语言与 `scheme` 动态语言，共用固定寄存器角色、帧头、
  段协议和调用/返回骨架；
- 后端输入边界：**binding-resolved core IR**，不直接消费模块语法和 symbol 名；
- 保持 `refs/racket-s-compiler/riscv/riscv-compiler` 作为指令编码/布局/镜像组装依赖，
  不重写 assembler；
- 先完成 rt 切片，再逐步接入 scheme 值/GC/分段栈/continuation/boundary；
- 层间数据表示：backend IR / analysis / ra-problem / frame-desc / metadata 等均为
  struct/variant/vector/hash；pass 之间不使用 tagged list / s-exp / 打印文本。
  `printable->datum` 仅用于 dump、golden 测试和诊断；唯一的外部格式边界是
  `riscv-compiler` 要求的 asm items / rich-data / layout-spec，由 `image.rkt` 适配，
  不进入 MIR/liveness/分配器数据模型。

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
  asm items + rodata descriptors (code-desc / frame-layout / code-map / type-desc)
        ↓ image.rkt + external riscv-compiler encode
  flat bytes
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
  jump.rkt            ; 显式长条件分支/长跳转（外部汇编器不自动 relax）
  runtime-abi.rkt     ; runtime helper 名称与契约
  layout.rkt          ; 帧大小对齐与函数入口标签工具
  asm.rkt             ; asm-program 容器
  image.rkt           ; 多段布局 -> flat bytes
```

## 2. 内存图

第一阶段 QEMU `virt` 固定布局（见 `target.rkt`）：

| 区域 | 起始 | 上限 | 用途 |
|---|---:|---:|---|
| code | `0x80000000` | `0x80010000` | 代码 |
| rodata | `0x80010000` | `0x80020000` | descriptor、常量、只读数据 |
| data | `0x80020000` | `0x80030000` | 已初始化全局/模块槽 |
| bss | `0x80030000` | `0x80040000` | 零初始化全局/模块槽 |
| stack reserve | `0x80100000` | +0x10000 | 初始段/栈保留区 |
| segment arena | `0x80200000` | `0x80600000` | overflow 新段分配（固定 64KiB/段，bump） |

后续堆、rt arena、segment arena、context/boundary-state 按 `design/abi.md §12`
继续在该平台 profile 中分配，不在 codegen 里写死地址。

## 3. 帧与 slot

- 帧头固定 16 字节：`SFP[0]` 返回地址，`SFP[1]` 父帧段内偏移；
- frame 大小按 16 字节对齐；
- `slot index i` 的字节偏移：`16 + i*8`；
- 每个 slot 有 class：`raw | ptr | value`；
  - rt 第一版所有 slot 都是 `raw`；
  - scheme 后续按 liveness/类型标注 `ptr/value`；
- 参数槽固定为 `0 .. n-param-1`，由调用者按 frame-layout 写入；
- rt LIR 参数由入口显式 `lir-param` 读到分配 home（preg 或参数槽之后的帧槽）；
- regalloc 以 liveness 干涉图着色到物理寄存器；跨 call 仍活的 register-home
  vreg 由 assign 分配跨调用复用的 caller-save 槽，emit 在调用点 save/reload；
  spilled vreg 通过干涉图 slot coloring 复用 `n-param` 之后的 raw 槽；
- `frame-desc` 由分配得到的实际 slot 数、slot class 向量和 frame size 生成；
  `frame-builder` 保留为手工/测试构造接口。

## 4. 描述符元数据

### 4.1 `frame-desc`

- `size`：帧总字节数（16 对齐）；
- `nparams`：参数槽个数；
- `used-slots` / `capacity`；
- `slot-classes`：按 slot index 的 class 向量。

### 4.2 `code-desc`（rodata，固定 64 字节；常量见 `compiler/abi/layout.rkt`）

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
每个 `live_mask_<fn>_<i>` 是长度为 `ceil(capacity/64)` 的 `b64` 位图，覆盖任意
slot 数量（不限于 64）。M1 已在非尾调用返回点按 MIR 活跃性填充 live slots
（包含编译器临时槽）；M3 扩展为覆盖 alloc/capture/resume 的完整 safepoint。

### 4.3 `frame-layout`（rodata，固定 88 字节；常量见 `compiler/abi/layout.rkt`）

```text
+0   size                  (b64, frame-size)
+8   align                 (b64, abi-frame-alignment = 16)
+16  ptr-base              (b64, slot index)
+24  ptr-count             (b64)
+32  raw-base              (b64, slot index)
+40  raw-count             (b64)
+48  value-base            (b64, slot index)
+56  value-count           (b64)
+64  n-param               (b64)
+72  param-slots           (b64, -> param_slots_<fn>)
+80  flags                 (b64)
```

- slot class 按类分区：MIR 分配器把同 class 的非参数槽放入连续窗口，
  参数槽固定 `0 .. n-param-1` 且要求同 class（混合 class 明确报错）；
- 空窗口编码为 `base=0, count=0`；非连续 class 向量在编码前报错；
- GC 扫描器只需 `frame-layout_<fn>` + live-map 即可重建每帧的 raw/ptr/value
  槽分类，不依赖 host 侧 `frame-desc`。

### 4.4 `type-desc`（rodata，固定 40 字节；常量见 `compiler/abi/layout.rkt`）

```text
+0   type                  (b64, object header type code)
+8   kind                  (b64, abi-type-desc-kinds: normal/pair/string/...)
+16  ptr-off               (b64, object-relative word offset or -1 explicit)
+24  n-ptr                 (b64, count or negative dynamic rule)
+32  name                  (b64, -> type_desc_name_<type>, NUL-terminated UTF-8)
```

- 动态 n-ptr 编码：`-1` 由对象 size 推导，`-2` closure n-free，`-3` record fields，
  `-4` 特殊显式扫描类型；
- `type_desc_table`：`(b64 count)` 后跟每个内置类型 `type_desc_<type>` 指针；
- 当前发射 `abi-type-descriptors` 中的内置类型表（pair/string/symbol/vector/
  bytevector/closure/box/continuation/prompt/segment/record），每次镜像确定性生成；
- 后续描述符：`boundary-manifest`（rt raw entry 签名/frame-layout/参数槽）；
  模块 global 槽表（初始化顺序、class、名字）。

## 4.5 活跃性分析

`mir.rkt` 把 rt AST lower 为显式虚拟 slot 的三地址 MIR：每个值（变量、调用结果、
运算中间值）都有唯一虚拟 slot id 与 class，指令显式列出 defs/uses，非尾调用是
safepoint。`liveness.rkt` 在 MIR 上工作：

- 由线性指令流和标签构造逐指令 CFG，对 live-before/live-after 做反向
  fixpoint（覆盖循环回边与分支汇合）；
- 以指令点集合（live-before ∪ live-after ∪ defs）建立干涉图，保守保证死存储
  不会覆盖跨指令活跃值；
- 参数虚拟 slot 绑定物理槽 `0 .. n-param-1`；其余槽按干涉度贪心着色，只在
  物理槽 class 相同且无干涉时复用；`used-slots` 即实际帧容量；
- 在非尾调用 safepoint 记录 `live-after - call-dst` 的活槽（调用结果仍在 `rv`，
  尚未落入 dst 槽，不能进 live-map；但后续被使用的调用结果临时槽会计入其他
  safepoint）。

限制：rt 阶段所有 MIR slot 仍为 `raw`；scheme 接入时由 lowering/类型信息产出
`ptr/value` class，并由 frame-layout 描述符与 GC 消费。

## 4.6 长跳转/分支策略

外部 `riscv-compiler` **不做 relaxation**：短分支/短跳转越界会直接报
`out-of-range`。因此 backend 必须显式选择：

- 条件分支：统一使用 `(branch-jal cond rs1 rs2 target)`（反向短分支 + `jal`，当前
  code segment 64 KiB 内安全，范围约 ±1 MiB）；
- 无条件跳转/直接调用/尾调用：统一使用 `(jump-auipc-jalr x0 scratch target)`；
- 不使用裸 `beqz`/`blt`/`j`/`jal` 作为代码生成控制转移；
- 间接跳转（后续 closure/返回）使用 `jalr`，由调用协议保证目标与链接寄存器。

## 5. runtime helper 契约

runtime helper 名称集中在 `runtime-abi.rkt`，codegen 不写裸字符串：

```text
rt_boot / rt_halt
rt_stack_overflow / rt_stack_underflow
rt_alloc_slow / rt_gc_collect      ; 后续
rt_boundary_call                    ; 后续
```

第一版 boot/trap/underflow 入口由 backend 生成极小 adapter；
alloc/GC/runtime helper 优先用 rt 语言实现并由同一后端编译（raw 帧）。

## 6. 里程碑

### M0：后端骨架（已完成）

- 显式 `frame-builder` / `frame-desc`；
- `metadata.rkt` 生成 code-desc/frame-desc 数据并放入 rodata 段；
- `runtime-abi.rkt` 集中 helper 标签；
- 镜像支持 code + rodata 多段并拼成 flat bytes；
- 现有 rt QEMU 切片和 ABI 测试不回退。

### M1：rt 后端基线（已完成）

已完成：
- 显式 `frame-builder` / `frame-desc` 接入 rt lowering；
- 显式 `rv64-mir`（`mir.rkt`）承接 rt AST lowering，所有变量/临时值都有显式
  虚拟 slot 与 class；
- `frame-layout_<fn>` 二进制描述符（class 窗口 / align / param slots）进入 rodata，
  并由 `code-desc +56` 链接；`code-desc` 扩展为 64 字节；
- MIR slot 级活跃性 fixpoint + 干涉图 + 同 class slot 复用（`liveness.rkt`），
  frame capacity/frame-desc 来自实际分配结果；
- 尾调用 lowering：复用当前帧、参数按递增顺序安全复制、直接跳到 callee entry；
- 显式长分支/长跳转（`jump.rkt`），不再生成短条件分支与短裸跳转；
- 非尾调用 safepoint 写入 code-map live-slot 掩码，包含跨调用存活的临时槽；
- rt 全局槽与 module init 最小模型：字面量非零全局写入 data，零/运行期初始化
  全局放入 hole bss；每模块生成 `rt_module_init_*`，由 `%rt-start` wrapper 按
  provider-first 拓扑执行后再调用 entry；
- 分段栈 overflow/underflow：调用/尾调用栈检查失败进入 per-callsite stub，
  `rt_stack_overflow` 叶子分配器从固定 segment arena 申请新段，初始化
  link/limit/owner/ur 字段并建首帧；返回时 parent=0 经 `rt_stack_underflow`
  按 ur 记录回父段；arena 耗尽的 fatal 路径返回 255；
- QEMU 增加尾递归回归 + 跨多段深层非尾递归回归 + 多模块全局初始化/set! 回归；
- `rt_stack_overflow` helper label 集中到 `runtime-abi.rkt`；
- 新增 liveness / 临时槽 live-map / slot 复用 / slot class / 循环 fixpoint /
  code-map / long-jump 回归测试。

### M2：scheme 最小核心（后端实现已清理）

> 当前仓库只保留 rt 后端；scheme 的 reader/macro/`lang/scheme` 前端和宏测试
> 仍存在，但 `scheme-lower.rkt`/`scheme-codegen.rkt`、scheme MIR 节点、
> scheme heap 常量与 `scheme-slice-test.rkt` 已移除。以下为历史记录。

历史 scheme 纵向切片：
- `lang/scheme/ast.rkt` + `parse.rkt`：宏展开后 scheme core 解析为 binding-resolved
  AST（词法变量为唯一整数 binding id；全局为唯一 id symbol；lambda 提升为
  `sc-function` 并携带 free-var 列表）；
- `backend/rv64/scheme-lower.rkt` + `scheme-codegen.rkt`：immediate/fixnum、
  `if`/`begin`/`set!`、lambda/closure、间接 closure 调用、pair/cons/car/cdr/
  pair?/null?/eq?、模块全局/module init；
- 多模块 scheme require/provide：provider-first 拓扑合并，导入绑定解析到
  provider global id，start wrapper 按拓扑依次执行各模块 init；
- closure/pair 表示按 ABI：type=closure/pair、header+字段；bump 分配使用
  `R-ap/R-lim` 固定 heap 区（无 GC，耗尽 fatal 255）；
- scheme 帧全部使用 `value` 槽，复用 MIR/liveness/frame-layout/code-desc/
  segmented-stack 基础设施；
- `type-desc` 内置类型表进入 rodata；
- `scheme-slice-test` QEMU 覆盖 fixnum/算术/if/closure 捕获/嵌套捕获/全局 set!、
  pair/cons/car/cdr/pair?/null?、多模块 require/provide 与跨模块 set!。

待继续：
- 常量池（非 immediate 常量/tagged 对象常量）；
- 其余核心值（char/list 库/symbol/string/vector/box/record）与运行时原语；
- scheme 尾调用、alloc safepoint、bump 失败 GC 钩子（B-05/M3）；
- boundary manifest（B-07）。

### M3：精确 GC + 分段栈完整协议

- 栈扫描/GC 的精确 slot class 与 live-map 消费（B-05）；
- heap/段空间 GC 回收与 alloc helper；
- semispace GC + segment arena mark/sweep；
- 段冻结与 continuation 根链。

### M4：完整定界延续

### M5：scheme↔rt boundary

## 7. 不变量

- ABI 常量只来自 `compiler/abi` 与 `target.rkt`，codegen 不写魔数；
- 后端不依赖模块宏语法，只消费 resolved core；
- rt 帧无 GC 根，scheme 帧必须按 live-map 精确扫描；
- 镜像输出确定、可打印、可复现；
- 任何 ABI/描述符变化同步更新 `design/abi.md`、`design/backend.md`、ABI 表与测试。

## 8. 当前实现状态与缺口登记

### 8.1 状态表

| 组件 | 状态 | 位置 | 说明 |
|---|---|---|---|
| 平台 profile / 内存图 | 部分完成 | `rv64/target.rkt`、`rv64/image.rkt` | code/rodata/data 物化；bss 作为 hole 段只入 link；堆/arena 等后续 |
| rt LIR / lowering | 已完成 rt 基线 | `rt/ir.rkt`、`rt/lower.rkt` | 基本块 LIR、显式 param/terminator、类型化 unop/binop、global/call/tailcall/when/while/let/set! |
| 统一 analyzer | 已完成 rt 基线 | `rt/analyzer.rkt`、`rt/asm-analysis.rkt` | 所有指令（含 asm）统一 uses/defs/effects/clobbers/fixed/clique |
| 活跃性分析 | 已完成 rt 基线 | `rt/liveness.rkt` | CFG + 整数 bitset 块级 fixpoint + 逐指令 live 边界；entry live-in 空 |
| 寄存器分配 | 已完成 rt 图着色基线 | `rt/regalloc.rkt` | 精确干涉图、fixed 预着色、spill cost/move hint、Chaitin simplify/select；跨 call 值由 assign caller-save |
| 帧与 metadata | 已完成 rt 基线 | `rt/assign.rkt`、`rt/emit.rkt`、`rv64/{frame,metadata}.rkt` | 参数槽保留 + spill slot coloring 复用 + 跨 call 复用 caller-save 槽；code-desc/frame-layout/code-map/type-desc |
| LIR optimize | 已完成 rt 小型基线 | `rt/optimize.rkt` | 常量折叠/窄整数回绕、同块传播（call/asm/load/store 为边界）、常量分支、死块/死纯 def |
| 长分支/长跳转 | 已完成当前范围内 | `rv64/jump.rkt` | `branch-jal` / `jump-auipc-jalr` 覆盖当前 64KiB code segment |
| 尾调用 | 已完成 rt 基线 | `rt/emit.rkt` | 复用当前帧、参数递增复制、分段栈 overflow 继承 underflow 链 |
| stack overflow / underflow | 已完成 rt 基线 | `rt/emit.rkt`、`rv64/target.rkt` | per-callsite overflow stub + `rt_stack_overflow` arena 分配器；返回 parent=0 经 `rt_stack_underflow` 回父段；arena 耗尽 fatal 255 |
| data/bss/global/module init | 已完成 rt 基线 | `lang/rt/parse.rkt`、`rt/lower.rkt`、`rt/emit.rkt`、`rv64/image.rkt` | rt 全局定义/读/写；data 物化字面量；bss hole 零初始化；provider-first 多模块 init wrapper |
| scheme 后端实现 | 已移除 | — | scheme 语言/宏前端保留；不再提供 scheme image 后端入口/测试 |
| rt 模块绑定身份 / require/provide | 已完成 value 投影基线 | `lang/rt/parse.rkt`、`common/module-spec.rkt` | 模块作用域唯一 id、provider-first 拓扑、require/provide 投影 |
| rt 静态类型 / typed LIR 运算 | 已完成 s64/b64/bool + 窄整数基线 | `lang/rt/check.rkt`、`rt/ir.rkt`、`rt/emit.rkt` | 具体类型禁止隐式转换；字面量按上下文定型；`lir-unop`/`lir-binop` 携带 type；b64 使用 divu/remu/sltu；窄整数回绕 |
| type-desc / boundary manifest | 部分完成 | `rv64/metadata.rkt`、`abi/layout.rkt` | 内置 type-desc 40B + type_desc_table 进 rodata；boundary manifest 未开始 |
| runtime helpers | 部分完成 | `rv64/runtime-abi.rkt`、`rt/emit.rkt` | boot/halt/stack overflow/underflow adapter 已落；alloc/GC/boundary 后续 |
| inline asm | 分析/分配基线完成 | `rt/asm-analysis.rkt`、`rt/analyzer.rkt`、`rt/regalloc.rkt` | bind 方向/effects 覆盖/fixed/clique 已进入统一分析；raw emit 当前要求绑定在寄存器 home，spilled materialization 后续 |

### 8.2 缺口清单（Backlog）

以下 ID 在设计、代码注释和后续提交中保持稳定：

- **B-01 rt 后端（已由 `design/rt-backend.md` 实现替代旧 MIR 基线）**
  - 实现：`backend/rt/{ir,analyzer,asm-analysis,lower,optimize,liveness,regalloc,assign,emit,compile}.rkt`；旧 `backend/rv64/{mir,liveness,codegen}.rkt` 已删除。
  - 验收覆盖：`liveness-test.rkt` 覆盖 analyzer、显式 param/entry live-in、call-live caller-save、slot 复用、临时槽 live-map、循环 fixpoint、干涉与 located 无 vreg；`optimizer-test`/`asm-analysis-test`/`backend-meta-test`/`rt-slice-test`。

- **B-02 frame-layout 二进制描述符（已完成 rt 基线）**
  - 实现：`code-desc` 扩展为 64B，+56 指向 `frame_layout_<fn>`；`frame_layout_<fn>` 为 88B，记录 size/align/ptr/raw/value 窗口/nparam/param-slots/flags；ABI 常量集中在 `abi/layout.rkt`；MIR 分配器按 class 分区并拒绝非连续窗口/混合参数 class。
  - 验收覆盖：`abi-test` 校验描述符偏移与大小；`backend-meta-test` 校验 rodata label、code-desc 链接字段、class 窗口和非连续 class 报错；GC 扫描器可直接消费该描述符。

- **B-03 分段栈 overflow/underflow（已完成 rt 基线）**
  - 实现：非尾/尾调用栈检查失败跳到 per-callsite stub；`rt_stack_overflow` 叶子分配器从 `0x80200000..0x80600000` 固定 64KiB 段 arena bump 分配（游标在 bss runtime 槽，boot 初始化），stub 填段头 link/limit/owner/ur.ret-addr/ur.parent-sfp、建新段首帧并复制参数；函数返回 parent=0 时跳 `rt_stack_underflow` 按 ur 记录恢复父段 seg/slim/sfp 并跳到 ur.ret-addr；尾调用从某段首帧溢出时继承段头 ur 链并直接链接父段。arena 耗尽 fatal 返回 255。
  - 验收覆盖：`rt-slice-test` 深度 10000 的非尾递归跨多段运行并返回 42；`backend-meta-test` 校验 overflow/underflow helper label 与定义。段冻结/GC 根链留待 M3。

- **B-04 data/bss/global 槽与 module init（已完成 rt 基线）**
  - 实现：rt 支持 `(define (type name) init)` 全局定义、全局读/写（`rt-global-ref` / `rt-global-set!`）、模块 `require`/`provide` 与 provider-first 拓扑合并；MIR 增加 global load/store；codegen 生成 data 字面量初始化、bss hole + reserve、每模块 `rt_module_init_*` 运行期初始化，以及调用全部 init 后进入 entry 的 `%rt-start` wrapper；image 通过 riscv-compiler 多段布局物化 c/rodata/data 并保留 bss hole。
  - 验收覆盖：`rt-slice-test` 多模块全局初始化顺序 + data/bss 读写 + 全局 `set!`（QEMU 退出码 47）；`backend-meta-test` 校验 data/bss label、rich items、模块 init code-desc 与 flat image data 字节。

- **B-05 liveness / code-map 的 safepoint 完整性**
  - 现状：只对非尾调用返回点写 code-map；MIR 已把临时槽纳入 live mask，但尚无分配点/continuation 恢复点 safepoint。
  - 目标设计：mir 层标注所有 safepoint（call / alloc / capture / resume），code-map 按 PC 排序并记录 live value/ptr slot；raw slot 不追踪但保留在 frame-layout class 中。
  - 验收：GC 在 call/alloc 点扫描不丢根；code-map 与 `frame_layout` 联合测试。

- **B-06 运行时 helper 实现**
  - 现状：`runtime-abi.rkt` 有 label 表；B-03 已实现 stack overflow/underflow asm adapter；alloc/GC/boundary 仍未实现。
  - 目标设计：boot/trap/underflow/overflow 少量 asm adapter；alloc/GC/module-init/boundary helper 优先用 rt 语言编译。所有 helper 使用统一 raw 帧协议。
  - 验收：helper 调用点有 code/frame 描述；边界 wrapper 与 root 保存测试。

- **B-07 type-desc / boundary manifest（type-desc 已完成内置基线，boundary 未开始）**
  - 实现：`abi-type-desc-bytes=40` 与 kind/dynamic-nptr 常量进 ABI；`metadata.rkt` 生成每个内置类型的 `type_desc_name_<t>` / `type_desc_<t>` 与 `type_desc_table`，rt/scheme 镜像均确定性发射；`abi-test`/`backend-meta-test` 校验字段与 rodata 链接。
  - 后续：`boundary-manifest`（rt raw entry 签名/frame-layout/参数槽、转换规则）；scheme wrapper 消费 manifest；跨边界 fixnum/bool/addr/void 与 GC root 保存。

- **B-08 长跳转的规模边界**
  - 现状：`branch-jal` 覆盖 ±1MiB，`jump-auipc-jalr` 覆盖 auipc+jalr 范围；当前 code segment 固定 64KiB，所以安全。`jump-form` 默认使用 `R-t0` 作为 scratch。
  - 后续约束：如果 code segment 上限调整到 >1MiB，条件分支必须改 `branch-auipc-jalr`；所有 `jump-form` 调用点必须保证 scratch 寄存器在跳转点已死；若引入寄存器分配器，必须把这些定义成显式 clobber。
  - 验收：长函数/golden asm 测试，超范围前由 layout/check 明确报错，不静默溢出。

- **B-09 活跃性分析的语义边界**
  - 现状：MIR 已用虚拟 slot id + 标准 def/use 数据流；scheme core AST 已 binding-resolved（整数 binding id / 全局 id symbol），scheme lowering 不再按名字查变量；rt 模块级函数/全局已使用模块作用域唯一 id，局部变量仍按名字查；调用结果槽在调用点从 live-map 排除。
  - 未来：rt local binding 也改为共享 resolved key；scheme 增加 alloc/safepoint 语义并让 live-map 按 value/ptr class 消费。

- **B-10 测试覆盖缺口**
  - 当前覆盖：rt 算术/let/call/if/cond、尾调用、跨多段深层非尾递归/underflow、MIR/临时槽 live-map/slot 复用/class/循环 fixpoint、frame/metadata/code-map/long-jump/liveness、rt 多模块全局/data/bss/module init、rt 类型拒绝/prim 类型标注/模块作用域 id/require-provide 投影、b64 无符号与 s64 有符号 QEMU、模块私有同名隔离、scheme fixnum/算术/if/pair/closure/嵌套捕获/全局 set!/多模块 require/provide、type-desc rodata、ABI 常量、宏/scope 测试。
  - 待补：长函数/大栈帧、多函数远分支 golden、段冻结/GC、scheme 常量池/其余核心值/尾调用、continuation、boundary。

- **B-11 rt 类型化 MIR 运算（已完成 s64/b64/bool 基线）**
  - 设计：`rt-prim` 在 check 阶段写入操作类型；`mir-unop`/`mir-binop` 带 `type`；codegen 按 type 选择 signed/unsigned 指令；具体类型禁止隐式转换，整数常量按上下文定型；详见 `design/rt-frontend.md`。
  - 验收：`tests/lang/rt-frontend-test.rkt` 覆盖类型拒绝、prim 类型标注、前向名称与重复参数诊断；`tests/backend/rt-slice-test.rkt` QEMU 覆盖 b64 无符号比较/除/余与 s64 有符号比较。

- **B-12 rt 模块绑定身份与协议投影（已完成 value 基线）**
  - 设计：parse 阶段按模块路径生成 `path__name` scoped id；provider-first 拓扑；require/provide 使用 `common/module-spec.rkt` variant struct 投影到 value/function 绑定；不支持的 spec 明确报错。
  - 验收：`rt-frontend-test` 覆盖私有同名隔离、rename-out、rename-in/only-in/prefix-in、all-defined-out/prefix-out；`rt-slice-test` QEMU 覆盖跨模块投影运行结果。

- **B-13 rt 语言类型/内存表面扩展（待开始）**
  - 现状：仅 `s64/b64/bool/void`，无地址/指针/load-store/窄整数/char/string/bytes/聚合/lambda-ptr/inline asm。
  - 目标：按 `design/module-syntax.md §7.2` 与 `design/rt-frontend.md §5` 逐步接入 typed load/store、显式类型转换 primitive（不做隐式 cast）、`lambda-ptr`、聚合与 inline asm；同步扩展 MIR type 字段与测试。

### 8.3 设计约束提醒

- scheme 首个切片已使用 `value` 槽与 frame-layout value 窗口，但尚无 GC；
  closure/heap 分配是纯 bump，没有 safepoint/alloc root 保存，不能当作 scheme
  精确 GC 完成态。
- 在 B-05 完成前，scheme `code-map` 只覆盖普通/间接调用返回点，不包含 alloc
  等 safepoint，不能作为 scheme 精确 GC 的唯一依据。
- 当前分段栈已在固定 arena 上 bump 分配且不做 GC 回收；arena 耗尽会 fatal 返回 255，最终需接入段空间 GC/allocator（M3）。
