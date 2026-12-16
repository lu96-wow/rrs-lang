# scheme consumer 总体设计（基于 rt）

> 状态：设计稿 + v1 垂直片已实现（S1/S2 子集）。目标位置是
> `compiler/lang/scheme/`、`compiler/core/` 的 scheme 扩展和 `runtime/` 的
> scheme 运行时。当前已落地：scheme reader policy（quote + scheme 默认语法
> 模块）、declare/parse/lower 的 v1 子集（module/define/lambda/if/begin/let/
> set!/常量/直接调用/fixnum 原语）、scheme core IR 元数据、2 字帧头
> call/return/overflow/underflow、精确 live-map/frame-layout/code-desc/
> code-map 发射、closure/box/动态 `#%app`（tag/type/arity 检查 + trap）与 QEMU
> smoke；堆已拆为独立 stack-segment arena + GC semispace，并实现 closure/box
> 精确 STW semispace copying GC（栈段 live-map 扫描、全局根、forwarding）；
> continuation/marks/winders、扩展对象与 world-context trampoline 仍待实现。
> core IR 契约见 `scheme-core-ir.md`。
>
> 本文是 scheme consumer 的总入口。语言核心见 `scheme-syntax.md`（参考
> `refs/racket`），控制模型见 `scheme-control.md`（Racket 风格有界延续 /
> prompt，运行时借鉴 `refs/chez`，chibi 作辅助参考），运行时见
> `scheme-runtime.md`，跨世界调用/边界设计见 `scheme-rt-boundary.md`，ABI 见
> `scheme-abi.md`，GC 见 `scheme-gc.md`；rt 侧
> 既有契约见 `rt-overall.md`、`rt-abi.md`、`compile-flow.md`。冲突时：rt
> 语法/前端以 rt 文档为准，scheme 语言核心以 `scheme-syntax.md` 为准，控制以
> `scheme-control.md` 为准，机器层共享骨架以本文 §2 的边界修订为准。

---

## 0. 结论

可以现在开始 scheme 设计，但定位必须是：

```text
rt      = 无 GC、静态类型、raw 系统语言 / 运行时实现语言
scheme  = 独立的 language consumer：tagged value、闭包、移动 GC、
          以有界（delimited）延续为基础的控制
二者共享前端基础设施、core IR/后端骨架、分段栈机器协议；
不共享栈实例、堆、GC 视图和语言前端。
```

已经具备的地基：

- 宏前端：reader core / syntax / scope / hygiene / phase / module graph /
  macro-program 已有独立、可复用的实现（Racket 风格 scope/hygiene 模型）；
- rt 前端：证明 `declare -> parse -> check -> optimize -> storage -> lower`
  的纯 pass、可打印 s-exp、显式 state、诊断短路模式可行；
- core 后端：verify/dce/cfg/liveness/weights/interference/allocate/spill/
  spill-plan/materialize/frame/emit/relax/image 已落地；
- 机器层：固定角色寄存器、24B rt 帧头、caller 建帧、纯栈传参、分段栈
  overflow/underflow、tailcall、inline asm 已有实现；scheme 帧头按本文 §2
  独立为 16B（2 字：返回地址 + 父帧偏移）+ 代码侧 live-map/frame-layout；
- 运行时地基：`mem`、`alloc`、对象头编解码、boot/arena 已有最小实现；
- 语言/ABI/GC/运行时：`scheme-syntax.md` 固定 Racket 风格语言核心与 13 个
  core forms；`scheme-control.md` 固定 Racket prompt/delimited continuation /
  marks/winders 模型；`scheme-abi.md`、`scheme-gc.md` 给出 2 字帧头、代码侧
  live-map、精确 GC 与 semispace copying 方向；`scheme-runtime.md` 固定借鉴
  `refs/chez` 的堆分配分段栈/overflow/underflow/continuation 复制恢复/栈段
  精确 GC 扫描结构。

当前真正缺的是**scheme 语言/consumer 这一层**：表面语法、前端 pass 划分、
scheme core IR 形状、与共享后端的接缝、运行时原语目录，以及 scheme/rt
两个世界的切换协议。

---

## 1. 与 rt 的复用边界

| 层 | 复用方式 | 说明 |
|---|---|---|
| reader 词法/datum/模块路径/loader | 复用基础设施，单独定 scheme 表面策略 | quote/quasiquote、字符/字符串字面量、`.scm` 入口由 scheme reader policy 决定；不继承 rt 的“拒绝 quote”规则 |
| 宏前端 | 直接复用 | 通用 `expand-program`、scope/hygiene、命名 phase、module-graph、宏 require/provide；scheme 的 value/type/label 仍由 scheme 前端自己建环境 |
| 模块系统 | 复用模块身份/协议/冲突规则 | `require`/`provide`/`replace`/`rename-in` 等机制可共享；scheme 与 rt 的 profile 边界默认不互导（跨 profile 需要显式 boundary 声明） |
| rt 前端（declare/check/storage/lower） | **不复用** | rt 是静态类型 raw 语言；scheme 无静态类型、有 tagged value/closure/GC/safepoint |
| core IR 数据形态 | 复用模块/函数/块/vreg/slot 的外层形状 | scheme 增加自己的类型/槽分类、safepoint、对象与动态调用指令；不引入第二套 BIR/MIR |
| 后端算法 | 复用同一套后端流水线 | cfg/liveness/weights/interference/allocate/spill/materialize/frame/emit/relax/image 共享；liveness/safepoint/layout 处按 scheme 语义扩展 |
| ABI 机器协议 | 复用同一套骨架 | 固定寄存器角色、caller 建帧、栈传参、段头、underflow、返回跳转共享；scheme 帧头 16B（`SFP[0]` 返回地址 + `SFP[1]` 父帧偏移），rt 保留 3 字 raw 帧；**世界状态、栈实例、堆和 GC 视图独立** |
| 运行时 | rt 写 raw runtime | GC、allocator 慢路径、段分配、syscall、raw 内存操作由 rt 实现；scheme lower 负责构造 tagged 对象 |

原则：

1. **rt 不变成 scheme 的超集。** scheme 特性不反向进入 rt 前端/rt lower；
   rt 仍保持无 GC、无闭包、无 safepoint。
2. **一个边界只出一种表示。** scheme 前端输出可打印 s-exp 的 core IR，后端只
   消费这一种 IR；不存在额外的 MIR/多套中间表示。
3. **共享的是机制，不是世界状态。** 后端代码生成可共享，但 rt 帧、scheme 帧、
   scheme GC 根和两套栈链不混排。

---

## 2. 两个世界的边界（先钉死）

### 2.1 世界模型

```text
一个地址空间
├─ rt world
│    raw 3 字帧（SFP[0] 返回地址、SFP[1]=0 no-scan、SFP[2] 父帧偏移）
│    rt 自己的段链
│    x25/x26 = seg-lim / seg-ap（rt 分段栈 arena）
│    无 GC 视图；rt 全局/栈帧不保存 scheme 对象
└─ scheme world
     tagged value 2 字帧（SFP[0] 返回地址、SFP[1] 父帧偏移）
     帧内无 layout 指针；槽 kind 在代码侧 frame-layout，
     per-safepoint/return-point live-map 精确描述活槽
     scheme 自己的段链（seg/slim/sfp）
     x25/x26 = lim / ap（GC semispace 分配上限/指针）
     GC roots：scheme 段链、globals、常量图、prompt 链、root table
```

共享的机器协议骨架：

- 固定角色：`x27 sfp`、`x24 slim`、`x23 seg`、`x10 rv`；
- `x25/x26` 在两个世界含义不同：rt 是分段栈 arena，scheme 是 GC 分配区；
- 共享 `SFP[0]` 返回地址与段内父帧偏移的调用/返回协议；scheme 帧头压缩为
  2 字（`SFP[0]` 返回地址、`SFP[1]` 父帧偏移），rt 保持 3 字 raw 帧
  （`SFP[1]` no-scan、`SFP[2]` 父帧偏移）；
- caller 建帧、纯栈传参、callee 返回序列、段头 64B、overflow/underflow 协议；
- 帧内无 layout 指针；精确 live-map 在代码侧，由返回地址/当前 safepoint 索引；
- 两边的帧都不使用机器 `sp`/`ra` 做调用栈。

不共享的运行时状态：

- rt 与 scheme 各自维护自己的段链和 `sfp/seg/slim`；
- rt 帧 `SFP[1] = 0`（no-scan），scheme GC 只扫描 scheme 自己的段链，不扫描
  rt 帧；scheme 帧的 `SFP[1]` 是父帧偏移，不再充当 layout/no-scan 标记；
- rt 的全局、栈帧、堆对象不得长期持有 scheme heap/栈指针；
- scheme 对象与 rt `val` 不是同一语义：`val` 是 opaque 8B word；scheme 的
  `value` 是带低 3 位 tag 且受 GC 扫描的对象。

### 2.2 首次修订：世界上下文块

现有 `scheme-abi.md` 与 `rt-abi.md` 对 `x25/x26` 分别定义为 `lim/ap` 与
`seg-lim/seg-ap`。这不是文档冲突，而是两个独立世界的寄存器视图。为了跨世界
调用和 GC 入口，需要一个显式的 raw **world context**：

```scheme
(world-context
  (scheme (seg ptr) (slim ptr) (sfp ptr) (ap ptr) (lim ptr) ...)
  (rt     (seg ptr) (slim ptr) (sfp ptr) (arena-ap ptr) (arena-lim ptr) ...))
```

规则：

- 切换世界 = 把当前世界的固定角色状态写入 context，装入目标世界的状态；
  不使用机器 `sp`/`ra` 做跨世界调用；
- 从 scheme 进入 rt 时，scheme 侧先完成参数求值；边界只允许 raw 签名
  （标量/addr/raw struct/array），不允许 `val`/tagged scheme 值直接过界；
  scheme 侧先解 tag 成 raw，或通过显式 root/handle 传递；
- rt 不能回调 scheme，也不能长期保存 scheme 指针；rt 只在单次调用期间临时
  读/写 scheme 内存（例如 memcpy/GC 扫描）；
- **GC 入口修正**：GC 是 rt 函数，不把 scheme 的 `ap/lim` 当作 rt 自己的
  arena 寄存器使用。进入 GC 前由边界保存 scheme 寄存器到 context/root block，
  GC 通过 context 中的 raw 指针扫描 scheme 段链和堆，返回后恢复 scheme 世界
  并把新的 `ap/lim` 写回；
- scheme 的栈段与堆对 GC 是 scheme 对象/容器；rt 段链对 GC 不可见；
- 段头不增加 world 字段，因为 GC 只沿 scheme 自己的段链扫描。

### 2.3 scheme → rt 的边界调用

只允许一个方向：`scheme -> rt`。边界由 trampoline/wrapper 完成：

```text
scheme caller
  -> 参数按 raw 签名复制到 rt 帧参数槽
  -> 保存 scheme context（seg/slim/sfp/ap/lim）
  -> 装入 rt context（rt seg/slim/sfp + arena-ap/lim）
  -> 调用 rt 函数
  -> 恢复 scheme context
  -> 将 raw 返回值按需重新包装成 scheme value
```

- 边界签名只含 raw 类型；runtime primitive 的 scheme 包装由 scheme 侧代码或
  编译期内联完成；
- `runtime/README.md` 中 R1–R8 的 rt 运行时库按这个协议被 scheme 调用；
- `rt` 不构造 scheme 对象；对象由 scheme lower 产出 `alloc` + 字段 store；
- 需要跨多次分配保活 scheme 对象时，使用显式 root table/handle，不能指望
  rt 帧被 GC 扫描。

---

## 3. scheme v1 语言范围

### 3.1 表面语法与 core forms

语言核心参考 `refs/racket`：reader/宏前端沿用 Racket 风格 scope/hygiene/phase/
module 系统，语法糖全部在 prelude 宏中。详见 `scheme-syntax.md`。
scheme profile 使用 S-expression，`quote`/`quasiquote` 属于 scheme 表面语言
（这与 rt 明确不同）。展开后的表达式 core forms 维持 13 个：

```text
module
#%define-values  #%define-syntaxes  begin-for-syntax
#%app  #%datum  #%top
quote  quote-syntax
if  begin  lambda  set!
```

模块协议形式 `require/provide/replace/layout-bind` 等仍由共享模块展开层处理；
`define`/`let`/`cond`/`when`/`and`/`or`/`list`/`vector` 等是 prelude 宏，不是
编译器特殊形式。

### 3.2 v1 能力清单

- 固定 arity 的 `lambda`、flat closure、词法捕获；
- 词法 `set!`；被捕获且被修改的变量 lowering 成 box；
- 动态调用 `(rator rand ...)`：closure 检查、arity 检查、trap；
- `if` 的真值规则：仅 `#f` 为假；
- 单值返回，`rv` 返回；
- 值域：fixnum（仅整数，溢出/除零 trap）、char、boolean/immediate、
  pair/list、symbol、immutable string（utf-string/utf-string-zero）、vector、
  bytevector、box、record；无 flonum/bignum/fxvector；
- `define-struct`：模块级 record 类型码分配；字段全部为 tagged value；
- 分配、safepoint、GC；`value/ptr/raw` 槽分类、代码侧 `frame-layout` 与
  per-safepoint/return-point `live-map`（精确活跃性，死槽不保活）；
- 分段栈、overflow/underflow、尾调用（可先 lower 为普通 call+return，随后
  优化为原地重建）；
- **Racket 风格有界延续作为基础控制原语**：prompt tag +
  `call-with-continuation-prompt` / `abort-current-continuation` /
  `call-with-composable-continuation` + continuation marks/winders；
  `call/cc`（non-composable）、`call/ec`（escape）由同一套 prompt/
  metacontinuation 机制构造，不进入 IR/ABI 独立原语（见 `scheme-control.md`）；
- `trap` 走同一 prompt/abort 机制；one-shot 标记作为优化；
- prelude 与运行时原语：谓词、pair/list、fixnum、char、string、symbol、
  vector、bytevector、box、record、过程谓词、I/O、error/trap。

明确不做（v1 非目标）：

- 变参、`apply`、`case-lambda`、多值返回、`call-with-values`；
- flonum/bignum/浮点寄存器类；
- 线程、锁、并发原语；
- C ABI / FFI（将来独立 adapter，不污染 scheme ABI）；
- `define-struct` 字段的 raw 布局/未装箱聚合（以后可加，不改帧/GC 主协议）；
- 弱引用/finalizer/guardian、分代/增量 GC。

### 3.3 模块与 prelude

- 复用共享 module-graph/协议规则；模块定义是 letrec 名字环境，初始化按源码
  顺序执行；
- scheme 与 rt 默认不跨 profile require；需要调用 rt 时走显式 boundary
  声明/包装，不把 rt 源模块直接 import 成 scheme 模块；
- prelude（boot-0/boot-1 之后的普通 scheme 库）用宏展开，不获得编译器专用
  路径；`define` 等糖最终展开为上述 core forms；
- `define-struct` 的类型码与 record 描述符需要链接期/模块级确定性分配，不能
  依赖运行时 hash 遍历顺序。

---

## 4. 前端与 IR 流水线

```text
source (.scm)
  -> scheme reader policy（quote/literal/模块路径；复用词法核心）
  -> 共享宏前端 expand-program（宏/phase/hygiene；value/type 留给 scheme）
  -> macro-module
  -> scheme declare/env
       收集 module 定义/导入/导出/struct，安装 letrec 环境
       -> scheme-declarations
  -> parse
       syntax + declarations -> raw scheme-module（名字解析成 key，无 scope）
  -> check/closure-pass
       表达式类型/槽类别分析、free/mutated、boxed?、closure 转换计划
  -> static
       纯常量折叠、不可变全局/常量传播、常量图计划
  -> storage/layout-plan
       raw/ptr/value 槽分类、参数/局部/临时槽顺序、代码侧 frame-layout/code-desc
  -> lp/live-map plan（可与 liveness 合并）
       每个 safepoint/return point 的 live-map 位图、frame-size
  -> lower
       typed AST + plan -> scheme core-module（可打印 s-exp）
  -> shared backend flow
       verify -> dce -> cfg -> liveness(slots+safepoints) -> weights
       -> interference -> allocate -> spill -> spill-plan
       -> materialize -> frame(frame-layout/live-map/code-desc) -> emit
  -> image / boot
```

### 4.1 数据契约（第一版目标形状）

```scheme
(scheme-module
  (path <module-path>)
  (types ((record-type ...) ...))
  (globals ((global-decl ...) ...))
  (funs ((scheme-fun ...) ...)))

(scheme-declarations
  (path <module-path>)
  (types ...)
  (funs ...)
  (globals ...)
  (exports ...)
  (imports ...))
```

scheme core-module 复用 core 的外层形状（最终形状已冻结在 `scheme-core-ir.md`）：

```scheme
(module path globals funs)
(global label type init)          ; v1 scheme 值为 8B val 槽
(fun label name params ret vregs slots entry blocks src
     (scheme (n-param n) (flags ...)))   ; rt 函数无第 10 个字段
(block label instrs term src)
```

代码侧 `frame-layout`/`live-map`/`code-desc` 由 frame/emit 阶段从 final IR 与
槽级 liveness 生成，不占帧内字，也不改变 scheme fun 的 core 形状。

scheme 额外指令/标记（v1 已实现 `safepoint`；其余在后续阶段加入）：

```text
alloc        ; 分配对象（size/type，慢路径进入 GC helper）
closure      ; 构造 closure（code-desc + free 槽）
app          ; 动态调用（closure/trap/arity/建帧）
tailcall     ; 动态/直接尾调用
check        ; 类型/边界/immutable 检查
trap         ; 进入 trap 路径
safepoint    ; 标记点；约束活值必须在 home slot，并携带 live-map
global-get/set
box-new/box-get/box-set
prompt-push/prompt-pop
abort-to-prompt
capture-to-prompt/resume-continuation  ; kind = composable|non-composable|escape
mark-push/mark-pop                    ; continuation marks
winder-push/winder-pop                ; dynamic-wind 边界
```

约束：

- 所有阶段之间只交换可打印 s-exp；名字解析后 core IR 不含 scope；
- `value`/`ptr`/`raw` 槽类别、代码侧 `frame-layout`、per-safepoint
  `live-map`、`code-desc` 都为确定性数据；
- liveness 必须看到 safepoint 并产出精确 `live-map`：`value`/`ptr` 活值在
  safepoint 必须有帧槽 home，寄存器不是 GC root；GC 只扫描 live-map 选中的槽；
- backend 的 `allocate`/`materialize`/`emit` 不重新理解 scheme 对象；它们只消费
  IR 中显式的槽类别、`frame-layout`/`live-map` 和操作数角色；
- 现有 rt 的 IR/verify/frame 实现作为基线扩展，不按 profile 分叉第二条后端。

### 4.2 常量与全局

- rodata 只放不可变描述符（frame-layout/live-map/code-desc/type-desc/字符串静态描述等），
  **不得放指向可移动 scheme heap 的裸指针**；
- 常量图中的 Scheme 对象在启动期构造进 scheme heap，并登记为 root；
- 全局槽区按 `value` 类参与 GC 根扫描；
- `static` 折叠只处理纯表达式/不可变值；不改变 trap 时机与可观察行为。

---

## 5. 运行时、ABI 与 GC 的衔接

- **控制**：`scheme-control.md` 是唯一入口：语言参考 Racket 的 prompt tag、
  continuation prompt、abort、composable/non-composable/escape、marks/winders；
  基础原语是有界 prompt/abort/capture/resume，`call/cc`/`call/ec`/异常由同一
  机制构造，`trap` 走同一路径；
- **运行时**：`scheme-runtime.md` 是唯一入口：借鉴 `refs/chez` 的堆分配分段栈、
  SFP 低地址帧、SFP[0] 返回地址、overflow/split/underflow、continuation
  段链复制恢复、栈段 GC 扫描与 world context；
- **ABI**：`scheme-abi.md` §2–§6 是基础；按本文 §2 增加 world context 与跨
  世界 trampoline；动态调用、栈检查、溢出、underflow、prompt/abort/resume 的
  展开由 emit/helper 负责；
- **GC**：`scheme-gc.md` §6 的精确 STW semispace Cheney copying 方向已落地 v1：
  `compiler/core/emit/scheme-gc.rkt` 发射 scheme 世界内 raw asm collector，
  以 `x23/x27/x25/x26` 读取当前 scheme 栈/堆状态；后续接入 rt 运行时后，GC 入口
  按本文 §2.2 通过保存的 scheme context/root block 获取 `seg/sfp/ap/lim`，
  不假设 rt 的 `x25/x26` 就是 GC 分配寄存器；
- **safepoint**：只在分配点、`#%app` 求值后跳转前、有界延续恢复点设置；
  建帧的检查→复制→推进 `sfp` 区间内没有 safepoint；捕获/恢复使用 raw 地址/
  偏移，活值是 home 槽；
- **对象**：scheme lower 生成 `alloc` + 对象头/字段 store；type-desc 是 rodata
  数据；GC 按 tag + managed heap/immobile 区判定指针，再按 type-desc 扫描；
- **段**：scheme 段是 immobile GC 对象，段头 64B；GC 按当前 safepoint/
  return-point `live-map` + 代码侧 `frame-layout` 扫描活槽，死槽与 raw 槽跳过；
  段链与 rt 段链互不可见；
- **rt 运行时**：`runtime/` 下用 rt 实现 mem/alloc/object/gc/segment/io/trap
  等 raw 原语；`runtime/README.md` 的 R1–R8 是实施顺序参考。

---

## 6. 实施阶段与验收

| 阶段 | 内容 | 验收 |
|---|---|---|
| S0 | 设计冻结：本文 + scheme 表面语法/IR/边界协议细化 | 文档评审通过；明确 x25/x26 世界上下文与 GC 入口 |
| S1 | scheme reader policy + 共享宏前端接入 + declare/parse/static | typed/raw module golden；quote/prelude 宏展开测试 |
| S2 | scheme core IR + lower 标量/控制流/直接调用 + layout/code-desc + prompt/abort IR 骨架 | 手写 core IR golden；直接调用在 QEMU 跑通 |
| S3 | closure/box/动态 `#%app` + closure 检查/arity trap + 有界延续基础 IR | 闭包捕获、set!、错误调用 trap、prompt/abort 语义测试 |
| S4 | alloc + 对象构造 + runtime raw 原语 + scheme→rt 边界 trampoline（边界冻结见 `scheme-rt-boundary.md`，实现分 RB0–RB3） | `cons`/vector/string 分配与 raw 边界调用测试 |
| S5 | 分段栈 overflow/underflow + safepoint + semispace copying GC（v1 已实现：closure/box、精确栈/全局扫描、移动更新） | GC 压力/保活测试；小段强制溢出 QEMU 测试 |
| S6 | prelude + 运行时原语库 + `define-struct`/record | 列表/字符串/向量/record 程序 QEMU 跑通 |
| S7 | Racket 风格 prompt/abort/composable/`call/cc`/`call/ec` + marks/winders 完整实现 + trap + 尾调用优化 | prompt tag/abort/composable 组合、`call/cc` 正常/逃逸/多次调用、`call/ec`、dynamic-wind、尾递归 O(1) 测试（对齐 Racket `demo/control.ss`） |
| S8 | REPL/调试输出；可选 C adapter 独立评估 | 端到端示例与回归集 |

每个阶段只扩展必要的 scheme 操作与 backend 切面，保持 rt 回归测试全绿；任何
新 IR/布局数据都要求 `equal?` golden 和确定性测试。

---

## 7. 待决议问题

1. **world context 落点**：context 块放 rt 帧槽、静态 raw 区还是 scheme root
   block？GC 入口签名是否固定为 `(rt-fn ctx-addr -> status)`？
2. **x25/x26 是否永久复用**：保留“两个世界各自解释”的方案，还是给
   arena/GC 分配固定独立寄存器（会改变现有寄存器候选表与 ABI，需显式修订）。
3. **常量图启动**：常量 Scheme 对象何时/由谁构造（boot wrapper 还是 runtime
   init），以及 root table 的形状。
4. **type-desc 表布局**：内置类型码/用户 record 类型码如何跨模块确定性编号，
   是否允许运行期类型码与编译期 module-symbol 分离。
5. **scheme/rt 跨 profile 模块协议**：boundary 声明是模块级形式还是普通
   extern 声明；是否允许 scheme 直接 require rt 源模块。
6. **trap 策略**：无 prompt 时退出/abort 的具体路径；`error` 与 `trap` 的
   文案/对象协议。
7. **动态状态实现边界**：`dynamic-wind`/`parameterize`/continuation mark 的
   语义与 continuation 记录字段已在 `scheme-control.md` 按 Racket 固定；
   v1 实现阶段按 S7 逐步补齐 marks/winders，不改变基础 prompt/abort/composable
   协议。

---

## 8. 不变量（scheme consumer）

| ID | 不变量 |
|---|---|
| SC1 | scheme 是独立 language consumer；scheme 特性不反向进入 rt 前端/lower |
| SC2 | 阶段间只交换可打印 s-exp；纯 pass、诊断数据、确定性顺序 |
| SC3 | scheme 与 rt 共享机器协议骨架，但各自拥有独立段链、堆和 GC 视图 |
| SC4 | rt 帧 3 字 raw 头（`SFP[1]=0`）；scheme 帧 2 字头（返回地址 + 父帧偏移）；两套段链独立，scheme GC 不扫描 rt 帧；rt 不长期持有 scheme 指针/值 |
| SC5 | 跨世界只能 scheme → rt，经 world context/trampoline；边界签名只含 raw 类型，`val` 不跨边界 |
| SC6 | safepoint 处 value/ptr 活值必须在 home 帧槽，寄存器不是 GC root |
| SC7 | rodata 不保存指向可移动 scheme 堆对象的裸指针；常量图在 heap 中并登记 root |
| SC8 | GC 只按当前 safepoint/return-point `live-map` + `frame-layout` + tag + managed heap/immobile 区和 type-desc 扫描活槽；死槽/raw 槽跳过，不保活死槽 |
| SC9 | 动态调用做 closure/arity 检查；错误经 trap 路径，不静默执行 |
| SC10 | 所有布局/类型码/编译顺序确定；相同输入产生相同 s-exp/asm 结果 |
| SC11 | 控制模型参考 Racket：prompt tag/prompt frame/abort/composable capture/marks/winders 为基础；`call/cc`/`call/ec` 由同一机制构造，不进入 IR/ABI 独立原语 |
| SC12 | scheme 运行时结构借鉴 `refs/chez`：堆分配分段栈、SFP 低地址帧、overflow/split/underflow、continuation 段链恢复、栈段 GC 扫描；不得退回机器栈调用约定 |
| SC13 | scheme 帧内无 layout 指针；所有 safepoint/return point 必须有代码侧 `frame-layout` + `live-map` 映射；GC/捕获恢复按 live-map 精确重建活槽 |
