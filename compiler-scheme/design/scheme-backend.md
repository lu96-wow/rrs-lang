# scheme 后端设计

> 机器层通用契约（pcode、layout/relax、home allocation、lower、image）以
> `compiler/backend-v2/README.md` 为唯一真源。本文件只定义 scheme/srt 的语言侧
> 适配、LIR、24B frame、safepoint/GC metadata 与模块划分。
>
> ABI 见 `design/scheme-abi.md`；GC/栈/延续见 `design/scheme-gc.md`；
> 运行时边界见 `design/scheme-srt.md`。

## 0. 参考取舍

| 参考 | 吸收 | 不搬 |
|---|---|---|
| Chez | 精确 GC/栈扫描与完整定界延续的语义目标；清晰调用约定；编译期/运行期分层 | nanopass 大规模 pass 框架、庞大运行时、具体实现 |
| Loko | 小 pass 链：resolve/closure conversion → Core IR → 机器产物；显式 closure/freevar；裸机小型 runtime；确定性 struct | Chez 宿主依赖、整套库与宏实现 |
| chibi-scheme | 小巧核心原语 + 上层库分层；对象模型简单直接；易裁剪扩展 | 字节码 VM（已有原生 RV64 后端与分段栈 ABI） |

## 1. 流水线

```text
scheme source/file
  -> reader/frontend selector + macro/expand-program
  -> lang/scheme (binding-resolved AST, lifted lambdas)
  -> backend/scheme/analysis.rkt       (assigned/captured/boxed 绑定集合)
  -> backend/scheme/lower.rkt          (scheme Core IR)
  -> backend/scheme/lower-lir.rkt      (Core IR -> scheme LIR)
  -> backend/scheme/optimize.rkt       (确定性优化)
  -> backend/scheme/liveness.rkt       (块级 + 逐 item liveness)
  -> backend/scheme/pre-frame.rkt      (原始 24B frame、隐藏槽、safepoint site 计划)
  -> backend/scheme/pre-emit.rkt       (固定尺寸 pcode + 静态 data 骨架)
runtime/srt/*.srt
  -> compiler-scheme/srt/compile.rkt   (srt reader/macro + 复用 rt 前端/LIR/优化
       + srt 24B frame/pre-emit，标签重命名到 srt_*)
  -> scheme/srt pcode units 按最终 image 顺序合并
  -> compiler/backend-v2 pipeline：
       code-only layout -> relax -> pcode liveness/干涉 -> home allocation
       -> lower（pvreg home + pframesize 解析）-> final frame facts
  -> scheme metadata（code-desc / gc_info / live_mask）依赖最终 frame facts 生成
  -> 最终 data/metadata/image layout、校验、编码
```

关键边界：

- scheme 的 LIR、analyzer、emitter、metadata 独立；共享机器层的 layout/relax/
  home allocation/lower/image 不写 scheme 语义。
- scheme 与 srt 的 pcode units 必须在 **relax 之前** 合并，跨 artifact 的分支
  才能按最终地址距离松弛。
- scheme 的 safepoint live 值由 L5 根据 pcode 的 `psafepoint`/`pcall` barrier 强制
  到帧槽；最终 live mask、code-desc、gc_info 在 L5 后按最终 slot 分配生成。
- srt 帧不参与 scheme GC 扫描；srt helper 在独立 runtime stack 执行。

## 2. LIR 与模块职责

- `ir.rkt`：`sc-core-program/function/global/module` + 表达式变体；`local slot 0`
  固定 hidden closure-self；`free index i` 读取 closure `+16+8*i`。
- `analysis.rkt`：计算 `assigned?`/`captured?`/`boxed?`；只对必要绑定装箱。
- `lower.rkt`：四态环境解析、boxed 参数入口装箱、closure 捕获、尾位置降为
  `sc-tail-app`、合成模块 init 与入口包装。
- `lir.rkt` / `lower-lir.rkt`：Core IR 展平为基本块和 dense vreg；`nparams` 含
  hidden self；`call-direct`/`tailcall-direct` args 元素 0 为 self；`cons` 降为
  `obj-alloc` + 两次 `store`。
- `analyzer.rkt`：统一 `sl-info`（uses/defs/effects/clobbers/safepoint/site/
  alloc/call/tailcall/capture）；prim 的 pure/trap/read-memory 分类集中在此。
- `liveness.rkt`：块级整数 bitset fixpoint + 逐 item live 边界；统一定义每个
  safepoint site 的 live vreg 集合（call 用 live-out−defs；alloc/capture 额外包含
  slow stub 返回后仍需读取的 source operands）。
- `optimize.rkt`：tagged fixnum 常量折叠、同块 const/mov 传播、常量分支折叠、
  不可达块裁剪、closure-alloc -> call-direct 去虚拟化、死纯 def 删除。
- `pre-frame.rkt`：构造 24B scheme frame 的原始槽布局：参数槽 0..nparams-1、
  hidden `mark_map`/`frame_id` 槽、home 池起点；为每个 safepoint site 生成
  `site-info(label, kind)`。不按 LIR 干涉图预分配普通 home slot。
- `pre-emit.rkt`：emit scheme LIR 为固定尺寸 pcode：`phome-load/store`（4B）、
  逻辑短控制形式、`psafepoint`/`pcall*` barrier、`pframesize`（策略固定尺寸）；
  普通 vreg 的 home offset 尚不决定。生成静态类型描述/常量/全局数据骨架。
- `pre-compile.rkt`：合并 scheme/srt pcode units -> 调用共享 relax/home
  allocation/lower -> 用最终 frame facts 生成每函数 code-desc、gc_info、live_mask
  与完整 data/rodata/bss，组装最终 asm-program。

## 3. frame / safepoint / GC metadata 契约

- 24B frame header：`+0 return_pc`、`+8 parent_offset`、`+16 return_gc_info`；
  其后全部为 tagged value 槽；`slot i = frame + 24 + 8*i`。
- 原始槽固定：
  - `slot 0..nparams-1`：ABI 参数槽（slot 0 为 hidden self）；
  - `slot nparams`：`mark_map`；
  - `slot nparams+1`：`frame_id`；
  - 其后为 home 池。普通 spill 槽由 L5 在 home 池内分配；参数槽与隐藏槽 offset
    从 pre-frame 起不变。
- frame 的原始布局与 home 池起点在 pre-emit 前固定；普通 home slot 数量、offset
  与最终 frame size 在 L5 后固定。代码通过固定尺寸 `phome` 与 `pframesize` 访问，
  所以 frame size 变化不改变 code layout。
- `pcall`/`pcall-indirect`/`psafepoint` 是 pcode barrier：跨越这些点的 live pvreg
  在 L5 被强制为 slot home，不进入寄存器 root，也不需要 per-site save-map。
  emitter 合成的 overflow/helper 调用同样是 `pcall` barrier。每个 `pcall*` 带显式
  返回延续 label（帧头 `return_pc` 指向的 site/trampoline）；间接返回/尾调用/
  continuation 转移用 `pjump-indirect`，需要时带已知本地 continuation label，不靠
  物理相邻或死跳转建模。
- L5 后每个 safepoint site 的 live vreg 都有确定 slot offset；`pre-compile.rkt`
  生成 `live_mask`（bit i = slot i）与 `gc_info`：
  - `live_mask_ptr`、`slot_count`、`site_kind`、`resume_pc`、`aux_slot_base=nparams`；
  - `gc_info` 每 safepoint 48B，帧头 `return_gc_info` 直接指向；
  - 不做 `frame_layout`/`class_bitmap`/version 字段；所有槽 class=value，只靠
    `live_mask` 标记根。
- alloc slow stub 返回后仍需的 source operands 由 safepoint live 集合包含，因而
  在 L5 落 slot，GC/恢复后从 slot 重读。

## 4. 调用与栈约定

- 所有函数编译为 closure 代码：`code-desc` 在 `closure+8`，free 值从 `+16` 开始。
- hidden self 参数 slot 0，用户参数从 slot 1 起；`code-desc.nparam = 1 + user-arity`。
- 动态调用检查 `nparam == argc + 1`，从 `code-desc` 读 callee frame-size 与 entry；
  variadic closure 用 `arity flags/min-nparam + argc slot` 检查并写 rest 实参。
- caller 建帧、返回、尾调用、栈 overflow/underflow 遵循 `design/scheme-abi.md`；
  尾调用复用当前帧时保留 frame header 的 `return_pc/parent_offset/return_gc_info`
  并搬运 `mark_map/frame_id`。
- 活动栈段在固定 arena，不搬移；continuation snapshot 是普通堆对象，active 与
  snapshot 不共享字节。
- srt helper（GC/capture/restore/abort/apply）运行在固定 runtime stack；scheme
  emitter 切换 `R-seg/R-slim/R-sfp` 到 runtime stack，helper 帧 `return_gc_info=0`
  不参与 scheme 扫描。
- 寄存器角色：固定角色 `rv/ctx/seg/slim/lim/ap/sfp/zero` 不分配；`t0..t4` 为
  emitter scratch 不分配；其余 allocatable。`t5` 可分配，无松弛专用保留寄存器。

## 5. 值与对象摘要

- fixnum/char/immediate/foreign-pointer 编码来自 `abi/scheme.rkt`；`#f` 是唯一假值；
- closure/pair/box/record/vector/bytevector 等对象按 ABI 对象头写 header；半初始化
  对象在 header/字段写完前不可被 GC 观察；
- 分配走 `ap/lim` bump 快路径；耗尽进入 per-site slow stub 调 srt GC 后重试；
  GC 后仍不足/堆损坏/非法 tag/类型/元数/算术溢出走明确 fatal；
- module global 位于 data segment，初始为 `undefined` immediate；provider-first
  拓扑由前端模块图决定；`sc_start` 依次调用 init 后进入 `main`；
- 单代 semispace GC，无写屏障；对象按 type-desc/显式 scanner 精确扫描。

## 6. srt 合并边界

- srt 复用 `compiler/` 的 reader/macro/前端/LIR/优化代码，使用自己的 24B frame
  与 pre-emit；不修改 `compiler/` ABI。
- srt 机器标签重命名到 `srt_*` 并保留源名 alias；frame-layout/rich-data/source-map
  的 rename 只改 label 字段，不改字符串/字节 payload。
- srt pcode units 与 scheme pcode units 按最终 image 顺序合并后统一
  layout/relax/home allocation/lower；srt 跨段调用同样由 pcode barrier 处理。
- srt 静态栈预算沿合并后的 call graph 计算并在编译期校验。

## 7. 后续扩展边界

1. 完整 R7RS 库与数值塔/FFI wrapper 按 `design/scheme-compiler.md` 推进；
2. 继续扩展 continuation/marks/winders/prompt 的测试与语义覆盖；
3. 若未来引入对象内 raw/value 混合布局，再增加 compiler-generated field bitmap；
   不在当前 ABI 中预留版本字段。
