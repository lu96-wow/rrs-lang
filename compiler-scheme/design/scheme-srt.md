# srt：scheme runtime 层

> scheme runtime 名为 **srt**，源文件位于顶层 `runtime/srt/*.srt`，使用独立 reader policy
> 与模块身份 `(module (srt ...) srt ...)`；编译桥/帧布局/发射器/ABI 位于
> `compiler-scheme/srt/`。
>
> `compiler/` 的 `rt` 是独立 raw 语言，默认 16B raw frame；srt 只单向引用/复用 `compiler/`
> 已有前端与后端算法函数，不修改 `compiler/` 的任何文件、不引入 profile 开关，保证 rt 编译流
> 干净。srt 使用同一套固定寄存器、24B scheme frame header、caller 建帧、直接跳转；但
> srt helper 运行在独立固定 runtime/GC stack（`R-seg/R-slim/R-sfp` 临时切到 runtime stack），
> 不与 scheme 分段活动栈混用；srt 帧不进入 scheme GC 扫描。
>
> scheme ABI 见 `design/scheme-abi.md`，GC 见 `design/scheme-gc.md`，后端流水线见
> `design/scheme-backend.md`；rt 语言/后端见 `design/rt-syntax.md` / `design/rt-flow.md`。

## 0. 边界与目录

```text
compiler/            rt 独立 raw 语言编译器（默认 16B raw frame）
compiler-scheme/     scheme 编译器 + srt 编译桥（单向依赖 compiler）
runtime/srt/         srt 运行时源模块（*.srt，模块语言 srt）
```

- `compiler/` 不引用 `compiler-scheme/`、`runtime/` 或 srt 语义；
- `compiler-scheme/srt/reader.rkt`：srt reader policy（language `srt`）；
- `compiler-scheme/srt/compile.rkt`：读取/宏展开 srt 模块、调用 rt 既有 frontend/backend
  算法 passes、用 srt 自己的 frame/emit 产出 asm、重命名机器标签到 `srt_*`、与 scheme asm 合并；
- `compiler-scheme/srt/frame.rkt`：srt 自有 24B scheme frame 布局；
- `compiler-scheme/srt/emit.rkt`：srt 自有 RV64 emitter（24B frame header、`sc_stack_*` 栈
  helper、无 platform boot/halt）；
- `compiler/` 保持未修改：不新增 profile 参数/开关，不引用 srt/scheme；
- srt 不改变 `rt` 语言表面/公共 driver/默认 ABI；rt 测试保持独立。

当前 srt 模块：

```text
runtime/srt/abi.srt       zero-arg compile-time macros for scheme ABI constants
runtime/srt/prelude.srt   raw load/store/cast/comparison macro helpers
runtime/srt/trap.srt      fatal exit through QEMU virt test finisher
runtime/srt/gc.srt        precise semispace GC + snapshot/stack runtime
```

`runtime/srt/abi.srt` 常量与 `compiler-scheme/abi/scheme.rkt` / `compiler/abi/raw.rkt` 对应，
由 host 测试逐项校验；机器标签统一 `srt_*` 前缀（源级名称 `sc_gc_alloc_raw` 等由 alias 保留）。

## 1. srt 编译桥（compiler-scheme/srt/compile.rkt）

1. 按路径排序读取 `runtime/srt/*.srt`，用 srt reader policy 读取；
2. 共享宏前端展开 `define-syntax`/`syntax-rules` 等宏；
3. 将 srt 模块适配进 `compiler/` 既有 raw typed/backend 算法 passes（模块路径保持
   `(srt ...)`；仅在调用未修改的 rt declare 前把 macro-module language tag 适配为 raw `rt`，
   适配只存在于 `compiler-scheme/srt/`）；
4. 复用 rt 的 verify/optimize/liveness 与 srt 自己的 `frame.rkt`/`pre-emit.rkt`
   生成 24B scheme frame 的固定尺寸 pcode（不使用 rt 16B frame emitter，不使用
   profile 开关）；
5. 从 srt 声明与 pre-emit 结果解析 `sc_gc_alloc_raw` 等 helper 的 link-label、
   参数槽偏移（24/32/40/48/56）；frame size 属于最终 frame facts，在 L5 后确定；
6. 沿 call graph 计算静态栈预算 `budget(f) = frame_size(f) + max(budget(callee))`，
   检环并拒绝超段容量；预算检查在最终 frame facts 确定后进行；
7. 将机器标签 `rt_*` 重命名为 `srt_*`，生成源名 alias；rename 只改 label 字段，
   不改 rich-data 字符串/字节 payload；
8. srt pcode units 与 scheme pcode units 按最终 image 顺序合并，合并后统一进入共享
   后端：code-only layout -> relax -> pcode liveness/home allocation -> lower；
   srt 与 scheme 之间的跨段跳转由同一松弛层选择短/中/长形式；
9. 最终 metadata/data/image 由共享最终阶段生成；
10. `srt-bundle` 进程内缓存，编译确定、可复现。

### srt frame 布局（compiler-scheme/srt/frame.rkt）

```text
header-bytes        = 24  (scheme 24B header)
return-offset       = 0
parent-offset       = 8
extra-header-offset = 16  (return_gc_info; srt 内部调用写 0)
stack-overflow      = sc_stack_overflow
stack-underflow     = sc_stack_underflow
platform boot/halt  = 不发射（由 scheme image 提供）
```

参数/槽偏移由 srt frame layout 按 `24 + 8*i` 自动计算。这是 srt 自己的数据结构与 emitter 逻辑，
不是 rt 后端上的填表式 profile 开关；rt 16B frame ABI 与编译流不受影响。

## 2. scheme → srt 直调（独立 runtime/GC stack）

scheme emitter 对 `sc_gc_alloc_raw` / `sc_stack_capture` / `sc_stack_restore` /
`sc_stack_abort` / `sc_stack_apply` 的调用统一走
独立 runtime/GC stack：

```text
runtime/GC stack（固定 64KiB，位于 arena 与 heap 之间）:
  helper frame base = runtime_stack_base + 64
  +0   return_pc     = scheme stub 的 helper return label
  +8   parent_offset = 非零 sentinel offset（避免 srt 返回走 underflow）
  +16  return_gc_info= 0（runtime frame 不扫描）
  +24  param0...
```

- helper 调用是 pcode `pcall` barrier：跨越该点的 live pvreg 已由 L5 分配到 scheme
  当前帧槽，无 per-site save-map；将 helper 帧建在 runtime stack 上，并把 scheme
  `R-seg/R-sfp/R-slim` 暂存到 raw scratch（非 GC root）；
- 切换 `R-seg/R-slim/R-sfp` 到 runtime stack 后跳 srt helper；srt helper 内部调用继续在
  runtime stack 上使用 24B frame / 静态预算检查；
- 静态预算在编译期检查 `helper_frame_base + budget <= runtime_stack_limit`，因此 srt 内部
  调用不会进入 `sc_stack_overflow`/`sc_stack_underflow`；
- helper 通过 `return_pc` 回到 scheme stub 的 return label，stub 从 scratch 恢复 scheme
  `R-seg/R-sfp/R-slim`；`R-ap/R-lim/R-ctx` 不切换；
- GC 参数仍包含 scheme `(caller_sfp, gc_info, caller_seg, ctx)`，因此 GC 执行时在 runtime
  stack 上，只按显式根扫描 scheme 分段活动栈；
- srt 函数无 hidden closure-self，参数从 helper frame slot0（offset 24）开始。

## 3. srt GC 入口约定

`runtime/srt/gc.srt` 导出：

```text
sc_gc_alloc_raw(size, caller_sfp, gc_info, caller_seg, ctx) -> b64
sc_stack_capture(caller_sfp, gc_info, caller_seg, ctx, resume_pc, scratch,
                 mode, tag_value, tag_slot_addr) -> cont/0
sc_stack_restore(cont, old_seg, cursor_addr, free_addr, seg_size,
                 arena_start, arena_end, boot_base) -> top_seg
sc_stack_abort(caller_sfp, caller_seg, tag, out_addr,
               free_addr, arena_start) -> found/0
sc_stack_apply(caller_sfp, caller_fsize, caller_np, caller_seg,
               cont, mode, ctx, out_addr, cursor_addr, free_addr,
               seg_size, arena_start, arena_end) -> found/0
```

- `sc_stack_capture` 统一处理 full（mode=0）与 delimited（mode=1）捕获：计算
  continuation + 选定 `stack-snapshot` 链 + 相对 prompt/winder 克隆对象总大小，经
  `sc_gc_alloc_raw` 一次连续分配后按对象头切分，把总字节数写入 `scratch[0]` 供 scheme
  capture stub 重装 `ap`；活动段只读复制，不搬移；
- delimited 模式沿活动帧链按 `return_gc_info.site_kind=prompt-boundary` 找最近匹配 tag
  的 barrier frame，只复制 barrier 之上的帧，生成 `flags.cut`/`cut_sfp_offset` 底快照，
  克隆相对 prompt/winder 链；无匹配 barrier 返回 0 由 emitter 走 trap；tag 值通过
  caller 帧扫描槽（或以 immediate 值）跨 GC 保活；
- `sc_stack_restore` 在独立 runtime stack 上运行：先把旧活动链中的 arena 段回收进 free
  list（静态 boot 段保留），再从 arena free list/新段分配新活动段链并复制 snapshot 帧区
  （不与 snapshot 共享字节）；flags.bottom 的 bottom snapshot 恢复到静态 boot 段；返回新顶
  段基址，scheme resume stub 据此安装 `seg/slim/sfp`、设置 `rv` 并跳 `resume_pc`；
- `sc_stack_abort` 在独立 runtime stack 上沿活动帧链按 `return_gc_info.site_kind =
  prompt-boundary` 与 barrier prompt slot 的 tag 找最近匹配 barrier；保留 barrier 以下栈，
  丢弃其上帧并把被丢弃的 arena 段压入 free list（静态 boot 段不回收），同段时把
  barrier 所在段的 `used` 收缩到 barrier 帧起点；barrier 位于溢出段首帧时按段 underflow
  记录的 `link/ur-parent-sfp/ur-ret-addr` 返回父段并回收 barrier 所在段。结果
  `(target_seg, target_sfp, target_pc)` 写入 `out_addr[0..2]` 并返回 1；无匹配返回 0 由
  emitter 走 trap，不修改活动栈。helper 不分配、不触发 GC；
- `sc_stack_apply` 在 runtime stack 上处理 delimited/composable apply：mode 0 用当前帧与
  捕获快照帧的 interned symbol `frame_id` 单调链合并，取最近的同 tag prompt barrier 或
  shared frame 切点（含帧级 `frame_size`/barrier prompt slot）；mode 1 以 caller wrapper
  的 parent frame 为切点。回收切点之上的 arena 段、收缩保留段 `used`，只将 shared frame
  之上的 unshared slice 从 snapshot 复制到 fresh segments，重写最低恢复帧
  `parent_offset=0` 与 bottom segment 的 `link/ur-ret-addr/ur-parent-sfp`；结果
  `(seg, sfp, pc, prompt, winders)` 写回 `out_addr[0..4]`。4 参数 apply 原语
  `%apply-delimited-continuation` / `%apply-composable-continuation` 由 `(scheme control)`
  在调用前完成相对 prompt/winder clone-splice 与 `%wind-step`，发射模板用预拼接的
  prompt/winders 覆盖 helper 的默认动态根；2 参数原语保留基础 fallback。helper 不分配、
  不触发 GC；
- 五者由 scheme emitter 的 alloc slow stub / capture stub / resume stub / abort stub /
  apply stub 调用；
  GC 扫描 continuation 时沿 `top_snapshot`/`link` 更新帧槽与 link 指针；continuation
  尾部四个动态 value 字段（prompt_chain/winders/boundary_tag/reserved_state）按 value 扫描；
- `gc.srt` 显式 scanner 还包含 `sc_gc_scan_values`（type 20 values bundle 与 type 21
  mark-set 共用 kind，扫描 `+16..size` payload value 槽）；S4.3 mark set 的
  `sl-marks-bundle` 动态 size 分配复用 `sc_gc_alloc_raw` safepoint，不新增 srt helper。
- S4.1 已落地对象 scanner（prompt/winder/mark）与 context 三动态根；S4.2 已加入
  snapshot `flags.cut` 扫描停止条件、delimited capture 路径与 abort barrier 直接截断；
  apply 基础路径已由 `sc_stack_apply` 落地 barrier/shared cutoff 与 composable splice；
  `(scheme control)` 已完成相对链 splice、winder origin 身份与公开
  call/cc/composable/call/ec/values/mark-set 包装；S4.3 新增 values(20) 与
  mark-set(21) scanner 路由、mark-set collection 的 alloc 路径，以及用户模块单值上下文
  `%single-value` 检查（受信控制模块内部豁免）。

- GC 在独立 runtime/GC stack 上运行；srt 帧自身不参与扫描；
- 以显式 `caller_seg/caller_sfp/gc_info` 为起点按 scheme 24B frame header 和
  `gc_info -> live_mask/slot_count` 原地扫描活动 scheme 栈；跨段沿活动段
  `link/ur-parent-sfp` 回溯（活动段在 arena 中，不搬移）；
- 扫描 globals/constants/extra-roots/runtime_roots 与 context 的 symbol_table/
  current_exception/current_parameters/current_prompt/current_winders/reserved_root 根；
- Cheney 扫描 to-space（`sc_gc_scan_object` / `sc_gc_scan_layout` / `sc_gc_scan_window` /
  `sc_gc_copy_forward`）；continuation/snapshot/prompt/winder/mark 走显式 scanner；
- 交换 from/to 空间并写回 `ctx`，返回新对象 raw 地址；
- scheme stub 返回后依据 `rv`、请求 `size` 与 `ctx.from_end` 重装
  `R-ap = obj + size`、`R-lim = ctx.from_end`；
- 若 srt runtime helper 持有堆引用并可能触发 GC，必须把引用登记到 `ctx.runtime_roots`
  或使用带正常 `gc_info` 的 scheme 帧；
- fatal 出口在 `runtime/srt/trap.srt`：通过 QEMU virt test finisher（`0x100000` + magic）
  写 exit code 后自旋。

## 4. 不变量

1. `compiler/` 不引用 `compiler-scheme/`/`runtime/`，保持独立 rt 语言与默认 raw 16B ABI；
   srt 只能引用 `compiler/` 现有公开函数/算法，不能修改 `compiler/`，也不能给 rt 后端加语言
   profile 开关；
2. srt 源模块使用 `srt` 语言身份与 `runtime/srt/*.srt` 路径，不写成 `rt` 模块；
3. srt 与 scheme 共享 24B frame/固定寄存器调用协议；scheme 活动栈使用分段栈，srt helper
   在独立 runtime/GC stack 上运行；srt 帧不参与 GC 扫描；
4. srt 调用图无环；静态 budget 编译期校验；
5. ABI 常量单一来源：scheme 侧 `compiler-scheme/abi/scheme.rkt`，srt 宏表镜像由 host 单测校验；
6. 所有 srt 新源码必须提供 host 单测与 QEMU 行为测试。
