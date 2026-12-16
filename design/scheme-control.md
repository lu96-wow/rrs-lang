# scheme 控制：Racket 风格的有界延续与 prompt

> 状态：设计稿 + v1 控制对象/正常路径已实现（prompt 压栈/弹出、marks 压栈/
> 查找、dynamic-wind 正常路径、tag 分配、GC 精确扫描 prompt/winder/mark/
> continuation 布局；abort/capture/resume 仍待实现）。本文是 scheme 控制语义与运行时表示的唯一入口；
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
- **运行时实现借鉴 Chez**：堆分配分段栈、SFP 低地址、SFP[0] 返回地址、
  overflow/split/underflow、continuation 段链复制/恢复、栈段 GC 扫描；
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

- 在当前位置压入一个 prompt 帧，保存 `tag`、`handler`、父 prompt 链和边界
  `(seg-pos, sfp-off)`；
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

- 捕获从当前点到 tag 对应 prompt 边界的有界 continuation，**不中止**当前执行；
- 把捕获到的 composable continuation `k` 传给 `proc`；
- `k` 是 procedure：应用 `(k arg ...)` 时：
  - 把捕获的栈切片/prompt 链/winders/marks 组合到当前 continuation 中；
  - 执行捕获切片，结果返回到 `k` 的调用者（composable 语义）；
  - 默认 multi-shot：每次应用都从冻结切片复制，原 `k` 不消耗；
- 捕获点可在帧内任意偏移；恢复按 `resume-addr/offset` + `live-map` 精确重建
  活槽。

### 1.4 `call/cc` / `call-with-current-continuation`

- 捕获到指定 tag（默认 default tag）prompt 边界的 **non-composable**
  continuation；
- 应用 `k` 时：
  - 中止当前上下文到其目标 prompt 边界（不调用该 prompt 的 abort handler）；
  - 恢复捕获切片并交付值；
  - 目标 prompt 本身保留在 continuation 中；
- `call/cc` 是普通 prelude/运行时过程，不新增独立 ABI 原语；底层复用 prompt 帧、
  capture 与 metacontinuation 链机制；
- 语义/边界测试对齐 Racket `src/cs/demo/control.ss`：正常返回、逃逸调用、
  多次调用、嵌套 prompt、与 marks/winders 的交互。

### 1.5 `call/ec` / `call-with-escape-continuation`

- 创建一个 fresh prompt tag，在该 prompt 内调用 `proc`，传入 escape
  continuation；
- escape continuation 只能向该 prompt 逃逸一次/单向；逃逸范围外调用进入错误
  路径；
- 用 prompt + abort/capture 机制实现，不引入单独的控制原语。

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
- 控制操作 emit 为 `scheme-runtime.md` 的段切片冻结/复制/underflow 恢复序列
  或 runtime helper 调用；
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
| `resume-k` | 恢复边界 `(seg-pos, sfp-off)` + `resume-addr/offset`（不保存宿主闭包） |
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

v1 冻结布局（type = 9，size = 80，immutable flag 0）：

```text
+0   header (size = 80, type = 9)
+8   tag value          ; prompt tag（eq?；v1 为 immediate fixnum）
+16  handler value      ; abort handler（closure 或 #f/default）
+24  parent value       ; 外层 prompt frame / #f
+32  winders value      ; 边界处 winder 链
+40  marks value        ; 边界处 mark 链
+48  seg raw            ; 边界段基址（immobile segment 指针）
+56  sfp-off raw        ; 边界帧段内偏移
+64  resume-addr raw    ; 边界恢复代码地址/link 期常量
+72  flags raw          ; prompt 种类/保留位
```

prompt 的前 5 个字段是连续 value 窗口 `+8..+40`，GC 只扫这 5 个槽；
`+48..+72` 是 raw 字段。v1 正常路径通过模块内部 control globals 维护活跃
prompt/marks/winders 链（这些 globals 进入标准 `scheme-global-roots`）。

- prompt frame 链属于 scheme world 状态，是 GC root；
- 边界使用段内偏移而非可移动绝对栈地址，兼容 continuation 复制/恢复；
- 内部 prompt 链随捕获切片一起保存在 continuation 中，恢复时重新挂回活跃链。

### 4.2 continuation 对象

v1 冻结布局（type = 10，size = 88，immutable flag 0）：

```text
+0   header (size = 88, type = 10)
+8   tag value          ; 目标 prompt tag
+16  prompt-boundary value ; 目标 prompt 边界/内部 prompt 链
+24  winders value      ; 捕获时 winder 链
+32  marks value        ; 捕获时 mark 链
+40  mark-splice value  ; composable 组合 mark 拼接
+48  kind raw           ; 0 composable / 1 non-composable / 2 escape
+56  stack raw          ; 冻结段链顶部 immobile segment 指针（GC 专门扫描）
+64  top-off raw        ; 顶层冻结帧在段内偏移
+72  resume-addr raw    ; 捕获点代码地址（scheme-code-map -> live-map）
+80  flags raw          ; one-shot/multi-shot 等
```

continuation 前 5 个字段是连续 value 窗口 `+8..+40`，由普通字段扫描；
`stack` 是 raw 段指针，GC 从 `stack+top-off` 用 `resume-addr` 对应 live-map
扫描冻结段帧区，不把段地址当可移动堆指针。`kind/tag/winders/marks` 语义见
§1.4/§3。捕获/恢复实现时保证 `resume-addr` 指向有 live-map 的 safepoint 点。

- continuation 对象本身可在 scheme heap 上移动；段链是 immobile scheme 栈段；
- `resume-addr` 是代码地址/链接期常量，不是堆指针；GC 由它找到顶层冻结帧的
  `live-map`；帧内没有 layout 指针；
- 默认 multi-shot：每次应用复制冻结段链切片；one-shot 只作为显式优化并需 trap
  检测；
- `winders`/`marks`/内部 prompt 链是 GC 字段；`top-off/resume-addr/length/flags`
  是 raw。

### 4.3 winder / continuation mark 对象

v1 冻结布局：

```text
winder (type = 11, size = 40):
  +0 header
  +8 pre value
  +16 post value
  +24 parent value      ; 外层 winder 链 / #f
  +32 depth raw

continuation-mark (type = 12, size = 32):
  +0 header
  +8 key value
  +16 val value
  +24 parent value      ; 外层 mark 链 / #f
```

GC 对 winder 扫 `+8..+24` 三个 value 槽，对 mark 扫 `+8..+24` 三个 value 槽；
`depth` 是 raw。活跃 prompt/winders/marks 根在 v1 是模块内部 control globals
（`(%scheme-control prompt-chain/winders/marks)`），由全局根表精确扫描。

---

## 5. 捕获/恢复算法（语义层）

1. `abort-to-prompt` 找到匹配 tag 的 prompt frame 后，先确定从 prompt 边界到当前
   点的栈切片，同时收集切片内 prompt frame、winders、marks；
2. 截断活跃段链/prompt 链回到边界，按 winder 链执行 post/pre 转移；
3. 调用 handler `(handler arg ...)`（non-composable continuation 应用不调
   handler，直接恢复目标上下文）；
4. `capture-to-prompt` 生成 `kind` 指定的 continuation，冻结切片（multi-shot
   每次复制）；
5. `resume-continuation` 把冻结段链复制到活跃段栈，按各帧 return-point 的
   `live-map`/代码侧 `frame-layout` 恢复活槽，恢复内部 prompt 链、winders 与
   marks，再按 `resume-addr/offset` 跳转到捕获点并交付参数；
6. composable continuation 应用时把切片组合到当前 continuation，结果返回调用者；
   non-composable continuation 应用时截断当前上下文到目标 prompt 边界；
7. 切片执行结束到达其边界时，结果交付给 prompt 的继续部分。

---

## 6. 与 Chez / chibi / Racket 三方对照

| 关注点 | 参考 | 本项目采用方式 |
|---|---|---|
| 语言控制语义、prompt tags、composable/non-composable/escape、marks/winders | `refs/racket/racket/src/cs/rumble/control.ss`、`src/cs/demo/control.ss` | **主要语言参考**；API 与语义对齐 |
| 代码侧 rp-header/livemask、frame-size | `refs/chez/s/cmacros.ss`、`s/mkgc.ss` `trace-stack` | 采用为 `live-map` + `frame-layout`（精确 GC） |
| 堆分配分段栈、overflow/split/underflow、nuate 恢复 | `refs/chez/c/schsig.c`、`s/cpnanopass.ss` `nuate-help` | 采用为栈/段/capture/resume 机器机制 |
| continuation 记录段链/长度/恢复地址/winders | `refs/chez/s/cmacros.ss` continuation | 采用并扩展 prompt 边界/marks/kind |
| 栈复制式 capture/resume 朴素模型 | `refs/chibi-scheme/vm.c` `sexp_save_stack`/`sexp_restore_stack`/`CALLCC`/`RESUMECC` | 作为语义 oracle 和早期参考，不作为最终栈形态 |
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
| SC-C3 | `call-with-composable-continuation` 捕获的 continuation 是 composable，multi-shot 默认复制；`call/cc` 是 non-composable；`call/ec` 是 escape |
| SC-C4 | 捕获点由 `(live-map/frame-layout, resume-addr/offset)` 精确描述，不要求帧边界，不携带 per-instruction 栈映射 |
| SC-C5 | 捕获切片包含内部 prompt 链、winders、marks；abort/resume 必须一致截断/恢复，目标 prompt 对 non-composable 保留 |
| SC-C6 | prompt 边界/continuation 保存段内偏移与代码地址，不保存可移动堆对象裸地址 |
| SC-C7 | `trap` 走 prompt/abort 机制；无 prompt 时进入 root 终止路径；不使用机器 `sp` 重置 |
| SC-C8 | 控制捕获/恢复点是 safepoint 约束点：活值在 home 帧槽，寄存器不是 GC root |
| SC-C9 | 运行时栈段/帧/capture/restore/GC 扫描遵循 `scheme-runtime.md` 的 Chez 借鉴方案 |
