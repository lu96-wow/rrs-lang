# scheme core IR：可打印 s-exp、代码侧元数据与精确 live-map

> 状态：v1 垂直片契约已实现（含精确 GC v1 / alloc 慢路径 / global roots /
> 控制对象布局与 state-get / compiler-managed `boundary-call`）+ **第一版整体冻结见
> `scheme-v1.md`**。
> 目标位置是 `compiler/lang/scheme/`、
> `compiler/core/` 的 scheme 切面与 `compiler/core/scheme-live-map.rkt`。
>
> 本文冻结 scheme consumer 的 core IR 形状、槽类别、代码侧
> `frame-layout`/`live-map`/`code-desc` 编码和 GC 查找协议。它建立在
> `scheme-overall.md`、`scheme-abi.md`、`scheme-runtime.md`、`scheme-gc.md`
> 之上，并复用 `rt-overall.md` / `rt-liveness-regalloc.md` 的后端主干。
> 与既有文档冲突时，以本文的 scheme core IR 实现契约为准，并同步修订旧稿。

---

## 0. 结论

- scheme core module 复用 `(module path globals funs)` 外层形状；
- scheme 函数仍是 `(fun ...)`，在末尾附带一个可选的
  `(scheme ...)` 元数据字段；rt 函数不带该字段，形状完全不变；
- scheme 槽的 `kind` 固定为 `raw | value | ptr`，槽宽/对齐仍由 core type
  给出（v1 scheme 值槽统一 8B `val`，`ptr`/raw 槽按类型）；
- safepoint/return-point 的 `live-map` 由**后端在 materialize 之后按槽级
  liveness 精确计算**；死槽、raw 槽不进 live-mask；
- live-map 存在只读数据中，**返回地址/恢复点通过 `scheme-code-map` 表精确
  映射到 live-map 地址**；帧内不存 layout/live-map 指针；
- frame-layout、live-map、code-desc 同时保留可打印 s-exp 形式（阶段间数据与
  golden 测试）和确定性二进制 rodata 形式（运行时/GC 消费）；
- scheme 帧头 16B（2 字），rt 帧头 24B（3 字）；两者共享同一套后端流水线与
  固定单栈机器协议（段头/underflow 字段保留扩展），不引入第二套 MIR/后端。

---

## 1. module、global 与 function

### 1.1 module / global

```scheme
(module <path>
  (global <label> <type> <init>) ...
  (fun ...) ...)
```

- `<type>` 仍是 core type；v1 scheme global 槽是 8B value word，用 `val`；
- `<init>` 是可打印常量操作数（`(i n)`/`(g l)`/`(c l)`/`#f`）或 `(bytes ...)`；
  常量图构造留待 GC/运行时阶段，v1 只允许直接可编码的立即数常量；
- global 槽在 scheme GC roots 中按 `value` 槽扫描；`emit-module-data` 以 8B
  数据项发射。

### 1.2 scheme fun

```scheme
(fun <label> <name> <params> <ret> <vregs> <slots> <entry> <blocks> <src>
     (scheme
       (n-param <n>)
       (n-env <m>)
       (flags <symbol> ...)))
```

- 前 9 个字段与 rt `fun` 完全相同，因此现有 core 访问器、cfg、liveness、
  allocate、spill、materialize 直接复用；
- 第 10 个字段是可选 `(scheme ...)` 元数据；`core-fun-scheme?` 判定它；
  rt 函数没有第 10 个字段；
- `<params>` 是 `(param <slot-id>) ...`，按签名顺序：先 `<n-param>` 个用户参数，
  再 `<n-env>` 个隐藏闭包自由变量槽（顶层函数 `n-env = 0`）；
  `n-param + n-env = length(params)`；
- `<ret>` 在 v1 是 `val`（单值 tagged word）；函数返回时结果在 `rv`；
- `<vregs>` 中的 scheme 值 vreg 类型是 `val`，`kind` 用作 GC 分类提示
  `value | ptr | raw`；临时 raw 整数 vreg 使用 `(bnum 64 #t)` 等普通 core 类型；
- `<slots>` 中每个 scheme 槽的 `kind` 必须是 `raw | value | ptr`，`type`
  给出宽度/对齐。v1 参数槽都是 `value` 槽。

不变量：

- scheme 函数的帧头 16B；`frame-layout.header = 16` 是后端识别 scheme 帧的
  唯一依据（`core-fun-scheme?` 用于 IR 层校验）；
- 帧内不存 layout pointer、live-map pointer 或 `SFP[1]` no-scan 标记；
  `SFP[1]` 是父帧段内偏移；
- 所有阶段之间仍是可打印 s-exp；`(scheme ...)` 不引入隐藏对象。

---

## 2. 槽类别与值表示

### 2.1 槽 kind

| kind | 含义 | GC 扫描规则 |
|---|---|---|
| `raw` | 标量/不透明数据 | 永不被 live-map 选中；即使被选中也不扫描 |
| `value` | tagged Scheme value word | 读低 3 位 tag；仅 `000` 且在 managed heap 才追踪/转发 |
| `ptr` | 已知 managed heap 指针 | 无条件追踪/转发（仍需合法 tag/区间检查） |

v1 的 `value` 槽值编码（`scheme-gc.md §6.2`）：

```text
low 3 bits = 000   堆指针（地址本身，8B 对齐）
             001   fixnum: (n << 3) | 1
             010   char:   (cp << 3) | 2
             011   immediate: (index << 3) | 3
             100   foreign/raw address: addr | 4（GC 不追踪）
```

v1 立即数索引冻结为：

```text
index 0 = #f        (= #x03)
index 1 = #t        (= #x0b)
index 2 = '()       (= #x13)
index 3 = eof       (= #x1b)
index 4 = undefined (= #x23)
index 5 = unspecified (= #x2b)
```

### 2.2 参数与局部槽

- 参数槽先按签名顺序布局，随后是局部/临时/spill 槽（按 slot id 顺序）；
- 帧头固定 16B，所有槽偏移 ≥ 16；
- 槽宽/对齐由 core type 给出；v1 scheme `val` 宽 8、对齐 8；
- 帧总大小按 8 字节向上对齐，`frame-layout.align` 默认 8；
- 未初始化局部变量读取仍是 Scheme 未定义行为；GC 只扫 live-map，因此不会
  扫描未初始化/死槽。

---

## 3. 指令集与 safepoint

### 3.1 v1 已实现/保留的 core 操作

v1 垂直片复用现有 core 指令并新增 scheme 操作：

```text
const mov binop cmp norm lea load store copy-bytes zero-bytes
global-get global-set call call-ptr tailcall tailcall-ptr
tailcall-app tailcall-app-list
jump brz brnz ret
asm
safepoint        ; 无机器字节，只发代码侧标签与 live-map
alloc            ; (alloc dst size type flags state)：ap/lim bump 分配；state 为函数级 raw alloc-boundary-state 槽，slow path 调 rt GC
app              ; (app src dst rator arg... ret-label)：动态 closure 调用
app-list         ; (app-list src dst rator args-list ret-label)：按 list 动态参数调用
boundary-call    ; (boundary-call dst code sig flags state arg... ret-label)：compiler-managed scheme→rt raw 调用
state-get        ; (state-get src kind dst)：读 seg/sfp-off/slim 到 raw vreg
```

`safepoint` 形式：

```scheme
(safepoint <src> <point-label>)
```

- 位置：`#%app` 参数求值完成之后、跳转/建帧之前；分配点；continuation 恢复点；
- 是 liveness 的 barrier：跨 safepoint 活的 vreg 必须落到帧槽 home；
- emit 在当前位置发 `(asm-label (qualify <fun> <point-label>))`，不产生指令；
- live-map 点标签与 call 的 return label 一起进入 `scheme-code-map`。

`alloc`：
- `dst` 是 `value` 槽/vreg（写入未标记的 8B 对齐堆指针，低 3 位 `000`）；
- `size/type/flags` 是立即数；emit 按 8B 对齐推进 scheme `ap` (`x26`)；
  超过 `lim` (`x25`) 时慢路径复用 `emit-boundary-call-sequence` 调用
  `scheme.gc/gc-collect-boundary`：`state` 是函数级 raw
  `alloc-boundary-state` 槽，live-map 取前导 safepoint，flags 为 `(may-gc?)`；
  GC 通过隐藏 `boundary-state*` 参数读取 live-map/ctx/saved scheme 状态并把
  新的 heap lim/ap 写回 state；返回后重试一次；重试仍放不下则按 v1 打印
  `GC OVERFLOW` 停机/trap；
- 对象头与字段由 lower 用 `store` 写入；分配点前 lower 发 `safepoint`。

`boundary-call`（compiler-managed scheme→rt 调用）：
- 形状 `(boundary-call dst (c <rt-entry-label>) <sig> <flags> <state> arg ... ret-label)`，
  `sig` 是 raw 形状列表 `(raw width)`（当前只支持 raw 标量参数），`flags` 是
  `(leaf | may-gc?)` 子集，`state` 是 scheme frame 中静态分配的 raw 64B
  `boundary-state` 槽；
- 是 call barrier + return point：liveness 按 call barrier 处理，return label 与
  safepoint 一样进入 `scheme-code-map` / `live-map`；
- emit 优先从 `rt-abi-export`（backend `#:boundary-abi` option）取 rt callee
  frame-size/参数槽；同时在 code-info 中存在目标时校验两者一致，目标不在
  scheme module code-info 中也能生成外部边界调用；按参数 offset/width 在固定
  `rt-stack+64` 直接写 rt 帧头与参数槽；把 ctx 与当前 scheme `x23..x27`
  （及 may-gc? 的 return-point live-map）写入 per-call `boundary-state`，
  通过 `x22 ctx` 装入 rt 状态后跳 rt entry；
- `boundary-state` 布局：`+0 live-map`、`+8 ctx`、`+16/+24/+32/+40/+48 =
  保存的 scheme seg/slim/sfp/heap-lim/heap-ap`、`+56 reserved`；
  `leaf` 不写 +0，`may-gc?` 写当前 return-point live-map；每个 rt 边界入口末尾
  隐藏 raw 8B 参数指向该 state；
- rt 帧 `SFP[0]` 直接写 scheme ret-label；rt 返回序列跳到该 label 后从固定 rt
  入口帧的隐藏参数槽取回 state 指针，保存 rt arena 状态、从 state 恢复 scheme
  `x23..x27`，再把 x10 raw rv 写入 `dst`；不写全局 `world-context` 的 per-call
  字段；无 `boundary-args`/运行期 descriptor/trampoline；
- scheme 直接调用从 rt `boundary-export` 投影来的边界函数，通过派生的
  `boundary-entry` manifest 做 fixnum/boolean/raw/addr/void 转换；`rt-abi-exports` 生成可打印 rt ABI 元数据
  （附和 manifest flags）并在 driver 中校验 manifest（入口、参数个数、fixnum 8B
  槽宽等）；driver 先编译 rt runtime world 得到导出表并作为 `#:boundary-abi`
  传给 scheme 后端；leaf/may-gc 代码生成已按 flags 区分。

`app`（动态 closure 调用）：
- `rator` 是任意 tagged value 操作数；先检查低 3 位 tag `000`，再按对象头
  type 字段确认 closure：`type = 7` 普通 closure 或 `type = 18` case-lambda
  closure；任一失败跳 `scheme-trap`；
- `type = 7`：从 closure `+8` 取 code-desc；
- `type = 18`：从 closure `+8` 取 rodata `case-desc`，按实参个数线性扫描
  clause 表（源码顺序）：fixed entry `flags=0` 匹配 `nargs == min-arity`，
  rest entry `flags=1` 匹配 `nargs >= min-arity`；第一个匹配生效，无匹配跳
  `scheme-trap`；选中后将 `clause-code-desc` 作为后续 desc；
- code-desc 给出 `arity-flags`（0 fixed / 1 rest）、`required-arity`、
  frame-size、frame-layout、n-env；fixed 要求 `nargs == required`；
- **rest 调用路径**：clause frame 布局为
  `required formals + 1 个 rest 槽 + hidden env`（frame-size 静态，与 N 无关）。
  `k = nargs - required`；k=0 时 rest=`'()`；k>0 时从 scheme heap 一次性
  bump 分配 `24*k` 字节的连续 pair 块（每 pair 合法 header size=24/type=pair），
  再从末尾向前写入 `car/cdr` 形成 list；分配不足时通过 caller 的
  `alloc-boundary-state` raw 槽 + app 前 `safepoint` 的 live-map 调
  `scheme.gc/gc-collect-boundary`，返回后回到 app 入口重新分派/重试。构造 list
  期间无 GC；成功后把 required args 复制到 clause param 槽、rest head 写入
  param[m]、hidden env 写入 param[m+1..]；
- app 的 rator/实参必须是 caller frame slot（scheme lower 保证）；每个 app
  call site 在 rodata 有 `(fun-label app-args (ret-label))` 参数槽偏移表，rest
  路径据此按下标读取 caller 实参槽；
- 帧构建/参数复制/溢出慢路径与直接 `call` 相同（16B 帧头、`SFP[0]/SFP[1]`）；
- `app` 是 call barrier，返回点进入 live-map/code-map。

`app-list`（`apply` 用的动态 closure 调用）：
- 形状 `(app-list dst rator args-list ret-label)`，rator/args-list 是 caller
  frame slot；
- 先遍历并校验 args-list 为 proper pair list（原生 pair type=1），得到 argc；
- 复用 `app` 的 type 7/18 + code-desc/case-desc 分派逻辑；
- fixed clause：`argc == required`，按 list 元素顺序复制到 callee param 槽；
- rest clause：`argc >= required`，复制 required 个元素到 param[0..m-1] 后，
  把 list 剩余 tail 指针直接写入 rest 槽（不重新分配列表），再复制 hidden env；
- 非 proper list / 无匹配 / arity 不符进入 scheme-trap；continuation 作为
  rator 的 apply 也支持（校验 0/1 参数列表并复用 continuation-apply dispatch）；
- 是 call barrier/return-point，进入 live-map/code-map。

closure 对象布局：

```text
普通 closure（type = 7，immutable flag = 1）:
  +0   header (size = 16 + 8*n-env, type = 7)
  +8   code-desc 指针（raw，指向 rodata code-desc 标签）
  +16  free[0] ... free[n-env-1]（tagged value：普通值或 box 指针）

case-lambda closure（type = 18，immutable flag = 1）:
  +0   header (size = 16 + 8*n-env, type = 18)
  +8   case-desc 指针（raw，指向 rodata case-desc 标签）
  +16  free[0] ... free[n-env-1]（所有 clause 共享的 union free-key 顺序）
```

每个 `case-lambda` clause 仍是一个普通 core function：hidden env 参数为统一的
union free-key 顺序，`n-env` 相同；fixed clause `n-param = arity`，rest clause
`n-param = required + 1`（含 rest 槽）；`arity-flags/required-arity` 描述调用
模式。因此 `app` 的 GC 栈扫描无需 clause 特判。

box 对象布局（type = 8，size = 16）：`+0 header`、`+8 value`。

控制对象布局（v1 已冻结；canonical type 码见 `scheme-rt-boundary.md §6.1`）：

```text
prompt (type 10, size 80):
  +0 header
  +8 tag value, +16 handler value, +24 parent value,
  +32 winders value, +40 marks value
  +48 seg raw, +56 sfp-off raw, +64 resume-addr raw, +72 flags raw

continuation (type 9, size 96):
  +0 header
  +8 tag value, +16 prompt-boundary value, +24 winders value,
  +32 marks value, +40 mark-splice value
  +48 kind raw, +56 stack raw, +64 off raw, +72 top-off raw,
  +80 resume-addr raw, +88 flags raw

winder (type 13, size 40):
  +0 header, +8 pre value, +16 post value, +24 parent value, +32 depth raw

continuation-mark (type 14, size 32):
  +0 header, +8 key value, +16 val value, +24 parent value
```

bignum / hash 对象布局（扩展内置类型；GC 见 `scheme-gc.md §6.4`）：

```text
bignum (type 15):
  +0 header, +8 raw sign (0 pos / 1 neg), +16 raw limb count,
  +24.. limbs little-endian (32-bit unsigned in b64 words, raw)

hash handle (type 16, size 24):
  +0 header, +8 raw meta (bits0..1 equal?/eqv?/eq? mode,
                          bit8 immutable), +16 storage pointer

hash storage (type 17):
  +0 header, +8 raw capacity (power of two), +16 raw live count,
  +24.. capacity * (key value) tagged entry pairs
```

bignum 值总是归一化：落入 fixnum 范围的结果直接返回 tagged fixnum；bignum
算术通过 leaf size query + may-gc? `object-alloc` + leaf `*-into` 写入，hash
扩容通过分配新 storage 并原位安装到 handle，保持 mutable hash 对象身份不变。

v1 控制表面原语（`call-with-continuation-prompt` 含 abort handler/composable
边界返回、`abort-current-continuation`、composable/non-composable/escape capture、
`call/cc`/`call-ec`、`continuation-prompt-available?`、`with-continuation-mark`/
marks 查找、`dynamic-wind` 正常路径与 post/pre 转移、prompt tag 分配）在 lower
中用 `alloc`/`store`/`global-get`/`global-set`/`state-get`/`app` 与下列核心操作
组合表达：

```text
trap
snapshot-capture       ; 从 snapshot arena 分配并复制 [off, top-end) 有界帧切片
resume-point           ; resume block 入口：把 rv 写入结果槽，也是 live-map 点
resume-continuation    ; 复制 snapshot 回活动栈、恢复控制 globals、跳 resume-addr
abort-to-prompt        ; 截断 sfp 到 prompt 边界并跳到 abort resume label
```

`snapshot-capture` 直接消费 `world-context` 中的 `scheme-runtime-state`
snapshot-arena ap/lim；`resume-continuation`/`abort-to-prompt` 的跨函数跳转点
由代码侧 `scheme-code-map` 精确映射 live-map。box 仍用 alloc + offset 8 的
load/store 表达；prompt/mark/winder push/pop 仍由 lower 内联表达。

### 3.2 scheme 调用展开（v1 直接调用）

复用现有 `call` 指令：`(call dst code arg ... ret-label)`。

- caller 求值实参到自己的槽/temp，参数可来自 slot 操作数；
- 在建帧前必须有 `safepoint`（`#%app` 求值后）；safepoint 的 live-map 覆盖
  调用参数和跨调用活值；
- 展开协议按 `scheme-abi.md §4`：2 字帧头
  `SFP[0]=返回地址`、`SFP[1]=父帧段内偏移`，caller 建帧、`sfp=new; jmp`；
- 返回序列固定：

```text
ld   x30, 0(sfp)       ; return address
ld   x31, 8(sfp)       ; parent segment offset
add  sfp, seg, x31
jalr x0, x30, 0
```

- rt 帧仍是 3 字头（返回地址、no-scan、父帧偏移）；emit 按 frame-layout.header
  在 16/24 之间分支，不混用；
- 溢出/underflow 段头仍是 64B：`ur.ret-addr = seg+40`、
  `ur.parent-sfp = seg+48`；新段首帧的 `SFP[0]=underflow_entry`、
  `SFP[1]=0`（scheme 只写这 2 字）。

### 3.3 尾调用

- scheme 尾调用原地复用帧：保持 `SFP[0]` 与 `SFP[1]` 不变，不写 no-scan 字；
- 覆盖参数槽/局部槽前做重叠检查，必要时用 temp 区搬运；
- 已实现 direct `tailcall`、动态 `tailcall-app` 与 `tailcall-app-list`
  （fixed/rest-arity/apply 均复用当前 frame）；ABI 语义不变。

---

## 4. 代码侧元数据（s-exp 形状）

### 4.1 frame-layout

```scheme
(frame-layout
  (size    <bytes>)              ; 含 16B 帧头，8B 对齐
  (align   <bytes>)              ; 默认 8
  (header  16)
  (n-param <n>)
  (params  ((<i> <offset> <kind> <width> <align>) ...))
  (slots   ((<slot-id> <offset> <kind> <width> <align>) ...))
  (flags   (scheme)))
```

- `kind ∈ raw | value | ptr`；
- `params` 按参数索引 0..n-1；
- `slots` 按 slot id 升序（确定性），包含所有参数/局部/临时/spill 槽；
- 前端/lower 之后由 frame pass 生成；rt 的 `(frame-layout (size) (align) (header 24)
  (params) (slots ((id offset)...)))` 形状不变。

### 4.2 live-map

```scheme
(live-map
  (frame-size <bytes>)
  (frame-layout <label>)        ; 该函数 frame-layout 数据标签（rodata 中存相对偏移）
  (slots      <nslots>)
  (live-mask  <bits>)           ; bitset，bit i = slot i 是否 live；raw 槽恒 0
  (live-slots (<slot-id> ...))  ; live-mask 为 1 的槽 id（升序，便利视图）
  (point      <qualified-point-label>)
  (kind       safepoint | return-point))
```

- `live-mask` 是现有 core `bits` s-exp（width = nslots），只包含 kind 为
  `value`/`ptr` 的活槽；`raw` 槽永不置位；
- 每个 `safepoint` 标签产生一个 `kind=safepoint` 的 live-map；
  每个 `call`/`call-ptr` 的 return label 产生一个 `kind=return-point` 的
  live-map；
- continuation 捕获/恢复点使用带 `live-map` 的 safepoint/resume point label：
  捕获时把该 label 地址写入 continuation `resume-addr(+72)`；恢复时 `rv` 携带
  交付值并跳到该 label，由代码把 `rv` 写入捕获表达式结果槽；GC 用该 label
  查 live-map 扫描有界帧切片 snapshot 顶层帧；
- return-point live-map 描述“callee 运行期间 caller 帧仍需要保留的槽”：
  取该 call 点的 slot live-after 去掉 call 写入的槽（call 结果此时尚未写回）；
- 捕获/恢复点使用同一 live-map/point 格式（`resume-point`/`resume-addr`）。

### 4.3 code-desc

```scheme
(code-desc
  (entry       <fun-label>)
  (name        <name>)
  (frame-size  <bytes>)
  (frame-layout-label <label>)  ; (append fun-label (frame-layout))
  (n-param     <n>)
  (n-env       <m>)             ; 隐藏闭包 free 槽数
  (live-maps   ((<point-label> <live-map-label>) ...))
  (flags       ()))
```

标签命名（全部确定性，由 fun label/point label 派生）：

```text
frame-layout label = (append fun-label '(frame-layout))
code-desc label    = (append fun-label '(code-desc))
live-map label     = (append fun-label '(live-map) (list point-label))
point label        = (append fun-label (list point-label))   ; 代码地址标签
```

---

## 5. rodata/二进制编码（GC/运行时消费）

所有描述符放在 data/rodata 段，不包含指向可移动 scheme heap 对象的裸指针；
其中只有代码/描述符标签地址（链接期常量）。字节序沿用 RISC-V little-endian，
每个字段 8B。

### 5.1 frame-layout 数据

```text
frame-layout:
  +0   size (bytes)
  +8   align
  +16  header (16)
  +24  n-param (total param slots = 用户参数 + 隐藏 env 参数)
  +32  n-slots
  +40  params: n-param 条，每条 4 words:
         offset, kind-code, width, align
  然后 slots: n-slots 条，每条 5 words:
         slot-id, offset, kind-code, width, align
```

slot kind-code 与 s-exp 的对应固定为：

```text
0 = raw    1 = value    2 = ptr
```

不变量：descriptor 中 slot 表按 slot id 升序，params 按索引升序。

### 5.2 live-map 数据

```text
live-map:
  +0   frame-layout offset relative to this live-map label
  +8   frame-size (bytes)
  +16  n-slots
  +24  n-mask-words
  +32  mask words (每个 64-bit little-endian，word j 的 bit k = slot 64*j+k)
```

- mask 只覆盖 `n-mask-words = ceil(n-slots/64)` 个字；
- s-exp 中的 core bitset 是 32-bit words；二进制编码时把相邻两个 32-bit word
  拼成一个 64-bit word（低位在前），不足补 0；
- GC 扫描：按 live-map 指向的 frame-layout 取 slot kind；只扫 mask bit=1 且
  kind=value/ptr 的槽。raw 槽即便 mask 意外置位也跳过；mask=0 的死槽完全跳过。

### 5.3 code-desc 数据

```text
code-desc:
  +0   entry code offset relative to this code-desc label
  +8   frame-size
  +16  frame-layout offset relative to this code-desc label
  +24  n-param (user param slots：fixed=arity，rest=required+1)
  +32  n-env (hidden closure free params)
  +40  arity-flags (raw：0=fixed，1=rest)
  +48  required-arity (raw：fixed=arity，rest=required 个数)
  +56  n-live-maps
  +64  live-map table: n-live-maps 条，每条 2 words:
         point code offset relative to code-desc,
         live-map offset relative to code-desc
```

### 5.3.1 case-desc 数据

```text
case-desc (label = case-label + '(case-desc)):
  +0   n-clauses
  +8   entries: n-clauses 条，每条 3 words（24B）:
         +0 min-arity (raw；fixed=精确 arity，rest=required 个数)
         +8 flags (raw；0=fixed，1=rest)
         +16 clause code-desc relative offset（相对 case-desc 标签）
```

- entries 按 clause 源码顺序排列，保留“第一个匹配 clause 生效”语义；
- fixed entry 匹配 `nargs == min-arity`；rest entry 匹配 `nargs >= min-arity`；
- 无 clause 的 `(case-lambda)` 指向共享空 descriptor
  `scheme-empty-case-desc`（`+0 = 0`），任何调用 trap；
- `case-desc` 是纯 rodata，不包含堆指针；GC 不扫描它。

### 5.3.2 app 参数槽偏移表

```text
app-args (label = fun-label + 'app-args + ret-label):
  +0   nargs
  +8   nargs 个 8B caller frame slot offset（相对 caller SFP，按调用实参顺序）
```

- 仅 scheme dynamic `app` call site 发射；lowering 保证 app 的 rator/实参都是
  frame slot；
- rest clause 路径用该表按运行时 `required-arity` 访问 caller 实参槽。

### 5.4 scheme-code-map

```text
scheme-code-map: (global data label)
  +0   n-entries
  +8   entries: n-entries 条，每条 2 words:
         point code offset relative to scheme-code-map label,
         live-map offset relative to scheme-code-map label
```

- 所有内部代码/数据指针都为 base-relative 偏移（RISC-V image 可由
  `la` PC-relative 得到 label 实际地址后再加偏移），不依赖镜像加载基址；
- 条目按发射顺序/标签确定性排列（同一函数内按块/指令顺序，函数按 module
  `funs` 顺序）；
- v1 GC 查找采用**线性精确匹配**：给定返回地址 `ret`，找 `address == ret`
  的条目并取 live-map 地址；不靠地址范围猜、不做保守近似；
- 后续可把同一表按地址排序改为二分查找，不改变语义。

### 5.4.1 scheme-global-roots

```text
scheme-global-roots:
  +0   n-globals
  +8   global cell offsets (每个 8B，相对 scheme-global-roots label)
```

- 每个 global cell 是 8B `value` 槽（包括模块 globals、隐藏复合常量 globals、
  `(%scheme-runtime symbol-intern-table)`、control globals）；GC 读取 cell、
  按 value 规则追踪并写回；
- 全局 cell 本身在 data 段原地不动，表中只存标签差偏移，保证镜像位置无关。

### 5.5 帧内不变量

- 帧内只有 `SFP[0]`、`SFP[1]` 和槽；**不存 frame-layout/live-map/code-desc 指针**；
- 扫描当前活跃段时：
  - 每个非顶层帧用 `SFP[0]` 返回地址在 `scheme-code-map` 查 return-point
    live-map；
  - 顶层活跃帧使用当前 safepoint 的 live-map（由分配慢路径/边界保存的当前
    safepoint 地址查找）；
  - 冻结 continuation 顶层帧使用 continuation 的 resume 点 live-map；
  - 帧按 live-map 对应 frame-size 连续步进；
- `scheme-code-map` 只在只读数据中，不可变。

---

## 6. live-map 计算算法（后端）

`frame` pass 在 materialize 之后收到 final scheme fun（无 vreg）：

1. 用 `build-cfg` 构造 CFG；
2. 对 final 指令做**槽级** use/def 分析：
   - `load` 以 slot operand 为地址 → 读该槽；
   - `store` 以 slot operand 为地址 → 写该槽；其 value operand 若为 slot → 读；
   - `call`/`call-ptr`/`app`/`tailcall*`/`ret`/`global-set` 等 `mem-value` 位置的
     slot 操作数 → 读（`call`/`app` 的 dst 若为 slot → 写）；
   - `const`/`mov` 等的 `dst-mem` 为 slot → 写；`value`/`target` 为 slot → 读；
   - `lea` 的 slot 基址是取地址，不作为值 liveness 读写（v1 scheme 不逃逸栈槽）；
   - `asm` 在 scheme v1 只出现 raw 操作，不产生槽级读写；
3. 标准 backward dataflow 求每块 live-in/live-out；再按块内反向 fold 得到每个
   位置的 live-after 槽集合；
4. 对每个 `safepoint`：`live-after(safepoint)` 过滤掉 kind 非 value/ptr 的槽
   生成 s-exp live-map；
5. 对每个 `call`/`call-ptr`/`app`：`live-after(call) \ write-slots(call)`
   过滤后生成 return-point live-map；
6. live-map 的 label 使用对应 point label；frame-map 条目附带全部 live-map
   与 code-desc。

约束：live-map 计算不改变指令、不依赖 vreg 分配，只依赖 final IR 中显式槽
读写；因此 dead store 后不再读取的槽不会进入 mask，满足“死槽不保活”。

---

## 7. scheme 前端到 core IR 的载荷（v1 垂直片）

```text
source (.scm)
  -> scheme reader policy（允许 quote/quasiquote；复用共享词法/模块加载）
  -> 共享 macro frontend（scheme prelude 宏模块提供 define/let/cond/...）
  -> macro-module
  -> declare   -> scheme-declarations
  -> parse     -> scheme-module（raw AST，名字已解析成 key，无 scope）
  -> lower     -> core-module（scheme fun + scheme 槽 kind + safepoint）
  -> shared backend flow（verify/dce/cfg/liveness/weights/interference/
                          allocate/spill/spill-plan/materialize）
  -> frame（scheme frame-layout + slot liveness/live-map + code-desc）
  -> emit  （16B 帧头、scheme call/return、元数据 rodata + code-map）
  -> image
```

当前已实现语言子集与运行时切面（S1–S7 主体已落地；后续项见 `scheme-v1.md` §6）：

- 模块级 `define` 函数（`lambda` 固定 arity）与常量全局；
- 表达式：立即数字面量、变量引用、`quote`/字面量 `s-const` 复合常量隐藏
  global 引用（symbol/string/bytes/vector/pair/嵌套 immediate）、
  `string->symbol`、`memq`/`memv`/`member`、`%append2`、
  `if`、`begin`、`set!`（局部/全局）、`#%app` 直接/动态调用、`lambda`
  闭包、prelude 宏展开出的 `let`/`cond`/`when`/`unless`/`and`/`or`；
- 精确整数与 hash 原语：`+ - * quotient remainder modulo = < > <= >= zero?
  positive? negative? even? odd? abs min max add1 sub1 number? integer?
  exact-integer? fixnum? bignum?`、安全 `fx*`、`eqv?`/`equal?`，以及
  `make-hash`/`hasheq`/`hasheqv`/`make-immutable-hash*`、`hash`/`hasheq`/
  `hasheqv`、`hash-ref`/`hash-ref-key`/`hash-set!`/`hash-set`/`hash-remove!`/
  `hash-clear!`/`hash-has-key?`/`hash-length`/`hash-empty?`；box 原语
  `box`/`unbox`/`set-box!`；
- closure：flat free 值拷贝到隐藏 env 参数槽；被捕获且被 `set!` 的局部用
  box（type 8）；动态调用做 tag/type/arity 检查，失败走 `scheme-trap`；
- 每次调用/分配前发 `safepoint`；参数先落到 caller 帧槽/temp；跨世界边界用
  `boundary-call`（compiler-managed direct boundary，见 §3.1）；
- 变量/参数/临时/结果都使用显式 frame 槽（`value` 槽），vreg 只承担短生命期
  计算；这样 slot liveness 直接对应 GC 根；
- scheme 栈与 GC 堆分离：固定单栈由 `world_init` 拆成 A/B 两个可搬移栈块
  （`scheme-seg-arena`，GC 在二者间整体搬移帧区）；堆对象从两块 semispace
  (`scheme-heap-a/b`) 分配，`x26/x25` 是当前 from-space 的 `ap/lim`；GC 精确
  扫描 closure/box/record/hash/prompt/continuation/winder/mark 对象、固定活动栈
  （当前 safepoint + `scheme-code-map` live-map）、continuation 指向的有界帧切片
  snapshot（按 raw `stack` 指针专门扫描）和 module globals（含隐藏常量/control
  globals）；`scheme-live-map` 存在独立 `world-context` 段；
  compiler-managed `boundary-call`（`core/boundary.rkt` + `emit/boundary.rkt`）与
  外部 `rt-abi-export`/raw 类型/GC-safe 分类已接入；完整 capture/abort/resume
  语义按 `scheme-v1.md` 以有界帧切片 snapshot 实现；
- continuation/marks/winders 已实现，不改变 frame/live-map/code-map 协议；
  record 类型 12 与 user `>=32` 全字段 value 扫描，v1 无运行时 type-desc 表。

---

## 8. 不变量（scheme core IR）

| ID | 不变量 |
|---|---|
| SCI1 | scheme core module 复用 `(module path globals funs)`；scheme fun 是带可选 `(scheme ...)` 尾字段的 `(fun ...)`，rt fun 形状不变 |
| SCI2 | scheme 槽 kind 只有 `raw/value/ptr`；参数槽都是 8B `value`；帧头 16B |
| SCI3 | 帧内不存 layout/live-map/code-desc 指针；`SFP[1]` 是父帧偏移 |
| SCI4 | 每个 safepoint/call return point 有代码侧 live-map；live-map 精确到位图，raw/死槽永不置位 |
| SCI5 | live-map 在 materialize 后的 final IR 上按槽级 liveness 计算，不依赖保守扫描 |
| SCI6 | frame-layout/live-map/code-desc/code-map 都是确定性可打印 s-exp 源与确定性 rodata 编码；顺序不依赖 hash 遍历 |
| SCI7 | 代码地址到 live-map 的映射只经 `scheme-code-map` 精确匹配；v1 线性查找，语义不做地址范围猜测；continuation `resume-addr` 必须映射到有效 live-map |
| SCI8 | safepoint 是 liveness barrier；跨 safepoint 活的 vreg 落在帧槽 home，寄存器不是 GC root |
| SCI9 | 所有阶段数据可打印 s-exp；pass 纯函数；无隐藏可变全局状态 |
| SCI10 | rt 与 scheme 共用后端流水线，按 `frame-layout.header`/fun 元数据分支；不引入第二套 MIR/后端；跨世界调用统一走 `boundary-call` 指令，由 scheme 编译器按 rt ABI 直建帧并管理世界切换 |
