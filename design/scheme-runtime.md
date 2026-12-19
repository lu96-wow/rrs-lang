# scheme 运行时：固定栈、有界帧切片快照与 GC 接缝（Chez/chibi 参考）

> 状态：设计稿 + v1 运行时实现完成（多段栈 split 等后续演进除外）+ **第一版冻结见 `scheme-v1.md`**。
> **v1 机器模型已收敛为：固定单栈 + 有界帧切片 continuation（prompt 所属完整帧到 top-end）**；Chez 的堆分配
> 多段栈/overflow split/段链切片保留为后续演进，不再作为 v1 实现要求。
> 已实现：2 字帧头、精确 live-map/code-map、双 semispace 精确 GC、closure/
> box 分配与移动更新、prompt/winder/mark/continuation 对象布局、有界帧切片
> snapshot 捕获/恢复/abort、winders post/pre 转移、snapshot arena 与快照帧区
> GC 精确扫描；compiler-managed `boundary-call`（按 rt frame-layout 直建 rt 帧、
> `world-context` 状态切换）已实现。控制语义以 `scheme-control.md` 为准，边界/init/段
> 布局以 `scheme-v1.md` 与 `scheme-rt-boundary.md` 为准，ABI 以
> `scheme-abi.md` 为准，GC 算法以 `scheme-gc.md` 为准。

---

## 0. 借鉴范围

第一版采用**简化后的 Chez 形状**（完整冻结见 `scheme-v1.md`）：

1. **机器栈不使用**：scheme 调用/返回不依赖机器 `sp`/`ra`/`call`/`ret`；
   `sp`/`ra` 只留给平台入口、rt 世界或未来独立 C adapter；
2. **固定单栈（可搬移栈块）**：scheme 栈是独立 `scheme-stack` 区域中的固定大小
   帧区，由两个可搬移栈块 A/B 组成，帧随栈块整体搬移，段内从
   低地址向高地址生长；`SFP` 指向当前帧最低地址；
3. **帧头与返回地址**：`SFP[0]` 是返回地址；调用是 caller 推进 `SFP` 后跳转，
   返回是 callee 按返回地址跳回；
4. **固定栈溢出停机**：栈检查失败打印 `STACK OVERFLOW` 并停机；v1 不分配
   新段、不 split、不做跨段 underflow（保留段头/underflow 字段供后续扩展）；
5. **有界帧切片 continuation**：捕获时从目标 prompt 所属完整栈帧边界 `off`
   复制到 top-end 到 snapshot stack-block，记录 off/top-off/resume 指令点；
   快照块位于固定 immobile snapshot arena，GC sweep 回收不可达块到 free-list；
   恢复时只复制切片回固定栈，零重定位；
6. **GC 栈扫描**：固定活动栈与有界帧切片 snapshot 都按帧 live-map 精确扫描；
   活动栈块按 Chez copy_stack 可整体搬移，snapshot 块在 immobile arena 内原地
   扫描并按 mark/sweep 回收，GC 更新 owner 与 live 槽堆指针；
7. **运行时状态集中**：`world-context`（独立段，见 `scheme-v1.md §3.1`）+
   `runtime-state`；控制链在 v1 保持为模块 control globals；不引入线程。

不照搬：C 栈/FFI/`setjmp/longjmp`、Chez 的 C 参数寄存器约定、分代 GC、
并发/线程。Chez 的 `rp-header` 精确 live-mask 思路、SFP 低地址/caller 建帧/
返回协议**采用**（见 §0.1）；Chez 多段栈 split/段链复制作为后续演进。

### 0.1 去掉 `SFP[1]` layout 指针，改用精确 live-map

Chez **并不是不需要帧布局元数据**，而是把元数据放在**代码侧、按返回地址索引**：

- `SFP[0]` 存返回地址（return point）；该地址前面紧挨着
  `rp-header` / `rp-compact-header`；
- header 里有 `livemask`（哪些槽是活指针）、`frame-size`（帧大小，用于
  `trace-stack` 逐帧退栈）和 `toplink` 等字段；
- GC 扫描栈时从 `SFP[0]` 读出返回地址，再用 `ENTRYFRAMESIZE(ret)` /
  `ENTRYLIVEMASK(ret)` 直接访问返回地址前的 header（`refs/chez/c/types.h`、
  `refs/chez/s/mkgc.ss` `trace-stack`）；栈段切分/恢复也按同一个 frame-size
  逐帧走（`refs/chez/c/schsig.c`）。
- 因而 Chez 的每一帧不需要一个指向 layout 的指针；返回地址本身已经是一张
  “指向元数据的索引”，代价是编译器必须在每个返回点发射 header，GC/切分
  代码必须知道返回地址到代码/header 的映射；好处是 live mask 可以按
  **return point** 精确描述活指针，不需要把整个帧保守扫描，也不需要 prologue
  初始化 value/ptr 区。

本项目早先版本曾在帧内放 `SFP[1] = layout pointer`，配合帧级静态 layout
（`ptr/raw/value` 三区、按整帧扫描/复制）。这能避免从返回地址反查代码侧
元数据，但代价是每帧多一个字、prologue 要初始化 value/ptr 区，且死槽会被
保守保留。

**现在的决定：采用 Chez 路线，精确 GC**
- 帧内**去掉 `SFP[1]` layout 指针**；scheme 帧头压缩为 2 字（16B）：
  `SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；
- 每个 safepoint / return point 在代码侧发射 `live-map`（Chez
  `rp-header`/`livemask` 的等价物），包含 `frame-size` 与精确 lived 槽位图；
  返回地址索引 `live-map`，槽 kind/frame-size/params 由代码侧 `frame-layout`
  描述；
- GC 只扫描 `live-mask=1` 的 `value`/`ptr` 槽；死槽即使残留合法堆指针也跳过，
  不产生 retention；不再需要 prologue 初始化整个 value/ptr 区；
- 不采用帧内 layout 指针的折中方案（C）；直接按 B 路线执行，与 Chez 的
  精确栈扫描一致。
- **最终存储/查找已冻结**（v1 垂直片实现）：`frame-layout`/`live-map`/`code-desc`
  都以确定性 rodata 字表发射；`live-map` 同时携带 frame-layout 指针与
  frame-size；返回地址/恢复点到 live-map 的映射由只读 `scheme-code-map`
  表做精确地址匹配（v1 线性查找，后续可改二分）。s-exp 形状、二进制字段偏移
  和标签规则见 `scheme-core-ir.md §4–§5`。

### 0.2 chibi-scheme 参考：连续栈、栈复制与 dynamic-wind

`refs/chibi-scheme` 不是最终的 GC/栈形态，但它给出了一个更小的参照实现，适合
用来校验我们的控制语义和早期 bring-up：

| 内容 | refs/chibi-scheme 位置 | 本项目的用法 |
|---|---|---|
| 堆上连续栈对象（`SEXP_STACK`：`length/top/data`） | `include/chibi/sexp.h`、`sexp.c` 类型表、`eval.c` | 参考把栈块作为 GC 可搬移/复制数据；v1 采用 prompt 帧边界到 top-end 的有界帧切片 stack-block |
| 栈增长/拷贝 | `vm.c` `sexp_grow_stack` | 仅参考；v1 固定栈溢出停机，不做增长 |
| 栈切片保存/恢复 | `vm.c` `sexp_save_stack` / `sexp_restore_stack` | v1 采用有界帧切片（prompt 所属完整帧到 top-end）+ off/top-off/resume 点；作为 delimited capture/abort/resume 语义 oracle |
| `call/cc`/`%call/cc` 与 `RESUMECC` | `vm.c` `SEXP_OP_CALLCC` / `SEXP_OP_RESUMECC`；`lib/init-7.scm` | 参考“保存栈切片 + 恢复切片 + 跳回控制点”的朴素映射；不照搬无界 call/cc 为原语 |
| `dynamic-wind` 点链 | `lib/init-7.scm` `%make-point`/`%dk`/`travel-to-point!` | 参考 prelude 的 winder 链（depth/in/out/parent）及其在 continuation 跳转时的 travel 算法 |
| 异常 `with-exception-handler`/`protect` | `lib/init-7.scm` | 参考用 dynamic-wind/continuation 构造异常的写法；v1 可先做 trap |
| 栈/continuation 是普通 GC 对象 | `gc.c`、`sexp.c` 类型表 | 参考“GC 把栈切片/continuation 当对象扫描/复制”的整合方式；GC 算法不照搬（chibi 是 mark-sweep） |

采用与不采用：

- **采用**：chibi 的栈复制语义模型（v1 capture = 复制 prompt 帧边界到 top-end
  的有界帧切片，resume = 复制回固定栈同偏移区，multi-shot 每次复制）、dynamic-wind 点链/travel 思路、把栈与
  continuation 作为 GC 可扫描对象的简单性。
- **不采用/后续演进**：v1 不做 Chez 多段栈段切片优化（留待后续版本）；GC 不用
  chibi 的 mark-sweep，仍按 `scheme-gc.md` 的 semispace copying；chibi 的 C 端
  VM/字节码/镜像也不进入本项目。
- chibi **没有内建 delimited continuation 原语**；它只提供 `call/cc` 原语和
  Scheme 层的 dynamic-wind/异常。我们的基础原语仍是 `prompt/abort/capture/
  resume`，chibi 只作为朴素栈复制实现和 prelude 写法的参考。

---

## 1. 数据结构

### 1.1 world context

v1 的 `world-context` 已冻结在 `scheme-v1.md §3.1` / `scheme-rt-boundary.md §3.1`：
独立 `world-context` 段中的 192B raw 固定偏移表，保存两世界的固定寄存器现场、
`scheme-live-map`、`scheme-resume`（退役槽位复用为 snapshot arena base）、`rt-desc`、`rt-rv`、GC/元数据指针等。
旧稿中的 `stack-link/stack-size/prompt-chain/winders/marks/root-table/gc-root`
不进入 v1 `world-context`：
- prompt/winders/marks 链在 v1 是模块 control globals（进入 global-roots）；
- snapshot stack-block 句柄由 continuation 对象持有，不靠 context 的 stack-link；
- GC 元数据指针 `code-map/global-roots/underflow-entry/runtime-state` 在
  context 尾部（+136..+160）；
- compiler-managed `boundary-call` 使用每个调用点在 scheme caller frame 中的
  64B raw `boundary-state` 保存 live-map/ctx/saved 状态，并把 state 地址作为 rt
  边界入口隐藏尾参数；不向 context 写 per-call live-map/scheme 状态；不使用
  `boundary-args` mailbox；`scheme-resume/rt-rv/rt-desc/argc` 等偏移保留兼容但
  不再是正常边界协议。

### 1.2 段

```text
stack section:
  +0   link        ; 段链（v1 固定单栈通常 0；保留兼容）
  +8   owner       ; 冻结 snapshot 指向 continuation/owner（GC 字段）
  +16  limit       ; 段总大小（raw）
  +24  used        ; 冻结时活跃字节数（raw）
  +32  flags       ; bottom(1)/frozen(2) 等
  +40  ur.ret-addr ; underflow 记录（保留扩展）
  +48  ur.parent-sfp
  +56  reserved
  +64  第一个帧
```

固定活动栈位于 `scheme-stack-arena` section 的 A/B 两个固定大小栈块中
（当前每块 128 KiB），GC 按 Chez `copy_stack` 模型将有效帧区整块复制到另一块，
帧内 seg-relative 偏移保持有效，ctx/boundary-state/prompt 的栈基址随搬移更新；
snapshot stack-block 从固定 `scheme-snapshot-arena` 分配（优先复 GC free-list），
内容 immutable、GC 不搬移块而只原地扫描并 mark/sweep 回收；恢复时把
`[off, used)` 帧切片复制回活动栈
`link/owner` 和帧区。

### 1.3 帧

```text
高地址
┌───────────────────────────┐
│ value 槽                  │ live-map 选中的活槽按 tag 检查扫描
├───────────────────────────┤
│ raw 槽                    │ 永不扫描
├───────────────────────────┤
│ ptr 槽（可选）            │ live-map 选中的活槽无条件扫描
├───────────────────────────┤
│ SFP[1] 父帧段内偏移       │ raw
│ SFP[0] 返回地址           │ raw, code；指向 return-point live-map
└───────────────────────────┘ ← SFP
低地址
```

- 采用 Chez `SFP` 低地址 + `SFP[0]` 返回地址的帧形态；
- 帧头固定 2 字（16B）：`SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；
  **帧内无 layout 指针**；`SFP[1] == 0` 表示本段最老帧；
- 槽 kind/frame-size/params 由代码侧 `frame-layout` 描述；每个
  safepoint/return point 有代码侧 `live-map`（精确 lived 槽位图）；
- 帧内引用是段内偏移（`SFP[1]`），活动栈整体搬移与帧切片复制都无需重定位帧内引用；
- `frame-layout.align`/`size` 按 `scheme-abi.md` 生成，帧头 16B。

---

## 2. 调用/返回

### 2.1 调用（复用 Chez caller 建帧思路）

```text
caller 求值实参到自己的 temp 槽
栈检查：sfp + self-size + callee-size <= slim
new = sfp + self-size
new[0] = 返回地址（caller 中调用点 label；指向 return-point live-map）
new[1] = sfp - seg
参数槽 ← 从 caller temp 槽按 callee frame-layout.params 复制
sfp = new; jmp callee-entry
```

### 2.2 返回

```text
r = mem[sfp + 0]
p = mem[sfp + 8]
sfp = seg + p
jr r
```

- 返回地址在 `SFP[0]`，caller 不恢复寄存器；v1 固定单栈正常路径不会出现
  跨段返回（`ur/underflow` 字段保留未来扩展）；
- 没有 callee-save scratch；跨调用活值由 caller 按 liveness 放在 home 槽。

### 2.3 尾调用

- 原地覆盖当前帧参数槽/内容；`SFP[0]` 返回地址与 `SFP[1]` 父帧偏移不变；
- 目标帧 size 大于当前帧或参数重叠非平凡时按 ABI fallback；
- v1 可先 fallback 普通 call+return，ABI 语义不变。

---

## 3. 固定栈、溢出停机与有界帧切片快照

### 3.1 固定活动栈与溢出

```text
scheme-stack section:
  +0   64B segment header（link/limit/flags 等，格式兼容）
  +64  frame area
  ...  固定大小（默认 64 KiB）
```

- `seg = stack-base`，`slim = stack-base + size`；
- 初始 top-level frame 在 `seg+64`：`SFP[0]=halt/trap`、`SFP[1]=0`；
- 栈检查失败进入 `stack-fault`：打印 `STACK OVERFLOW\n` 并停机；
- v1 **不分配新栈段、不 split 旧段、不实现跨段 underflow**；`link/ur.*/used`
  字段仅保留格式兼容与后续多段栈扩展。

### 3.2 有界帧切片快照 stack-block

continuation 捕获时在 `scheme-snapshot-arena` 分配 snapshot stack-block（immobile）：

```text
snapshot segment:
  +0   link = 0
  +8   owner = continuation value pointer（GC 字段）
  +16  limit = 分配的段大小（align16）
  +24  used = [seg, top-end) 的总字节数（含 64B 头）
  +32  flags = bottom(1) | frozen(2) = 3
  +40  ur.ret-addr = 0
  +48  ur.parent-sfp = 0
  +56  reserved = 0
  +64  复制的帧区：[active-stack+64, top-end)
```

捕获算法（在 safepoint 点）：
1. 当前顶层帧处于 safepoint/live-map 点；由当前 `live-map` 的 `frame-size`
   得到 `top-end = sfp + frame_size`；
2. 需要字节数 `total = top-end - seg`（含 64B 头，16B 对齐向上取整）；
3. `off=prompt.sfp-off`，优先从 GC 回收的 snapshot free-list 取 first-fit block
   （剩余 ≥64B 时切分回挂），否则从 arena `ap` bump；都不足 →
   `SNAPSHOT OVERFLOW` 停机；
4. 写 snapshot header（`owner=cont, limit, used=top-end, flags=3`）；
5. 把活动栈 `[seg+off, seg+top-end)` 的完整帧切片复制到 `snapshot+off`
   同偏移区，不重定位帧内偏移；
6. continuation 写入 `stack=snapshot`、`off=off`、`top-off=sfp-seg`、
   `resume-addr=resume-label` 等；
7. snapshot 内容 immutable，位于 immobile arena；GC 标记并扫描 live snapshot
   （更新 owner 与 live 槽堆指针），Cheney 扫描后 sweep `[base, ap)` 把不可达
   block 清 owner 并挂回 free-list；真正耗尽（free-list+bump 均无可用）才停机。

v1 限制：snapshot arena 已支持不可达块回收（mark/sweep + free-list）；池化/压缩/
weak 处理仍待后续。

### 3.3 恢复与有界 continuation

- `resume-addr` 是编译器在捕获点发射的 resume label；它同时是
  safepoint/return-point 点，带精确 live-map；`rv` 携带重新交付的值；
- **non-composable / escape / 直接恢复**：把 `[snapshot+64, snapshot+used)`
  原样复制回固定活动栈 `[seg+64, seg+used)`，恢复 `sfp=seg+top-off`，恢复
  prompt 链/winders/marks，`rv=arg`，按 `resume-addr` 对应 live-map 跳转；
  multi-shot 每次重复复制；
- **composable 应用**：先用同一有界帧切片机制保存当前调用者继续点为临时
  snapshot C（resume 点在应用调用之后），再恢复目标 continuation 的
  snapshot；目标栈执行到其 prompt 边界时，通过边界返回路径恢复到 C；
- **abort-to-prompt**：匹配 prompt 后把活跃 `sfp` 直接截断到 prompt 保存的
  边界帧偏移（固定单栈下低地址帧保持有效，无需复制），恢复该 prompt 的
  prompt/winder/mark 状态，运行 winder 转移并调用 handler；
- 控制语义（谁捕获/谁截断/prompt 链）以 `scheme-control.md` 为准，本文只管
  段/帧的复制与恢复机制。

### 3.4 v1 栈扫描

- **活动栈**：从 `ctx.scheme-sfp` 开始，顶层帧用 `ctx.scheme-live-map`；
  之后每帧用 `SFP[0]` 返回地址经 `scheme-code-map` 查 `live-map`；
  `SFP[1] == 0` 结束；v1 正常没有跨段 underflow，扫描器保留 underflow 检查
  作为防御/未来多段扩展；
- **有界快照切片**：continuation `+56 stack` 指向 immobile snapshot stack-block
  （GC 原地扫描并更新 owner/live 槽堆指针，不搬移块），顶层帧位置
  `stack + top-off`，顶层 live-map 由 `resume-addr` 查 code-map；沿 `SFP[1]`
  扫描到 `stack + off` 的 prompt 所属完整帧为止；
- 两者都只扫描 live-mask=1 的 value/ptr 槽；raw/死槽跳过；header
  `+0 link`、`+8 owner` 作为 GC 字段扫描（owner 随 continuation 移动更新）；
- compiler-managed `boundary-call` 把当前 return-point live-map 写入该调用点的
  `boundary-state+0`（may-gc? 才有），并作为 rt 入口隐藏尾参数；不再写全局
  `ctx.scheme-live-map`；rt 帧是 no-scan，不进入 scheme 栈扫描；
- boot 初始化 64B `scheme-runtime-state`（heap from/to、snapshot arena ap/lim/free-list、gc-alloc）和
  ctx 尾部元数据指针（code-map/underflow/global-roots/runtime-state）；rt may-gc
  helper 读取 hidden `boundary-state` 的 live-map/ctx/saved sfp 后调用
  `runtime/scheme/gc.rt`，把 GC 更新的 heap ap/lim 写回 `boundary-state+40/+48`；
- 当前 per-process context 指针常驻固定角色 `x22 ctx`；boot 初始化，boundary
  调用把它存入 `boundary-state+8` 并在返回恢复，多进程切换按进程保存/恢复 x22；
- alloc slow path 与显式 may-gc 边界调用共用 `scheme.gc/gc-collect-boundary`；
  每个含 alloc 的 scheme 函数 frame 带一个 raw `alloc-boundary-state` 槽（顺序
  慢路径复用）；旧的生成 asm `scheme-gc`、旧 heap from/to 变量和
  `scheme-current-live-map` 变量已删除。

---

## 4. continuation/快照对象与 GC 接缝

### 4.1 continuation 记录

v1 冻结布局（type=9, size=96，`scheme-control.md §4.2`）：

```text
+0   header (size = 96, type = 9)
+8   tag value
+16  prompt-boundary value
+24  winders value
+32  marks value
+40  mark-splice value
+48  kind raw            ; 0 composable / 1 non-composable / 2 escape
+56  stack raw           ; 有界 snapshot stack-block 指针（immobile arena；GC sweep 可回收）
+64  off raw             ; 切片下边界：prompt 所属帧基址偏移
+72  top-off raw         ; 捕获顶层帧在段/快照内偏移
+80  resume-addr raw     ; 捕获/resume 代码 label（code-map -> live-map）
+88  flags raw           ; one-shot/multi-shot 等
```

- continuation 前 5 个字段是连续 value 窗口 `+8..+40`，由普通字段扫描；
- `stack` 是 immobile snapshot arena 内的 block 句柄，GC 不搬移块，只在扫描
  continuation 时置 live bit、更新 `owner` 与帧槽堆指针，并 sweep 回收不可达块；
  GC 从 `stack+top-off` 用 `resume-addr` 对应 live-map 扫描到 `stack+off` 的
  prompt 完整帧为止；
- continuation 对象本身可在 scheme heap 上移动；snapshot stack-block 位于固定 arena；
- `winders`/`marks`/内部 prompt 链是 GC 字段；`kind/stack/off/top-off/resume-addr/flags`
  是 raw/专门处理的栈块指针；
- prompt/winder/mark 对象布局见 `scheme-control.md §4.1/§4.3`；
  活跃链在 v1 通过模块 control globals 进入 `scheme-global-roots`。

### 4.2 GC 栈扫描与复制

参考 `refs/chez/s/mkgc.ss` `trace-stack` 和 `refs/chez/c/gc.c` `copy_stack`：

```text
scan_active_stack(ctx):
  从 ctx.scheme-sfp 开始，顶层用 ctx.scheme-live-map
  对每帧：
    从 SFP[0] 返回地址（或顶层 safepoint）查 live-map
    从 live-map/frame-layout 得到 frame-size 与槽 kind
    只扫 live-mask=1 的槽：
      ptr 槽无条件追踪/转发
      value 槽按 tag 判定，只追踪合法 managed heap 指针
    沿 SFP[1] 父帧偏移继续，到 0 结束

scan_snapshot(cont):
  stack = cont.stack；top-frame = stack + cont.top-off
  top-live-map = code-map 按 cont.resume-addr 精确匹配
  沿 SFP[1] 扫描到 stack-off 的 prompt 所属完整帧为止，不追 slice 外父帧
  snapshot 块位于 immobile arena，由 GC 就地扫描并按 mark/sweep 回收
```

- snapshot stack-block 位于 immobile arena、不搬移；GC 只更新
  continuation 移动后的 `stack` 若 continuation 本身移动以及字段/槽中的堆指针；
- GC 扫描不保守猜测返回地址范围：必须精确匹配 `scheme-code-map` 条目，缺失即
  trap；
- GC 入口从 `world-context` 读取 scheme 栈/heap/元数据状态，不依赖 rt 的
  `x25/x26` 语义。

---

## 5. 初始化与运行时入口

> 第一版 init/entry/边界协议冻结在 `scheme-v1.md §2–§3` 与
> `scheme-rt-boundary.md §4/§7`。

- 两个世界分别编译后由组合器合并独立 section；rt `__init` 调用
  `rt_world_init(ctx, init-desc)` 与 `scheme_world_init(ctx, init-desc)`，
  再由 entry dispatch 选择 rt/scheme entry；
- `scheme_world_init` 用 rt 写：初始化固定 scheme 栈 header/fake frame、
  semispace from/to、snapshot arena ap/lim、context scheme 字段与 GC 元数据
  指针；不构造 tagged scheme 对象；
- 常量图/module 初始化由编译器生成的 scheme `__scheme-start` 在 scheme world
  执行，然后进入用户 entry；
- runtime helper（GC、alloc slow path、snapshot 分配、mem/IO/trap）用 rt 实现；
  跨世界调用按 `scheme-v1.md §3.5` 由 scheme 编译器生成 `boundary-call`：按 rt
  frame-layout 在固定 `rt-stack+64` 直建 rt 帧并写参数槽，经 `world-context`
  保存/恢复两世界 `x23..x27`，rt 返回到 scheme 调用点 ret-label；无固定参数区/
  运行期 trampoline；
- GC 入口从 context 读取 scheme 栈/堆现场与元数据指针，不假设 rt 的
  `x25/x26` 是 scheme 的 `ap/lim`；
- 固定栈/堆/snapshot arena 耗尽及 fatal trap 走统一诊断 helper：打印固定
  ASCII 信息后停机。

---

## 6. 与 Chez 的对照表

| 机制 | refs/chez 位置 | 本项目 v1 |
|---|---|---|
| SFP 低地址、SFP[0] 返回地址、2 字帧头 | `IMPLEMENTATION.md`；`s/cpnanopass.ss` | 采用，帧头压缩为 2 字（返回地址 + 父帧偏移），无 layout 指针 |
| caller 建帧、跳转调用/返回 | `IMPLEMENTATION.md`；`s/cpnanopass.ss` | 采用，与 `scheme-abi.md` 一致 |
| 固定单栈/overflow 停机 | `c/schsig.c` `S_overflow`/`split` | v1 固定栈，溢出打印停机；split/多段 underflow 后续再引入 |
| continuation reify/restore | `s/cpnanopass.ss` `reify-cc-help`/`nuate-help`；`s/cmacros.ss` | v1 有界帧切片 snapshot stack-block + off/top-off/resume 点，恢复零重定位纯复制；snapshot 位于 immobile arena，GC sweep/free-list 回收；基础原语仍为有界 prompt/abort |
| one-shot/multi-shot | `s/cmacros.ss` shot flags；`nuate-help` | 默认 multi-shot/re-entrant 从只读 snapshot 复制帧切片，one-shot 后续优化 |
| 栈 GC 扫描 | `s/mkgc.ss` `trace-stack`；`c/gc.c` | 固定活动栈与有界帧切片 snapshot 按 per-safepoint/return-point `live-map` + `frame-layout` 扫描；活动 A/B 栈块可整体搬移，snapshot 在 immobile arena 内扫描并 mark/sweep 回收 |
| 运行时上下文 | `IMPLEMENTATION.md` TC；`c/types.h` | `world-context` 独立段 192B（`scheme-v1.md §3.1`），控制链走 globals，单线程 |
| 动态状态/winders/marks | continuation `winders/attachments` 字段；Racket `control.ss` | 已实现 control globals/对象字段、marks 查找/恢复与 winder post/pre 转移；更多动态状态操作后续扩展 |
| prompt tag/composable/non-composable/escape 语义 | `refs/racket/.../control.ss`、`src/cs/demo/control.ss` | 语言控制语义主参考；v1 用有界帧切片 + 调用者快照组合实现 |
| C 栈/FFI/longjmp | `IMPLEMENTATION.md`；`c/schsig.c` | 不进入 scheme ABI；未来独立 adapter |
| 分代 GC/dirty card | `c/gc.c`；`s/mkgc.ss` | v1 不做；见 `scheme-gc.md` |
| 简单连续栈 + 栈复制 capture/resume | `refs/chibi-scheme/vm.c` | **v1 的实际语义模型参考**：prompt 帧边界到 top-end 的帧切片 + 复制恢复（不采用其 mark-sweep/C VM）；Chez copy_stack 用于活动栈块搬移 |
| dynamic-wind 点链/travel、异常 prelude | `refs/chibi-scheme/lib/init-7.scm` | 参考 prelude 写法 |

---

## 7. 不变量（运行时）

| ID | 不变量 |
|---|---|
| SC-R1 | 每个世界一条固定单栈；scheme 活动栈 A/B 可搬移栈块（帧可随块搬移）；不使用机器 `sp`/`ra`/`call`/`ret` 做 scheme 调用/返回；溢出打印 `STACK OVERFLOW` 并停机 |
| SC-R2 | `SFP` 指向帧低地址；帧头固定 2 字：`SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；帧内无 layout 指针；帧 size/align、槽 kind 来自代码侧 `frame-layout` |
| SC-R3 | caller 栈检查、建帧、复制实参；建帧区间内无 safepoint/分配；callee 按 `SFP[0]/SFP[1]/seg` 返回 |
| SC-R4 | v1 不做多段栈 split/overflow 扩容/跨段 underflow；段头与 underflow 入口字段保留格式兼容，未来扩展不改变基础 ABI |
| SC-R5 | 段/GC 扫描遵循 `scheme-v1.md` 与 `scheme-gc.md`：每个 safepoint/return point 有精确 `live-map`，只扫 live-mask=1 的 value/ptr 槽，死槽/raw 跳过；不扫描 rt 栈/帧 |
| SC-R6 | continuation 用 prompt 帧边界到 top-end 的帧切片 snapshot stack-block + off/top-off + `resume-addr` 表示；snapshot 只读、位于 immobile arena，GC 扫描并 sweep/free-list 回收；帧内引用为相对偏移/代码地址，恢复零重定位 |
| SC-R7 | continuation capture/resume 复制 prompt 帧边界到 top-end 的帧切片；multi-shot/re-entrant 复用只读 snapshot，每次恢复复制；composable 组合先保存调用者切片快照再恢复目标快照；abort 截断 `sfp` 到 prompt 边界 |
| SC-R8 | GC/运行时 helper 用 rt 实现；跨世界由 compiler-managed `boundary-call` 按 rt frame-layout 直建帧，每个调用点在 scheme caller frame 的 raw `boundary-state` 中保存 live-map/ctx/saved 状态并经隐藏尾参数传给 rt；`world-context` 只作 per-process 上下文；无 mailbox/运行期 trampoline，rt 不长期持有 scheme 指针 |
| SC-R9 | 段/GC/continuation 的元数据为确定性可打印数据；所有布局/type 码/恢复顺序确定；snapshot arena 耗尽打印 `SNAPSHOT OVERFLOW` 停机 |
