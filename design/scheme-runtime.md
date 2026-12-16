# scheme 运行时：基于 Chez 的分段栈、堆与 GC 接缝

> 状态：设计稿 + v1 垂直片已实现部分（不移动栈段 arena、2 字帧头、
> overflow/underflow、代码侧 live-map/code-map 结构、scheme boot、
> 双 semispace 精确 GC、closure/box 分配与移动更新、prompt/winder/mark/
> continuation 对象布局与冻结段扫描接缝）。完整 abort/capture/resume 语义和
> world-context trampoline 尚未实现。本文描述 scheme world 的运行时结构，主要借鉴
> `refs/chez` 的堆分配分段栈与 continuation 机制，并以 `refs/chibi-scheme`
> 作为简单连续栈/栈复制/GC 集成/dynamic-wind 的辅助参考；控制语义以
> `scheme-control.md` 的 Racket 风格 prompt/composable/`call/cc`/marks/winders
> 模型为准，ABI 以 `scheme-abi.md` 为准，GC 算法以 `scheme-gc.md` 为准。
> 本文只固定运行时结构/不变量，不重复 GC 算法细节。

---

## 0. 借鉴范围

采用 Chez 的核心运行时形状：

1. **机器栈不使用**：scheme 调用/返回不依赖机器 `sp`/`ra`/`call`/`ret`；
   `sp`/`ra` 只留给平台入口、rt 世界或未来独立 C adapter；
2. **堆分配分段栈**：scheme 栈是堆上的段链，段内从低地址向高地址生长；
   `SFP` 指向当前帧最低地址；
3. **帧头与返回地址**：`SFP[0]` 是返回地址；调用是 caller 推进 `SFP` 后跳转，
   返回是 callee 按返回地址跳回；
4. **溢出/下溢**：栈段写满时切分旧段并把活跃部分复制到新段；跨段返回经过
   underflow 入口；continuation 调用复用同一套切分/复制/恢复机制；
5. **continuation 记录**：保存冻结段链、活跃长度、恢复地址和动态状态；
6. **GC 栈扫描**：栈段是堆对象，GC 沿段链按帧元数据扫描活指针，复制式 GC
   对栈段做整体/前缀复制；
7. **运行时状态集中**：对应 Chez 的 TC（thread context）保存段链、stack-link、
   prompt 链、winders/attachments、allocation 状态等；本项目按 scheme world
   context 组织，不引入线程。

不照搬：C 栈/FFI/`setjmp/longjmp`、Chez 的 C 参数寄存器约定、分代 GC、
并发/线程。Chez 的 `rp-header` 精确 live-mask 思路**采用**（见 §0.1、§4）。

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
| 堆上连续栈对象（`SEXP_STACK`：`length/top/data`） | `include/chibi/sexp.h`、`sexp.c` 类型表、`eval.c` | 作为早期/调试用简化栈形态参考；最终采用 Chez 分段栈 |
| 栈增长/拷贝 | `vm.c` `sexp_grow_stack` | 仅参考；最终用 Chez `S_overflow`/split 分段方案 |
| 栈切片保存/恢复 | `vm.c` `sexp_save_stack` / `sexp_restore_stack` | 作为 delimited capture/abort/resume 的语义 oracle 和朴素实现参考（复制 prompt 到当前点的切片） |
| `call/cc`/`%call/cc` 与 `RESUMECC` | `vm.c` `SEXP_OP_CALLCC` / `SEXP_OP_RESUMECC`；`lib/init-7.scm` | 参考“保存栈切片 + 恢复切片 + 跳回控制点”的朴素映射；不照搬无界 call/cc 为原语 |
| `dynamic-wind` 点链 | `lib/init-7.scm` `%make-point`/`%dk`/`travel-to-point!` | 参考 prelude 的 winder 链（depth/in/out/parent）及其在 continuation 跳转时的 travel 算法 |
| 异常 `with-exception-handler`/`protect` | `lib/init-7.scm` | 参考用 dynamic-wind/continuation 构造异常的写法；v1 可先做 trap |
| 栈/continuation 是普通 GC 对象 | `gc.c`、`sexp.c` 类型表 | 参考“GC 把栈切片/continuation 当对象扫描/复制”的整合方式；GC 算法不照搬（chibi 是 mark-sweep） |

采用与不采用：

- **采用**：chibi 的栈复制语义模型（capture = 保存栈切片，resume = 复制切片，
  multi-shot 每次复制）、dynamic-wind 点链/travel 思路、把栈与 continuation
  作为 GC 对象管理的简单性。
- **不采用**：最终栈形态不用连续数组整栈复制；Chez 的分段栈能只切分/冻结
  prompt 到当前点的段切片，避免大栈全量复制，并支持有界 continuation 的
  O(段切片) 捕获。GC 不用 chibi 的 mark-sweep，仍按 `scheme-gc.md` 的
  semispace copying；chibi 的 C 端 VM/字节码/镜像也不进入本项目。
- chibi **没有内建 delimited continuation 原语**；它只提供 `call/cc` 原语和
  Scheme 层的 dynamic-wind/异常。我们的基础原语仍是 `prompt/abort/capture/
  resume`，chibi 只作为朴素栈复制实现和 prelude 写法的参考。

---

## 1. 数据结构

### 1.1 world context（对应 Chez TC 的最小集合）

```scheme
(scheme-world-context
  (seg ptr)          ; 当前活跃段基址
  (slim ptr)         ; 当前段上限
  (sfp ptr)          ; 当前帧
  (ap ptr)           ; GC 分配指针
  (lim ptr)          ; GC 分配上限
  (stack-link ptr)   ; 冻结段链/continuation 链头（类似 Chez stack-link）
  (stack-size raw)   ; 当前段大小
  (prompt-chain ptr) ; prompt 记录链
  (winders ptr)      ; dynamic-wind winder 链
  (marks ptr)        ; continuation marks 链
  (root-table ptr)   ; 显式 roots/handles
  (gc-root ptr))     ; GC 当前根/ forwarding 状态
```

- 固定寄存器视图：`x27 sfp`、`x24 slim`、`x23 seg`、`x25 lim`、`x26 ap`；
  `x25/x26` 在 rt 世界是 stack arena，在 scheme 世界是 GC 分配区，切换规则见
  `scheme-overall.md §2`；
- `world context` 是跨 scheme→rt 边界/GC 入口保存和恢复的 raw 数据；rt 不解释
  tagged scheme 值，只按 raw 地址/布局读写。

### 1.2 段

```text
seg+0   link        ; 父段/下一段（GC 字段，段链）
seg+8   owner       ; 冻结时指向 continuation/owner（GC 字段），否则 0
seg+16  limit       ; 段总大小（raw）
seg+24  used        ; 冻结时活跃字节数（raw）
seg+32  flags       ; bottom/frozen 等（raw）
seg+40  ur.ret-addr ; underflow 记录：返回地址（raw code）
seg+48  ur.parent-sfp ; underflow 记录：父帧段内偏移（raw）
seg+56  reserved
seg+64  第一个帧
```

与 `scheme-abi.md §5.1`、`scheme-gc.md §6.5` 一致；段是 immobile scheme 容器，
GC 不搬移，但按段类型扫描 `link/owner` 和帧区。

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
  **帧内无 layout 指针**；
- 槽 kind/frame-size/params 由代码侧 `frame-layout` 描述；每个
  safepoint/return point 有代码侧 `live-map`（精确 lived 槽位图）；
- 帧间引用是段内偏移（`SFP[1]`），所以整段复制/冻结无需重定位帧内引用；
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

- 返回地址在 `SFP[0]`，caller 不恢复寄存器；`p == 0` 表示跨段返回，进入
  underflow 入口；
- 没有 callee-save scratch；跨调用活值由 caller 按 liveness 放在 home 槽。

### 2.3 尾调用

- 原地覆盖当前帧参数槽/内容；`SFP[0]` 返回地址与 `SFP[1]` 父帧偏移不变；
- 目标帧 size 大于当前帧或参数重叠非平凡时按 ABI fallback；
- 跨段溢出/underflow 与普通调用共享段协议。

---

## 3. 栈溢出/underflow（借鉴 Chez `S_overflow`/`split`）

Chez 在 `refs/chez/c/schsig.c` 中把接近段末的旧栈切分成 continuation，再分配
新段复制上方活跃部分；`underflow` 入口在跨段返回时恢复父段。本项目采用相同
结构，但把切分点/边界限定到我们的 `frame-layout`、`live-map` 和 prompt 协议：

### 3.1 溢出

1. 栈检查失败时进入 runtime `stack-overflow` helper（rt 实现，遵循世界切换）；
2. 若旧段仍有空间可切分，按帧边界切出下方已完成/冻结部分，生成 continuation
   记录存入 `stack-link`（类似 Chez `S_overflow` 写 `*split_point = dounderflow`）；
3. 分配新段 `S'`（大小 ≥ `64 + 活跃部分 + 目标帧`，来自段 arena/GC）；
4. 写段头：`link` 指向旧段/链，`limit`、`used`、`ur.ret-addr`、`ur.parent-sfp`；
5. 建立新段首帧：`SFP[0] = underflow_entry`、`SFP[1] = 0`；把活跃帧复制到
   新段，按各自 return-point `live-map` 恢复活槽视图；
6. 更新 `seg/slim/sfp`，继续执行。

### 3.2 underflow

当 `SFP[1] == 0` 且返回地址是 `underflow_entry` 时，从段头恢复父段：

```text
h = seg; p = h[48]; r = h[40]; n = h[0]
seg = n; slim = n + n.limit; sfp = n + p
jr r
```

`link == 0` 表示到达栈底，进入退出/错误路径。

### 3.3 与有界 continuation 的关系

- `abort-to-prompt` 捕获的切片如果跨多个段，按 Chez continuation 的段链模型
  冻结/复制；如果 prompt 边界在某段中间，按帧边界分裂该段（类似 `split`），
  只冻结 prompt 边界以上的部分；
- 恢复 `k` 时参考 Chez `nuate-help`：把冻结段链复制回活跃段链，更新段 `link`，
  设置 `seg/slim/sfp`，按 `resume-addr/offset` 对应的 `live-map` 跳转到捕获点；
- 控制语义（谁捕获/谁截断/prompt 链）以 `scheme-control.md` 为准，本文只管
  段/帧的复制和恢复机制。

---

## 4. continuation/段对象与 GC 接缝

### 4.1 continuation 记录

参考 Chez continuation 结构（`refs/chez/s/cmacros.ss` 的
`continuation-stack/length/clength/link/return-address/winders/attachments`），
我们的有界 continuation 形状：

```scheme
(continuation
  (header ...)
  (kind raw)             ; composable | non-composable | escape
  (tag value)            ; 目标 prompt tag（GC 字段）
  (prompt-boundary ...)  ; 目标 prompt 边界/内部 prompt 链（GC 字段）
  (stack ptr)            ; 冻结段链/顶部段（GC 字段，段 immobile）
  (length raw)           ; 段/切片长度（raw）
  (clength raw)          ; 活跃使用长度（raw）
  (link ptr)             ; 父段/链（GC 字段）
  (return-address raw)   ; 恢复代码地址/链接期常量（对应代码侧 live-map）
  (top-off raw)          ; 段内捕获点偏移
  (winders value)        ; dynamic-wind winder 链
  (marks value)          ; continuation marks 链
  (mark-splice value)    ; composable 组合时的 marks 拼接
  (flags raw))           ; one-shot/multi-shot 等
```

- 段 immobile，GC 不移动段地址；帧内 `ptr/value` 槽中的堆指针由 GC 更新；
- continuation 的 `tag`/`prompt-boundary`/`winders`/`marks`/`mark-splice`/
  内部 prompt 是 GC 字段；`kind/length/clength/return-address/top-off/flags`
  是 raw；
- 正确性依赖 `scheme-control.md` 的捕获切片定义；GC 只按对象类型扫描，不解释
  控制语义。

### 4.2 GC 栈扫描与复制

参考 `refs/chez/s/mkgc.ss` `trace-stack` 和 `refs/chez/c/gc.c` `copy_stack`：

```text
scan_segment(seg):
  scan GC 字段 link/owner
  从 seg+64 到冻结 used 或活跃 sfp+当前帧大小
  对每帧：
    从 SFP[0] 返回地址 / 当前 safepoint / continuation resume 点找到 live-map
    从 live-map/frame-layout 得到 frame-size 与槽 kind
    只扫 live-mask=1 的槽：
      ptr 槽无条件追踪/转发
      value 槽按 tag 判定，只追踪合法 managed heap 指针
      raw 槽/死槽跳过
    按 frame-size 前进到下一帧
```

- 活跃段用 `sfp` 定位扫描上界；冻结段用 `used`；continuation 引用的段链按其
  `length/clength` 和内部 prompt 链扫描；
- 复制式 GC 复制段时只复制活跃前缀（Chez `copy_stack` 的 `clength` 思路），
  保留 `used`/头部语义；段 immobile 时 GC 原地扫字段并更新槽内堆指针；
- 段栈扫描不扫描机器 `sp`；rt 段链/world 不进入 scheme 段扫描，GC 不需要靠
  `SFP[1]` 区分 rt/scheme 帧（scheme 帧的 `SFP[1]` 是父帧偏移，不是标记）。

---

## 5. 运行时入口与 rt 世界

> 跨世界 raw ABI、world-context、trampoline 与 runtime entry 目录已单独冻结在
> `scheme-rt-boundary.md`；当前内联 asm GC/segment helper 是该文档 RB2/RB3 的
> 迁移对象。

- runtime helper（`stack-overflow`、GC、段分配、allocator 慢路径、syscall 封装）
  用 rt 实现；进入 rt 前按 `scheme-overall.md §2` 保存/恢复 world context；
- GC 入口不假设 rt 的 `x25/x26` 是 scheme 的 `ap/lim`：由边界把 scheme context
  的 raw 地址传入，GC 扫描/更新后返回新的 context 状态，再恢复到 scheme 世界；
- scheme lower 负责构造 tagged scheme 对象（`alloc` + 对象头/字段 store）；
  rt 运行时只把 scheme 对象当 raw 内存/对象头扫描，不构造 scheme 对象；
- boot 建立 root prompt、初始 scheme 段、`ap/lim` semispace、globals/root table
  和常量图；具体 boot 序列在实现阶段确定。

---

## 6. 与 Chez 的对照表

| 机制 | refs/chez 位置 | 本项目 |
|---|---|---|
| 堆上分段栈、SFP 低地址、SFP[0] 返回地址 | `IMPLEMENTATION.md`；`s/cpnanopass.ss` | 采用，帧头压缩为 2 字（返回地址 + 父帧偏移），无 layout 指针 |
| caller 建帧、跳转调用/返回 | `IMPLEMENTATION.md`；`s/cpnanopass.ss` | 采用，与 `scheme-abi.md` 一致 |
| 栈检查/overflow/split/underflow | `c/schsig.c` `S_overflow`、`split`、`S_split_and_resize` | 采用，切分边界按 return-point frame-size/prompt |
| continuation reify/restore | `s/cpnanopass.ss` `reify-cc-help`/`nuate-help`；`s/cmacros.ss` continuation | 采用段链/长度/恢复地址；基础原语改为有界 prompt/abort |
| one-shot/multi-shot | `s/cmacros.ss` shot flags；`nuate-help` | 默认 multi-shot 复制，one-shot 作为优化 |
| 栈段 GC 扫描/复制 | `s/mkgc.ss` `trace-stack`；`c/gc.c` `copy_stack` | 采用栈段遍历/活跃前缀复制；扫描用 per-safepoint/return-point `live-map` + 代码侧 `frame-layout` |
| 运行时上下文 | `IMPLEMENTATION.md` TC；`c/types.h` | 采用最小 scheme-world-context，单线程无 TC 线程结构 |
| 动态状态/winders/marks | continuation `winders/attachments` 字段；Racket `control.ss` `metacontinuation-frame` | 采用字段与语义，后续实现 dynamic-wind/marks |
| prompt tag/composable/non-composable/escape 语义 | `refs/racket/racket/src/cs/rumble/control.ss`、`src/cs/demo/control.ss` | 语言控制语义主参考；运行时用段切片实现 |
| C 栈/FFI/longjmp | `IMPLEMENTATION.md`；`c/schsig.c` | 不进入 scheme ABI；未来独立 adapter |
| 分代 GC/dirty card | `c/gc.c`；`s/mkgc.ss` | v1 不做；见 `scheme-gc.md` |
| 简单连续栈 + 栈复制 capture/resume | `refs/chibi-scheme/vm.c` | 作为语义 oracle/早期 bring-up 参考；最终用 Chez 段切片 |
| dynamic-wind 点链/travel、异常 prelude | `refs/chibi-scheme/lib/init-7.scm` | 参考 prelude 写法 |

---

## 7. 不变量（运行时）

| ID | 不变量 |
|---|---|
| SC-R1 | scheme 栈是堆分配的段链；不使用机器 `sp`/`ra`/`call`/`ret` 做 scheme 调用/返回 |
| SC-R2 | `SFP` 指向帧低地址；帧头固定 2 字：`SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移；帧内无 layout 指针；帧 size/align、槽 kind 来自代码侧 `frame-layout` |
| SC-R3 | caller 栈检查、建帧、复制实参；建帧区间内无 safepoint/分配；callee 按 `SFP[0]/SFP[1]/seg` 返回 |
| SC-R4 | 栈溢出按帧边界切分/复制并在新段建立 underflow 入口；跨段返回经 underflow 恢复父段 |
| SC-R5 | 段/GC 扫描遵循 `scheme-runtime.md` 与 `scheme-gc.md`：每个 safepoint/return point 有精确 `live-map`，只扫 live-mask=1 的 value/ptr 槽，死槽/raw 跳过；不扫描 rt 段链 |
| SC-R6 | continuation 保存冻结段链、活跃长度、恢复地址/偏移、prompt 链与可选动态状态；段内引用使用偏移，避免恢复重定位 |
| SC-R7 | 有界 continuation capture/restore 复用 Chez 的段复制/underflow 机制，但捕获范围限定到匹配 prompt，multi-shot 每次复制 |
| SC-R8 | GC/运行时 helper 用 rt 实现；跨世界通过 world context 保存/恢复 `x23–x27` 状态，rt 不长期持有 scheme 指针 |
| SC-R9 | 段/GC/continuation 的元数据为确定性可打印数据；所有布局/type 码/恢复顺序确定 |
