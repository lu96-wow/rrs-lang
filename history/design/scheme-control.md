# scheme 控制：Racket 风格的有界延续与 prompt

> 状态：设计稿 + v1 有界 continuation 实现完成 + 第一版机器模型冻结见 `scheme-v1.md §4`
> （prompt 压栈/弹出/abort handler、marks 压栈/查找、dynamic-wind 正常路径与
> post/pre 转移、tag 分配、composable/non-composable/escape capture/resume、
> `call/cc`/`call/ec`、96B continuation 对象 + snapshot arena、GC 精确扫描
> prompt/winder/mark/continuation 与有界 snapshot 帧区已实现；snapshot 不可达块
> 由 GC sweep/free-list 回收；snapshot 池化/压缩、多逻辑进程调度、有匹配 prompt
> 的 trap/abort 分发仍待后续）。**v1 continuation 采用固定单栈上的有界帧切片
> 捕获 + 帧边界/offset 恢复；re-entrant multi-shot 快照只读，snapshot block 位于
> 固定 immobile snapshot arena**；旧稿中的多段冻结作为后续演进。本文是 scheme 控制语义与运行时表示的唯一入口；
> 语言语义参考 `refs/racket` 的 continuation prompt / metacontinuation / marks /
> winders 模型（`src/cs/rumble/control.ss`、`src/cs/demo/control.ss`），机器层
> 栈/段/复制机制借鉴 `refs/chez`（`refs/chez/c/schsig.c`、`s/cpnanopass.ss`），
> 简单栈复制语义与 prelude 写法参考 `refs/chibi-scheme`。
> ABI 见 `scheme-abi.md`，运行时见 `scheme-runtime.md`，GC 见 `scheme-gc.md`。

---

## 0. 结论

- **基础控制模型是 Racket 风格的有界（delimited）延续**：
  - prompt tag（`make-continuation-prompt-tag` / `default-continuation-prompt-tag`）；
  - prompt 建立：`call-with-continuation-prompt`；
  - abort：`abort-current-continuation`；
  - 有界/可组合捕获：`call-with-composable-continuation`；
  - continuation marks：`with-continuation-mark`；
  - winders：`dynamic-wind`。
- **其他延续由有界 continuation 机制构造**：
  - `call/cc` / `call-with-current-continuation`：捕获到 prompt 边界的
    non-composable continuation；
  - `call/ec` / `call-with-escape-continuation`：fresh prompt + escape
    continuation；
  - 异常、generator、engine 等由 prompt/composable/marks/winders 组合构造；
- **IR/ABI 不提供独立的无界 `callcc`/`nuate` 原语**：底层只有 prompt 帧、
  abort、delimiter capture/resume、marks/winders 操作；`call/cc` 等由 runtime/
  prelude 在同一套 metacontinuation 帧机制上实现；
- **运行时 v1 机器模型**：固定单栈、SFP 低地址/SFP[0] 返回地址、2 字帧头、
  有界 continuation = 从目标 prompt 所属栈帧边界到 top-end 的帧切片快照
  （continuation 记录 slice `off` + top-off + resume 指令点），恢复零重定位
  纯字节复制；活动栈 A/B 块按 Chez copy_stack 可整体搬移，snapshot block 位于
  immobile arena 并由 GC sweep/free-list 回收；Chez 的多段栈 split/段链切片作为后续演进；
- **精确 GC**：每帧按 `live-map` 扫描活槽（见 `scheme-gc.md`），不保留死槽。

---

## 1. 表面 API（对齐 Racket）

scheme prelude/运行时提供以下接口（名称和基本语义对齐 Racket）：

```scheme
(make-continuation-prompt-tag [name])     ; 返回唯一 tag
(default-continuation-prompt-tag)         ; 默认 prompt tag

(call-with-continuation-prompt proc [tag handler arg ...])
(abort-current-continuation tag arg ...)
(call-with-composable-continuation proc [tag])

(call/cc proc [tag])                      ; non-composable，界定于 prompt
(call-with-current-continuation proc [tag])
(call/ec proc)                            ; escape continuation
(call-with-escape-continuation proc)

(with-continuation-mark key val body ...)
(dynamic-wind pre thunk post)
```

### 1.1 `call-with-continuation-prompt`

- 在当前位置压入一个 prompt 帧，保存 `tag`、`handler`、父 prompt 链和固定栈边界
  `(stack-base, sfp-off)` 以及 handler 分发 resume label；
- 以给定参数调用 `proc`；
- `proc` 正常返回：弹出 prompt，返回结果；
- 若内部发生 `abort-current-continuation` 且匹配本 prompt：
  - 从活跃栈/prompt 链截断到本 prompt 边界（丢弃内部 prompt，运行对应
    winders）；
  - 调用 `handler`，参数是 abort 传入的 `arg ...`（Racket 语义）；
  - handler 的返回值作为本 prompt 表达式的结果；
- handler 为 `#f`/省略时使用默认 abort handler（Racket 风格：把 abort 参数
  当作 thunk 调用/报告 arity 错误；v1 可按运行时约定实现）。

### 1.2 `abort-current-continuation`

- `tag` 必须是可用 prompt tag；
- 沿活跃 prompt 链查找匹配 tag；找不到进入错误路径（对应 Racket 的
  continuation-prompt-available? 检查失败）；
- 找到后截断到该 prompt，运行 winder 的 out/in 转移，调用对应 handler；
- abort 不直接把 continuation `k` 交给 handler；需要 continuation 时由 handler
  内部用 `call-with-composable-continuation` 或 `call/cc` 捕获。

### 1.3 `call-with-composable-continuation`

- 捕获到 tag 对应 prompt 边界的有界 continuation，**不中止**当前执行；
- v1 机器实现从目标 prompt **所属栈帧边界**复制到 `top-end` 的完整帧切片
  （最小单位是完整栈帧；prompt 所属帧本身也整体包含），记录 slice `off`、
  顶层帧偏移 `top-off` 与 resume 指令点 `resume-addr`；snapshot block 位于
  固定 immobile arena，由 GC 扫描并回收不可达块；
- 把捕获到的 composable continuation `k` 交给 `proc`；
- `k` 是 procedure：应用 `(k arg ...)` 时：
  - 先用同一有界帧切片机制保存当前调用者继续点（临时 snapshot C）；
  - 恢复目标 `k` 的 snapshot，并恢复其 prompt 链/winders/marks；
  - 捕获栈执行到目标 prompt 边界时，通过边界返回路径恢复到 C 并交付结果
    （composable 语义）；
  - 默认 multi-shot/re-entrant：目标 snapshot 只读，每次应用把切片复制回
    活动栈同偏移区，原 `k` 不消耗；同一 `k` 可反复调用，也可在已恢复的调用
    内再次捕获/调用其他 continuation；
- 捕获点是带 `live-map` 的 safepoint/resume 点；恢复按 `resume-addr` 的
  `live-map` 精确重建活槽；`rv` 携带交付值。

### 1.4 `call/cc` / `call-with-current-continuation`

- 捕获到指定 tag（默认 default tag）prompt 边界的 **non-composable**
  continuation；
- 应用 `k` 时：
  - 中止当前上下文到其目标 prompt 边界（不调用该 prompt 的 abort handler）；
  - 用有界帧切片 snapshot 恢复捕获栈并交付值；
  - 目标 prompt 本身保留在 continuation/恢复后的控制状态中；
- 应用前校验目标 prompt 仍在当前 prompt 链上且 `(tag, sfp-off, seg)` 匹配；
  只有捕获时记录为隐式 root boundary（没有匹配 prompt、默认 tag、off=64）的
  continuation 才允许 root 回退；否则走 `trap`；
- `call/cc` 是普通 prelude/运行时过程，不新增独立 ABI 原语；底层复用 prompt 帧、
  capture 与 metacontinuation 链机制；
- 语义/边界测试对齐 Racket `src/cs/demo/control.ss`：正常返回、逃逸调用、
  多次调用、嵌套 prompt、prompt 退出后应用 trap、与 marks/winders 的交互。

### 1.5 `call/ec` / `call-with-escape-continuation`

- 创建一个 fresh prompt tag，压入 prompt frame，在该 prompt 内调用 `proc`，
  传入 escape continuation；
- escape continuation 是 `kind = escape` 的 continuation 对象，但**不分配
  snapshot**（`stack = 0`）；应用时在当前 prompt 链查找 fresh tag prompt，
  执行 winder 转移后走 `abort-to-prompt`，默认 handler 把 abort 参数作为
  `call/ec` 返回值；
- one-shot/范围规则：`flags` 记录 used 后重入 trap；prompt 退出后调用时因
  fresh tag 已不在当前 prompt 链而 trap；
- 用 prompt + abort 机制实现，不引入单独的控制原语，也不占用 snapshot arena。

### 1.6 continuation marks 与 winders

- `with-continuation-mark key val body ...`：在当前 continuation frame 上挂
  mark；marks 是帧/元继续链的一部分，随 continuation 捕获/恢复复制；
- `dynamic-wind pre thunk post`：winder 记录 `(depth, pre, post, parent)` 或
  Racket 风格 winder 链；continuation 跳转/abort 时按目标与当前 winder 链的
  共同祖先执行 post/pre 转移（参考 Racket `current-winders` 与 chibi
  `travel-to-point!` 思路）；
- prompt 帧/continuation 对象保存 marks、winders、mark-splice 等字段，使
  `parameterize`、异常 handler 等动态状态能随 continuation 正确恢复。

---

## 2. 基础 IR 操作

核心 IR 只暴露有界机制的通用操作，不出现 `callcc`/`call-ec` 专用操作码：

```text
(prompt-push src tag handler)
(prompt-pop  src)
(abort-to-prompt src tag args...)     ; 截断 + 调 handler
(capture-to-prompt src tag kind)      ; kind = composable | non-composable | escape
(resume-continuation src k args...)   ; 应用 continuation（按 kind 语义）
(mark-push src key val) (mark-pop src)
(winder-push src pre post) (winder-pop src)
(trap src code)
```

- `call-with-continuation-prompt` 展开为 `prompt-push` + 调用 proc + 正常返回
  `prompt-pop` + abort/handler 分支；
- `call-with-composable-continuation` / `call/cc` / `call/ec` 由 runtime/prelude
  基于 `capture-to-prompt` + `resume-continuation` 组合，`kind` 决定
  composable / non-composable / escape 行为；
- `capture`/`resume`/`abort` 是 safepoint 约束点：活着的 `value`/`ptr` 在帧槽
  home，寄存器不是 GC root；live-map 描述当前点精确活槽；
- 控制操作 emit 为 `scheme-v1.md`/`scheme-runtime.md` 的有界帧切片捕获/恢复 raw
  helper 调用或 runtime helper 调用；
- `trap` 复用同一 prompt/abort 路径：截断到最近 prompt，无 prompt 时进入
  root/终止路径；不重置机器 `sp`（scheme ABI 不使用机器栈）。

---

## 3. 与 Racket metacontinuation 的映射

Racket `control.ss` 的模型是：完整 continuation 是一条 **metacontinuation
frame 链**，每个 prompt 位于两个 metacontinuation frame 的边界；每个 frame 有
`tag / resume-k / handler / marks / winders / mark-splice / mark-chain` 等字段。
本项目的对应：

| Racket 概念 | 本项目 |
|---|---|
| `metacontinuation-frame` | scheme prompt frame / continuation 边界记录 |
| `tag` | `value` tag（`eq?` 匹配） |
| `handler` | `value` closure |
| `resume-k` | 恢复边界 `(stack-block, prompt-frame off, top-off)` + `resume-addr/offset`（不保存宿主闭包） |
| `marks` / `mark-splice` | continuation mark 链（GC 字段） |
| `winders` | `dynamic-wind` winder 点链（GC 字段） |
| composable continuation | `kind = composable` 的 continuation 对象；应用时组合当前上下文 |
| non-composable continuation (`call/cc`) | `kind = non-composable`；应用时截断到目标 prompt，不调 handler |
| escape continuation (`call/ec`) | `kind = escape` + fresh prompt tag；单向逃逸 |
| `abort-current-continuation` | `abort-to-prompt` 截断并调用 handler |

Racket 的 `control.ss` 注释还明确：

- abort 到 prompt 时，中间 metacontinuation frames 逐个移除并运行 winders；
- 应用 non-composable continuation 类似 abort，但不调用目标 prompt 的 handler，
  并在目标 prompt frame 前停止解栈（目标 prompt 被保留）；
- composable continuation 应用时与当前 continuation 组合，marks 通过
  `mark-splice` 正确拼接，winders 随 frame 恢复；
- winders 与 marks 必须一起随 frame 保存/恢复，避免动态状态与 prompt 边界错位。

本项目直接采用这些语义；运行时对象布局按 Chez 的段/underflow 机制实现。

---

## 4. prompt 记录与 continuation 对象

### 4.1 prompt frame

v1 冻结布局（type = 10，size = 80，immutable flag 0）：

```text
+0   header (size = 80, type = 10)
+8   tag value          ; prompt tag（eq?；v1 为 immediate fixnum）
+16  handler value      ; abort handler（closure 或 #f/default）
+24  parent value       ; 外层 prompt frame / #f
+32  winders value      ; 边界处 winder 链
+40  marks value        ; 边界处 mark 链
+48  seg raw            ; prompt 所属栈块/基址（活动栈 A/B 搬移时由 GC 更新）
+56  sfp-off raw        ; prompt 所属栈帧基址的段内偏移（帧切片下边界 off）
+64  resume-addr raw    ; 边界恢复/分发代码地址/link 期常量
+72  flags raw          ; prompt 种类/保留位
```

prompt 的前 5 个字段是连续 value 窗口 `+8..+40`，GC 只扫这 5 个槽；
`+48..+72` 是 raw 字段。v1 正常路径通过模块内部 control globals 维护活跃
prompt/marks/winders 链（这些 globals 进入标准 `scheme-global-roots`）。

- prompt frame 链属于 scheme world 状态，是 GC root；
- `+56 sfp-off` 指向**包含 prompt 的完整栈帧基址**，是有界捕获帧切片的
  下边界 `off`；`+48 seg` 指向当前活动栈块，活动栈 GC A/B 搬移时同步更新；
  `+64 resume-addr` 是边界 handler 分发代码 label；
- 内部 prompt 链随有界帧切片 snapshot 状态保存在 continuation 中，恢复时重新挂回活跃链。

### 4.2 continuation 对象

v1 冻结布局（type = 9，size = 96，immutable flag 0）：

```text
+0   header (size = 96, type = 9)
+8   tag value          ; 目标 prompt tag
+16  prompt-boundary value ; 目标 prompt 边界/内部 prompt 链
+24  winders value      ; 捕获时 winder 链
+32  marks value        ; 捕获时 mark 链
+40  mark-splice value  ; composable 组合 mark 拼接
+48  kind raw           ; 0 composable / 1 non-composable / 2 escape
+56  stack raw          ; 有界 snapshot stack-block 指针（immobile arena；GC sweep 可回收）
+64  off raw            ; 帧切片下边界：prompt 所属帧基址 offset（= prompt.sfp-off）
+72  top-off raw        ; 捕获顶层帧基址 offset（= 捕获时 sfp - seg）
+80  resume-addr raw    ; 捕获/resume 代码 label 地址（scheme-code-map -> live-map）
+88  flags raw          ; bit0 root-boundary；bit1 escape used/one-shot
```

continuation 前 5 个字段是连续 value 窗口 `+8..+40`，由普通字段扫描。
`stack` 是 immobile snapshot arena 内的 block 指针；GC 不搬移快照块，只在扫描
live continuation 时标记 live、更新 `owner` 与帧槽内堆指针，并在集合结束时
sweep 不可达 block 回 free-list；`off`/`top-off` 是相对于 snapshot 块/活动栈基址的偏移。GC 扫描 snapshot 时从 `stack + top-off` 用
`resume-addr` 对应 live-map 开始，沿 `SFP[1]` 向低地址扫描，但**到
`stack + off` 的完整 prompt 帧为止**，不再继续跟随该帧指向 slice 外的
`SFP[1]`。`kind/tag/winders/marks` 语义见 §1.4/§3。捕获/恢复保证
`resume-addr` 指向有 live-map 的 safepoint/resume 点。

- continuation 对象本身可在 scheme heap 上移动；snapshot stack-block 位于固定
  immobile arena（不搬移，GC mark/sweep 回收）；
- `resume-addr` 是代码地址/链接期常量，不是堆指针；GC 由它找到顶层冻结帧的
  `live-map`；帧内没有 layout 指针；
- 默认 multi-shot/re-entrant：每次应用从只读 snapshot 复制 `[off, top-end)`
  的完整帧切片回活动栈同偏移区；`call/ec` escape continuation 无 snapshot，
  使用 flags bit1 做 one-shot/范围 trap 检测；
- `winders`/`marks`/内部 prompt 链是 GC 字段；`kind/stack/off/top-off/resume-addr/flags`
  是 raw/专门处理的栈块指针。

### 4.3 winder / continuation mark 对象

v1 冻结布局：

```text
winder (type = 13, size = 40):
  +0 header
  +8 pre value
  +16 post value
  +24 parent value      ; 外层 winder 链 / #f
  +32 depth raw

continuation-mark (type = 14, size = 32):
  +0 header
  +8 key value
  +16 val value
  +24 parent value      ; 外层 mark 链 / #f
```

GC 对 winder 扫 `+8..+24` 三个 value 槽，对 mark 扫 `+8..+24` 三个 value 槽；
`depth` 是 raw。活跃 prompt/winders/marks 根在 v1 是模块内部 control globals
（`(%scheme-control prompt-chain/winders/marks)`），由全局根表精确扫描。

---

## 5. 捕获/恢复算法（v1 有界帧切片模型）

机器细节（snapshot 段布局/arena/恢复复制）见 `scheme-v1.md §4` 与
`scheme-runtime.md §3–§4`；本节固定控制层步骤：

1. **capture（有界帧切片）**：在捕获 safepoint 点找到目标 prompt；
   `off = prompt.sfp-off`（prompt 所属完整栈帧的基址偏移），
   `top-end = sfp + current_live_map.frame-size`（顶层完整帧末尾）；
   在固定 immobile snapshot arena 中分配/构造冻结块（优先复用 free-list），将源活动栈
   `[seg+off, seg+top-end)` **原样整帧复制**到 snapshot 同偏移区
   `[snapshot+off, snapshot+top-end)`（包含 prompt 所属帧本身的所有槽，
   编译器不需要计算哪些槽/字节可裁掉；GC 仍只按 live-map 扫活槽）；
   continuation 记录 `stack=snapshot`、`off=off`、`top-off=sfp-seg`、
   `resume-addr=resume-label`、kind/tag/winders/marks/prompt 边界；分配优先复用
   GC 生成的 free-list（first-fit + 按需切分），否则 bump `ap`；
2. **resume（non-composable）**：先校验 `(tag, off)` 对应 prompt 仍在当前
   prompt 链上且属于当前活动栈块（隐式 root 仅在捕获 flags bit0 记录时允许），
   否则 trap；随后保留当前活动栈 `[base+64, base+off)` 的外层前缀帧不覆盖，
   把 snapshot `[off, top-end)` 原样复制回活动栈同偏移区；恢复
   `sfp=active_base+top-off`；恢复 prompt 链/winders/marks；`rv = arg`；
   按 `resume-addr` 对应 live-map 校验并跳转；`resume-label` 把 `rv` 写回捕获
   表达式结果槽；不重新遍历帧链或计算帧偏移；
2b. **escape apply（call/ec）**：校验 flags bit1 未使用、fresh tag prompt 仍在
   当前 prompt 链且 `(tag, off, seg)` 匹配；设置 used 后执行 winder 转移并走
   `abort-to-prompt`，无 snapshot 复制；
3. **composable apply**：先按同样有界切片机制把当前调用者继续点保存为临时
   continuation/snapshot C（resume 点在应用调用之后）；恢复目标 `k` 的 snapshot
   切片；目标栈执行到它自己的 prompt 边界时，通过边界返回/内部 prompt 协议恢复
   到 C，把结果放进 `rv` 并跳到 C 的 resume 点；这样结果返回给 `k` 的调用者；
4. **abort-to-prompt**：沿 prompt 链找到匹配 tag 的 prompt frame；固定单栈下
   直接把活跃 `sfp` 截断到 `prompt.sfp-off`（低地址帧保持不变，无需复制），
   恢复该边界的 prompt 链/winders/marks；按 winder 链执行 post/pre 转移；
   调用 handler `(handler arg ...)`，handler 结果返回到 prompt 的继续点；
5. **non-composable continuation 应用**：类似 abort，但不调用目标 prompt 的
   handler，直接恢复目标 snapshot/上下文并交付值；被覆盖区域从 `off` 开始，
   外层低地址帧保持一致；
6. **re-entrant/multi-shot**：snapshot 只读，每次 capture/apply 独立复制并
   修改活动栈副本；同一 continuation 可反复调用、可在已恢复调用内再次调用；
   snapshot block 位于 immobile arena；GC 扫描后 sweep 不可达 block 到 free-list
   并更新 continuation 的 stack/owner 指针；multi-shot 优化/one-shot 检查仍按需演进。

---

## 6. 与 Chez / chibi / Racket 三方对照

| 关注点 | 参考 | 本项目采用方式 |
|---|---|---|
| 语言控制语义、prompt tags、composable/non-composable/escape、marks/winders | `refs/racket/racket/src/cs/rumble/control.ss`、`src/cs/demo/control.ss` | **主要语言参考**；API 与语义对齐；composable 用调用者快照组合实现 |
| 代码侧 rp-header/livemask、frame-size | `refs/chez/s/cmacros.ss`、`s/mkgc.ss` `trace-stack` | 采用为 `live-map` + `frame-layout`（精确 GC） |
| 堆分配分段栈、overflow/split/underflow、nuate 恢复 | `refs/chez/c/schsig.c`、`s/cpnanopass.ss` `nuate-help` | v1 采用固定单栈 + 从 prompt 帧边界到 top-end 的有界帧切片；活动栈 A/B 块可 copy_stack 搬移，snapshot block 在 immobile arena 内扫描/回收 |
| continuation 记录 stack/长度/恢复地址/winders | `refs/chez/s/cmacros.ss` continuation | v1 改为 snapshot stack-block 句柄 + off/top-off/resume-addr；保留 prompt 边界/marks/kind |
| 栈复制式 capture/resume 朴素模型 | `refs/chibi-scheme/vm.c` `sexp_save_stack`/`sexp_restore_stack`/`CALLCC`/`RESUMECC` | v1 采用有界帧切片复制；不采用其 C VM/mark-sweep |
| `dynamic-wind` 点链/travel | `refs/chibi-scheme/lib/init-7.scm`；`refs/racket/.../control.ss` | 参考实现 winder 链 |
| 异常 handler/protect 构造 | `refs/chibi-scheme/lib/init-7.scm`；`refs/racket/.../more-scheme.rkt` | 后续异常 prelude 参考；v1 先做 trap |

不照搬：

- 不引入 C ABI/FFI、`setjmp/longjmp`、C 栈；
- 不把无界 `call/cc` 作为独立 IR/ABI 原语；
- 不采用 chibi 的连续栈整栈复制和 mark-sweep GC；
- 不照搬 Chez 的 C 运行时、分代 GC；只采用其栈/段/continuation 复制扫描结构。

---

## 7. 不变量（控制）

| ID | 不变量 |
|---|---|
| SC-C1 | 基础控制模型对齐 Racket：prompt tag、prompt 帧、abort、capture/resume 是基础；`call/cc`/`call/ec` 由同一机制构造，不当成独立 IR/ABI 原语 |
| SC-C2 | `abort-current-continuation` handler 接收 abort 参数；需要 continuation 时用 composable/`call/cc` 捕获，语义对齐 Racket `control.ss` |
| SC-C3 | `call-with-composable-continuation` 捕获的 continuation 是 composable，multi-shot/re-entrant 默认复制；`call/cc` 是 non-composable；`call/ec` 是 escape |
| SC-C4 | 捕获点由 `(live-map/frame-layout, resume-addr)` 精确描述；v1 捕获从目标 prompt 所属完整帧边界 `off=prompt.sfp-off` 到 top-end 的帧切片到 snapshot stack-block，记录 `off`、顶层 `top-off` 与 resume 指令点；帧是最小捕获单位 |
| SC-C5 | 捕获状态包含内部 prompt 链、winders、marks；abort/resume 必须一致截断/恢复，目标 prompt 对 non-composable 保留；快照只读、每次调用复制切片以支持可重入 |
| SC-C6 | prompt/continuation 保存 stack-block/偏移与代码 label；活动 A/B 栈块按 Chez copy_stack 可整体搬移，snapshot block 位于固定 immobile arena、由 GC 原地扫描并 sweep/free-list 回收，帧内 seg-relative 链接保持不变，恢复为同偏移复制 |
| SC-C7 | `trap` 走 prompt/abort 机制；无 prompt/fatal 时打印固定诊断后停机；不使用机器 `sp` 重置 |
| SC-C8 | 控制捕获/恢复点是 safepoint 约束点：活值在 home 帧槽，寄存器不是 GC root |
| SC-C9 | 运行时固定栈/有界帧切片 snapshot/capture/restore/GC 扫描遵循 `scheme-v1.md` 与 `scheme-runtime.md`；composable 通过调用者 slice snapshot 组合 |
