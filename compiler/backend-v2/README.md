# RV64 共享后端设计

> 本文件是后端机器层的唯一设计真源。语言前端、LIR、ABI 分别由
> `compiler/lang/rt/`、`compiler-scheme/lang/scheme/`、`compiler/abi/` 与
> `compiler-scheme/abi/` 定义；这里只规定从 LIR 到最终 image 的机器层契约。

## 1. 核心原则

1. **代码布局在寄存器分配之前固定。**
   emitter 只发固定字节尺寸的 pcode item；layout 与分支松弛在 RA 前完成。
   RA 只能改变 pvreg 的 home（物理寄存器或帧槽），不能改变任何 item 的尺寸、
   控制形式或 code label 地址。
2. **分支松弛的 scratch 是普通 pvreg。**
   长分支/长跳转需要的 scratch/base 是松弛阶段创建的短生命周期 pvreg，交给
   同一套寄存器分配着色；不预留、不硬编码任何物理 scratch 寄存器。scratch
   是 item-local 的，且必须 register-only、不可 spill。
3. **所有 pvreg 的 home 在 relaxed-pcode 上统一分配。**
   不在 LIR/layout 前按 LIR 干涉图预着色普通 vreg 的 home slot。L5 在
   relaxed-pcode 上重算 liveness 与干涉，决定每个 pvreg 是 register home 还是
   slot home；slot 复用也只在 pcode 干涉图上做。
4. **call/safepoint 屏障语义必须显式进入 pcode。**
   pcode 中每个真实调用和每个 GC safepoint 都是 barrier/clobber-all 点。
   跨越 barrier 存活的 pvreg 必须落 slot；这个集合由 relaxed-pcode 自己推导，
   不依赖语言侧事先给出的 forced 名单。emitter 合成的 helper 调用同样是 barrier。
5. **code layout 与 frame facts 解耦。**
   frame 的原始 ABI 槽布局与 home 池起点在 emitter 前固定；普通 home slot 的
   数量、offset 与最终 frame size 在 L5 分配后固定。代码只使用固定尺寸的
   `phome-load/store` 和 `pframesize`，所以最终 frame facts 变化不会移动代码。
6. **data/metadata 只在最终阶段布局一次。**
   L4 layout 只处理 code；data/rodata/bss 与依赖最终 frame facts 的 metadata
   在 L7 统一布局、检查、编码。code 对 data 的引用使用固定尺寸地址形式，最终
   image/check 负责范围与符号解析。

## 2. 阶段与不变量

```text
L0  Language LIR
L1  Analyzer + Liveness                 -> lir-facts / barrier / safepoint facts
L2  Frame layout plan                   -> frame-layout-plan（原始 ABI 槽 + home 池起点）
L3  Emitter                             -> raw-pcode（固定尺寸 item）
L4  Code layout + branch relaxation     -> relaxed-pcode（固定 code 布局）
L5  Pcode liveness + home allocation    -> home-assignment + final frame-facts
L6  Lower                               -> lowered-program（尺寸与 code label 不变）
L7  Final data/metadata + image         -> flat image / artifact
```

| 层 | 负责 | 不负责 |
|---|---|---|
| L1 | 单一指令分析源、uses/defs/effects/barrier/safepoint、CFG、liveness | home 选择、帧布局 |
| L2 | ABI 原始槽布局、frame policy、home 池起点、帧对齐 | vreg 的 register/slot 选择、slot 数量 |
| L3 | 固定尺寸 pcode、逻辑控制形式、phome/pframesize 占位、显式 barrier/safepoint | 物理寄存器分配、data/metadata 布局 |
| L4 | code-only layout、单调分支松弛、scratch pvreg 创建 | 物理寄存器选择、frame 布局 |
| L5 | relaxed-pcode 上的 liveness/干涉、barrier/safepoint must-slot、scratch 优先着色、最终 frame facts | 模板语义、改变 code layout |
| L6 | pvreg home 与 pframesize 解析、尺寸/布局保持检查 | 重新松弛、重新分配 home |
| L7 | data/rodata/bss/metadata 最终布局、校验、编码、source map | 回头修改 code 地址或 frame facts |

## 3. 数据契约

### 3.1 `lir-facts`

语言侧 analyzer/liveness 输出，供 emitter 和共享工具使用：

```text
lir-facts(
  function-key
  nparams
  nvregs
  original-slots               ; 参数/local/aggregate/sret 等原始 ABI 槽
  blocks
  frame-policy
)

lir-block-facts(
  label
  item-count
  terminator-successors
  item-infos
  item-live-in / item-live-out
)

item-info(
  uses / defs / all-vregs
  effects                      ; pure / read / write / call / alloc / trap ...
  barrier? / clobber-all?
  safepoint? / site-id
)

safepoint-sites(
  site-id -> (live-vreg-ids, kind, extra)
)
```

要求：

- 每个语言只有一份 analyzer；optimizer、liveness、emitter、metadata 不重复解释
  指令语义。
- 每个 block 恰有一个 terminator；successor 顺序稳定。
- vreg/slot 引用在 `0..n-1` 内；无洞、无重复。
- safepoint 的 live 集合由 liveness 统一派生；alloc site 额外包含 slow-stub 返回
  后仍要读取的 source operands，规则固定在 analyzer/liveness 中。

### 3.2 `frame-policy`

ABI/语言差异集中为策略值，不复制多套后端：

```text
frame-policy(
  name
  frame-alignment
  header-bytes
  return-offset / parent-offset / return-gc-info-offset
  param-start-offset
  slot-class-default             ; raw / value
  home-slot-size                 ; 通常 8
  frame-size-item-size           ; 4 或 8，固定值
  home-slot-max-offset           ; home slot 必须可编码的范围约束
  overflow/underflow helper policy
  frame-header-write-policy
)
```

### 3.3 `frame-layout-plan`

L2 只布局**原始 ABI 槽**，不预分配任何 vreg home：

```text
frame-layout-plan(
  function-key
  frame-policy
  original-frame-layout         ; 原始槽的 offset/size/align/class
  original-slot-count
  original-frame-bytes          ; 原始槽结束位置（对齐后）
  home-area-start-offset        ; 追加 home 池的固定起始字节偏移
  fn-key / pvreg-namespace
)
```

约束：

- 原始槽 offset 在 L2 后永久不变。
- `home-area-start-offset` 是 home 池第一个可分配字节，不得由“vreg 0 的 offset”
  推导。
- 普通 home slot 的数量、复用和 offset 由 L5 决定；因此原始布局与 code layout
  都不依赖具体 spill 数量。
- `home-slot-max-offset` 由 frame policy 给出；超范围时 L6 明确诊断，不静默截断。

### 3.4 pcode item

```text
结构:      plabel | palign | ppad
具体指令:  pinstr
值访问:    phome-load | phome-store | phome-addr
帧大小:    pframesize
条件控制:  pbranch | pbranch-jal | pbranch-auipc
直接跳转:  pjump | pjump-auipc             ; 非返回，无 fallthrough
间接跳转:  pjump-indirect                  ; (reg, cont?)，返回/尾调用/continuation
调用:      pcall | pcall-auipc | pcall-indirect
                                           ; clobber-all barrier + 显式 cont label
safepoint: psafepoint                      ; (site-id, kind)，barrier 标记
```

约束：

- `pinstr` 只含物理寄存器、立即数、CSR、符号；不得含 pvreg，不得隐藏可松弛
  控制伪指令或隐式调用。`convert.rkt` 对未知控制形式报错。
- `phome-load` / `phome-store` 固定 4 字节：register home 降到 move，slot home
  降到单个 load/store；slot offset 必须落在 `home-slot-max-offset` 内。
- `phome-addr(pvreg, reg)` 固定 4 字节：取 slot home 的地址（`addi reg, sfp, offset`）；
  目标 pvreg 必须分配 slot home，L5 将其视为 must-slot。
- `pframesize(key, reg)` 的字节数由 `frame-policy.frame-size-item-size` 固定。
  不得出现“某个 frame size 恰好能短编码”导致 item 尺寸变化。默认 8 字节，
  确保任意合法 frame size 不改变布局；只有策略显式证明上界时才允许 4 字节。
- 所有控制 item 的字节尺寸固定；长形式所需 scratch/base 是 pvreg。直接跳转没有
  link 寄存器字段；真实调用一律走 `pcall*`，不存在“按 link 推断调用”的旧语义。
- `pcall*` 是 call-like barrier：带显式返回延续 label（`cont`），并 clobber-all。
  `cont` 是 CFG/元数据事实，不进入机器指令编码；它让 pcode CFG 不依赖物理相邻性，
  从而能精确建模帧头 `return_pc` 指向任意 label 的 ABI 返回。
- `pjump-indirect(reg, cont?)` 是固定 4B 的非返回间接转移（`jalr x0, reg, 0`），
  用于 return、间接尾调用、continuation 恢复/abort/apply。`cont` 可为 `#f`（无本地
  后继）或一个已知的本地延续 label（例如 prompt 返回 trampoline 回到 site 的 CFG
  边）；它同样不编码进指令。
- `psafepoint(site-id, kind)` 是 GC/运行时精确点；它与 `pcall*` 都使跨越该点
  存活的 pvreg 成为 must-slot。emitter 合成的 overflow/helper 调用必须发成
  `pcall*`，不能作为隐式 `pinstr` 跳转。`pinstr` 不得承载任何分支、跳转、调用或
  间接控制；`convert.rkt` 对非零 link 的 `jal`/`jalr`（调用）、预松弛长控制形式和
  未知控制形式直接报错。
- 条件分支有 target + fallthrough；`pjump`/`pjump-auipc` 只有 target；
  `pjump-indirect` 只有可选 `cont`；call 有 target（若本地）+ `cont`；pcode CFG 完全
  由 item 类型和显式字段/facts 决定，不假设物理下一条。

### 3.5 `relaxed-pcode`、`home-assignment`、`lowered-program`

阶段类型必须可区分，公开 API 只接受正确阶段：

```text
raw-pcode        ; emitter: 固定尺寸、短控制形式、无 relax scratch
relaxed-pcode    ; relax: 控制形式稳定，含 item-local scratch pvreg
home-assignment  ; L5 输出：
                 ;   register-homes: pvreg -> preg
                 ;   slot-homes: pvreg -> byte offset（来自固定 home 池）
                 ;   frame-facts: slot-count / frame-size / home-area-start
                 ;   safepoint-live-slots: site-id -> slot offset 集合
lowered-program  ; L6 输出：无 pvreg、concrete asm items、固定 code 布局
```

## 4. L4 布局与分支松弛

- layout 是 code-only：只由 code item 的固定尺寸和 label 计算地址。
- 松弛单调升级：

```text
B ±4 KiB -> branch-jal ±1 MiB -> branch-auipc-jalr ±2 GiB
pjump ±1 MiB -> pjump-auipc ±2 GiB
pcall ±1 MiB -> pcall-auipc ±2 GiB（保持 cont）
```

- 长形式需要的 scratch/base 由 `relax.rkt` 创建新 pvreg；不选择、不预留物理寄存器。
- 松弛稳定后，再跑一遍不会再改变控制形式。
- 未解析的外部目标保守升级到最宽形式，最终 encoder 校验 ±2 GiB。
- `check-layout-preserved` 在 lower 后校验所有 code label 地址与 item 尺寸未变。

## 5. L5 pcode liveness 与 home 分配

输入是 `relaxed-pcode` + `frame-layout-plan`。

1. **pcode liveness/干涉**：以 `phome-load` 为 use、`phome-store` 为 def；控制
   scratch pvreg 视为 item 内定义并使用；`pcall*`/`psafepoint` 是 barrier：
   其 live-out 中所有 pvreg 标记为 must-slot。该集合由 pcode 自身计算，不读取
   语言侧预先给出的 forced 名单。
2. **must-register**：relax scratch/base pvreg 不可 spill、必须 register home。
3. **着色**：
   - 先给 must-register pvreg 着色；不足则明确报错；
   - `pcall*`/`psafepoint` 的 must-slot pvreg 不参与寄存器着色，直接分配 slot home；
   - 其余 pvreg 在 pcode 干涉图上着色：能拿寄存器则拿寄存器，否则 spill 到 home
     池中的 slot；不相邻的 spill pvreg 可以复用同一 slot offset。
4. **frame facts**：根据使用的 home slot 计算最终 slot count 与 frame size，写入
   `frame-facts`；最终 frame size 必须不超过目标平台单段可容纳上限，否则 L5 明确
   报错。已有原始槽 offset 和 `home-area-start-offset` 不变。L5 结束前显式校验
   home 唯一性、register/slot 不混用、must-slot 不在寄存器、scratch 不在 slot、
   干涉边两端不共享 register 或 slot。
5. **safepoint 映射**：每个 site 的 live pvreg 都在步骤 1 被标为 must-slot，
   因此此时都有确定的 slot offset；生成 `site-id -> live-slot-offsets`，供 L7
   生成 GC `live_mask`。
6. **不变量检查**：pcode 干涉图中有边的两个 pvreg 不得拿到同一 slot offset；
   所有 pvreg 恰有一个 home；must-slot 不得在寄存器；scratch 不得在 slot。

## 6. L6 Lower 与 L7 Final Image

- `phome-load/store` 解析为 4 字节 move 或 load/store。
- `pframesize` 解析为最终 frame size，输出 item 字节数必须等于
  `frame-size-item-size`。
- `pcall*`、长分支、长跳转按控制形式解析，输出尺寸等于 relaxed-pcode 尺寸；
  per-unit frame policy 用于 slot 范围检查，`pframesize` 尺寸按 key 的 policy 解析。
- lower 后每个 item 字节数、每个 code label 地址必须与 relaxed-pcode 完全一致。
- 最终 frame facts（slot count、frame size、各 vreg home、safepoint live slots）
  一次性交给 metadata 生成器；code-desc、GC live_mask、rt/srt descriptor、interface
  都消费同一份 facts，不再有旁路 frame-size hash 或分配后重算。
- L7 一次性布局 data/rodata/bss/metadata，完成符号解析、范围检查、分支/地址检查、
  编码与 source map 解析；此后不再修改 code 地址或 frame facts。

## 7. 强制不变量清单

### 分析与 pcode

- [ ] 每条指令的 uses/defs/effects/barrier/safepoint 唯一来自 analyzer。
- [ ] vreg/slot dense、无洞；每 block 恰一个 terminator。
- [ ] `pinstr` 无 pvreg、无隐式控制流/调用；未知控制形式、非零 link 调用和预松弛
  控制形式报错。
- [ ] `phome` / `pframesize` / 所有控制 item 的字节尺寸固定且有单一尺寸来源。
- [ ] raw-pcode 不含 relax scratch；pcode 不含物理 home 决策。
- [ ] 所有真实 call（含 emitter 合成 helper call）都是显式 `pcall*` barrier；
  所有 GC site 都是显式 `psafepoint`。

### layout / relax

- [ ] layout 为 code-only；data/metadata 不参与 code 地址计算。
- [ ] relax 单调升级、稳定；只创建 pvreg scratch，不选择/预留物理寄存器。
- [ ] 未解析外部目标保守升级，最终编码校验 ±2 GiB。

### liveness / home allocation

- [ ] L5 在 relaxed-pcode 上重新计算 liveness 与干涉。
- [ ] must-register scratch 优先着色且不可 spill；不足则诊断。
- [ ] `pcall*` / `psafepoint` 的 live pvreg 全部被推导为 must-slot 并拿到 slot home；
  `pcall*` 必须有显式 continuation label。
- [ ] 普通 pvreg 二选一：register home 或 home 池 slot；slot 复用仅在 pcode 图上。
- [ ] 原始 ABI 槽 offset 与 `home-area-start-offset` 不变；不新增其他固定区。
- [ ] pcode 干涉边两端不得共享同一 slot offset。
- [ ] 所有 pvreg 恰有一个 home；safepoint live-slot 映射完整。

### lower / image

- [ ] phome 固定 4B；pframesize 固定策略尺寸；slot offset 超范围明确诊断。
- [ ] lower 不改变任何 item 尺寸和 code label 地址。
- [ ] final frame facts 唯一来源；metadata 不重算第二份。
- [ ] data/rodata/bss/metadata 只在 L7 布局一次；无 post-layout 回写。
- [ ] 所有符号/重定位/分支距离/段容量/对齐最终校验通过。
- [ ] 无 hash 遍历顺序依赖；输出确定可复现。

## 8. 禁止模式

1. 在 relax 阶段选择、预留或硬编码物理 scratch 寄存器。
2. 在 LIR 阶段按 LIR 干涉图预分配普通 vreg 的 home slot，再在 pcode 阶段复用或
   改写另一套 slot 分配。
3. 在 RA 后改变 pcode item 尺寸、控制形式或 code label 地址。
4. 让 emitter 合成的 helper 调用绕过 pcall barrier，或让 barrier-live pvreg 留在
   寄存器里。
5. 让 metadata 消费 LIR 阶段预猜的 frame facts，而不是 L5 后的最终 frame facts。
6. 在 pre-RA layout 中布局 data/metadata 并假设最终布局不变。
7. 在 `pinstr` 中隐藏控制流、调用或可松弛伪指令。
8. 把直接跳转与 call 语义混用，靠 link 寄存器推断是否返回；或把间接控制/调用
   藏进 `pinstr`。
9. 为 rt/srt/scheme 各自复制 layout/relax/allocate/lower/image 编排。
10. 保留两套并行的 frame-size 来源、旁路 hash、旧 located-LIR 变体或兼容层。
