# srt：scheme runtime 层

> scheme runtime 名为 **srt**，源文件位于顶层 `runtime/srt/*.srt`，使用独立 reader policy
> 与模块身份 `(module (srt ...) srt ...)`；编译桥/帧布局/发射器/ABI 位于
> `compiler-scheme/srt/`。
>
> `compiler/` 的 `rt` 是独立 raw 语言，默认 16B raw frame；srt 只单向引用/复用 `compiler/`
> 已有前端与后端算法函数，不修改 `compiler/` 的任何文件、不引入 profile 开关，保证 rt 编译流
> 干净。srt 调用协议与 scheme 相同：同一个分段栈、同一套固定寄存器、24B scheme frame header、
> caller 建帧、直接跳转；srt 帧不进入 scheme GC 扫描。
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
4. 复用 rt 的 `compile-rt-typed-located`（verify/optimize/liveness/regalloc/assign）与
   materialize/final-verify，得到 located LIR；
5. 用 srt 自己的 `frame.rkt`/`emit.rkt` 按 24B scheme frame 发射 asm（不使用 rt 16B frame
   emitter，不使用 profile 开关）；
6. 从 srt 声明与 located program 解析 `sc_gc_alloc_raw`：link-label、frame-size、参数槽偏移
   （24/32/40/48/56）；
7. 沿 located call graph 计算静态栈预算 `budget(f) = frame_size(f) + max(budget(callee))`，
   检环并拒绝超段容量；
8. 将机器标签 `rt_*` 重命名为 `srt_*`，生成源名 alias；
9. 与 scheme asm-program 合并（code/rodata/data/bss、alias、source map）；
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

## 2. scheme → srt 直调（alloc slow stub）

scheme alloc fast path 用完时进入 per-site slow stub，按普通 scheme 直调构造 24B frame 并
跳到 srt 编译出的 `sc_gc_alloc_raw`：

```text
scheme 24B frame (参数槽偏移 24/32/40/48/56):
  +0   return_pc     = scheme site resume label
  +8   parent_offset = scheme caller sfp - scheme seg（非 0）
  +16  return_gc_info= scheme site gc_info pointer
  +24  size          = requested raw byte size
  +32  caller_sfp    = scheme caller frame address
  +40  gc_info       = scheme safepoint gc_info pointer
  +48  caller_seg    = scheme caller segment base
  +56  ctx           = scheme context pointer (R-ctx)
```

- srt 函数无 hidden closure-self，参数从 slot0（offset 24）开始；
- 不切换 `seg/slim/sfp/ap/lim/ctx`，只有普通 scheme safepoint 的 save-map 寄存器保存/恢复；
- 栈检查：`srt_frame_base + srt_chain_budget <= slim`；不足走 scheme `sc_stack_overflow`
  （从 stack arena 分配新活动段，不触发 GC）；
- 正常返回：srt 返回序列读 `return_pc/parent_offset`，恢复 `sfp = seg + parent_offset`
  并跳回 site label；
- overflow 路径：scheme overflow helper 从 arena free list 优先取空闲段，否则分配新段，
  在新段首帧建 24B frame（`parent_offset=0`，写 `return_gc_info`），设 `ur-ret-addr=site label`、
  `ur-parent-sfp=caller_sfp-caller_seg`；返回走 `sc_stack_underflow` 恢复旧段/旧 sfp，
  不再活跃的旧段回收进 arena free list 供后续复用（snapshot 已复制，不共享）；
- srt→srt 调用同样使用 24B caller-built frame 和 scheme stack helpers。

## 3. srt GC 入口约定

`runtime/srt/gc.srt` 导出：

```text
sc_gc_alloc_raw(size, caller_sfp, gc_info, caller_seg, ctx) -> b64
sc_stack_capture(caller_sfp, gc_info, caller_seg, ctx, resume_pc, scratch) -> cont
sc_stack_restore(cont, cursor_addr, seg_size, arena_end) -> top_seg
```

- `sc_stack_capture` 计算 continuation + 顶层到底层的 `stack-snapshot` 链总大小，经
  `sc_gc_alloc_raw` 一次连续分配后按对象头切分；它把总字节数写入 `scratch[0]`，供 scheme
  capture stub 重装 `ap`；活动段只读复制，不搬移；
- `sc_stack_restore` 从 segment arena free list/新段分配新活动段链并复制 snapshot 帧区
  （不与 snapshot 共享字节），返回新顶段基址；scheme resume stub 据此安装 `seg/slim/sfp`、
  设置 `rv` 并跳 `resume_pc`；
- 两者由 scheme emitter 的 capture/resume 原语 stub 直接调用；GC 扫描 continuation 时
  沿 `top_snapshot`/`link` 更新帧槽与 link 指针。

- GC 在当前活动栈上运行，不切换 GC stack；srt 帧自身不参与扫描；
- 以显式 `caller_seg/caller_sfp/gc_info` 为起点按 scheme 24B frame header 和
  `gc_info -> live_mask/slot_count` 原地扫描活动 scheme 栈；跨段沿活动段
  `link/ur-parent-sfp` 回溯（活动段在 arena 中，不搬移）；
- 扫描 globals/constants/extra-roots/runtime_roots/context 固定根；
- Cheney 扫描 to-space（`sc_gc_scan_object` / `sc_gc_scan_layout` / `sc_gc_scan_window` /
  `sc_gc_copy_forward`）；continuation/snapshot 走显式 scanner；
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
3. srt 与 scheme 共享 24B frame/分段栈/固定寄存器调用协议；srt 帧不参与 GC 扫描；
4. srt 调用图无环；静态 budget 编译期校验；
5. ABI 常量单一来源：scheme 侧 `compiler-scheme/abi/scheme.rkt`，srt 宏表镜像由 host 单测校验；
6. 所有 srt 新源码必须提供 host 单测与 QEMU 行为测试。
