# scheme consumer 总体设计（基于 rt）

> 状态：设计稿 + v1 与已声明扩展已实现（对象/record/hash、精确 GC、compiler-managed
> boundary、双 world/linker、固定单栈与可搬移帧、有界 continuation）+
> **第一版整体设计冻结见 `scheme-v1.md`**。目标位置是
> `compiler/lang/scheme/`、`compiler/core/` 的 scheme 扩展和 `runtime/` 的
> scheme 运行时。当前已落地：独立 scheme reader、declare/parse/closure/lower
> （含多模块 value/type require/provide、模块 init/`__scheme-start`、函数值/
> primitive 一等值、TCO）、2 字帧头 call/return/overflow/underflow、精确
> live-map/frame-layout/code-desc/code-map rodata、closure/box、pair/list/vector/
> string/bytevector/symbol/record/bignum/hash、复合常量与 quasiquote、精确 STW
> semispace copying GC（对象/活动栈 A/B 栈块/全局根/有界 snapshot 扫描）、
> prompt/abort/composable/call-cc/call-ec、marks/winders 与有界帧切片 snapshot；
> compiler-managed scheme→rt `boundary-call`（per-call `boundary-state` + `x22 ctx`
> + 外部 `rt-abi-export`）与独立 world-artifact/section linker/`__init` 已接入并有
> QEMU 测试；snapshot 池化/压缩、多进程/REPL/更多数值塔与 prelude 待后续。
> 第一版机器/边界/栈/continuation/GC 具体冻结（分别编译再组合、rt `__init`、
> 独立 section、compiler-managed direct boundary、固定单栈、有界帧切片 snapshot、
> 严格精确 GC）以 `scheme-v1.md` 为准；core IR 契约见 `scheme-core-ir.md`。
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

scheme 的定位必须是：

```text
rt      = 无 GC、静态类型、raw 系统语言 / 运行时实现语言
scheme  = 独立的 language consumer：tagged value、闭包、移动 GC、
          以有界（delimited）延续为基础的控制
二者共享前端基础设施、core IR/后端骨架、帧/栈机器协议；
不共享栈实例、堆、GC 视图和语言前端；第一版各 section 独立不合并。
```

已经具备的地基：

- 宏前端：reader core / syntax / scope / hygiene / phase / module graph /
  macro-program 已有独立、可复用的实现（Racket 风格 scope/hygiene 模型）；
- rt 前端：证明 `declare -> parse -> check -> optimize -> storage -> lower`
  的纯 pass、可打印 s-exp、显式 state、诊断短路模式可行；
- core 后端：verify/dce/cfg/liveness/weights/interference/allocate/spill/
  spill-plan/materialize/frame/emit/relax/image 已落地；
- 机器层：固定角色寄存器、24B rt 帧头、caller 建帧、纯栈传参、tailcall、
  inline asm 已有实现；scheme 帧头按本文 §2 独立为 16B（2 字：返回地址 + 父帧
  偏移）+ 代码侧 live-map/frame-layout；v1 冻结为固定单栈 + 溢出停机；
- 运行时地基：`mem`、`alloc`、对象头编解码、boot/arena 已有最小实现；
- 语言/ABI/GC/运行时：`scheme-syntax.md` 固定 Racket 风格语言核心与 13 个
  core forms；`scheme-control.md` 固定 Racket prompt/delimited continuation /
  marks/winders 模型；`scheme-abi.md`、`scheme-gc.md` 给出 2 字帧头、代码侧
  live-map、精确 GC 与 semispace copying 方向；`scheme-runtime.md`/`scheme-v1.md`
  冻结 v1 固定单栈 + 有界帧切片 snapshot 捕获恢复 + snapshot/活动栈精确扫描结构
  （Chez 多段栈 split 作为后续演进）。

当前已落地 **scheme 语言/consumer 这一层**：表面语法、前端 pass 划分、
scheme core IR 形状、与共享后端的接缝、运行时原语目录，以及 scheme/rt
两个世界的切换协议；仍待后续的项见 `scheme-v1.md` §6 与根 README 状态。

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
一个地址空间（独立 section，首版不合并）
├─ rt world
│    raw 3 字帧（SFP[0] 返回地址、SFP[1]=0 no-scan、SFP[2] 父帧偏移）
│    固定单栈 rt-stack + rt-arena（x25/x26 = lim/ap raw bump arena）
│    无 GC 视图；rt 全局/栈帧不保存 scheme 对象
├─ scheme world
│     tagged value 2 字帧（SFP[0] 返回地址、SFP[1] 父帧偏移）
│     帧内无 layout 指针；槽 kind 在代码侧 frame-layout，
│     per-safepoint/return-point live-map 精确描述活槽
│     固定单栈 scheme-stack（A/B 可搬移栈块；seg/slim/sfp）
│     x25/x26 = heap lim/ap（GC semispace 分配）
│     scheme-rodata / scheme-data / heap-a/b / snapshot-arena / globals
│     GC roots：固定活动栈、continuation 有界帧切片 snapshot、globals、constants
└─ boundary sections
     world-context（独立段，192B raw context）
     boundary-args（已退役兼容区；编译器不再使用）
     world-context (192B raw 状态/GC 上下文)
     boundary-rodata（runtime-entry-desc / init-desc）
```

共享的机器协议骨架：

- 固定角色：`x27 sfp`、`x24 slim`、`x23 seg`、`x10 rv`；
- `x25/x26` 在两个世界含义不同：rt 是 raw bump arena，scheme 是 GC 分配区；
- 共享 `SFP[0]` 返回地址与段内父帧偏移的调用/返回协议；scheme 帧头压缩为
  2 字（`SFP[0]` 返回地址、`SFP[1]` 父帧偏移），rt 保持 3 字 raw 帧
  （`SFP[1]` no-scan、`SFP[2]` 父帧偏移）；
- caller 建帧、纯栈传参、callee 返回序列、段头 64B；v1 固定单栈，栈溢出打印
  `STACK OVERFLOW` 停机（多段 overflow/underflow 为后续扩展）；
- 帧内无 layout 指针；精确 live-map 在代码侧，由返回地址/当前 safepoint 索引；
- 两边的帧都不使用机器 `sp`/`ra` 做调用栈。

不共享的运行时状态：

- rt 与 scheme 各自维护自己的固定栈和 `sfp/seg/slim`；
- rt 帧 `SFP[1] = 0`（no-scan），scheme GC 只扫描 scheme 自己的固定栈/
  snapshot，不扫描 rt 栈/帧；scheme 帧的 `SFP[1]` 是父帧偏移；
- rt 的全局、栈帧、堆对象不得长期持有 scheme heap/栈指针；
- scheme 对象与 rt `val` 不是同一语义：`val` 是 opaque 8B word；scheme 的
  `value` 是带低 3 位 tag 且受 GC 扫描的对象。

### 2.2 世界上下文块与独立段

第一版冻结（详见 `scheme-v1.md §1/§3` 与 `scheme-rt-boundary.md §3`）：

- `world-context` 放在**独立 section/段**，固定 192B raw 偏移表；前 128B 保持
  RB1 前缀，尾部追加 `rt-desc`、`scheme-code-map`、`scheme-underflow-entry`、
  `scheme-global-roots`、`scheme-runtime-state`；
- v1 正式边界采用 compiler-managed direct boundary：scheme 编译器按 rt
  `frame-layout` 直接建 rt 帧并写参数槽；每个调用点在 scheme caller frame 中
  分配独立 raw `boundary-state` 保存当前 live-map/saved scheme 状态，并通过
  隐藏尾参数传给 rt 入口；`world-context` 只保存 per-process rt arena/GC 元数据；
  `boundary-args` 固定区已退役（布局保留兼容，编译器不使用）；
- rt world 与 scheme world 的 code/data/rodata/stack/heap/snapshot arena 各自
  独立 section；首版组合器不合并段，合并只作为后续优化；
- 两个世界分别编译，再由组合器按确定性 section 表组合并解析跨世界 entry 引用；
- `init` 本身是 rt 函数：boot 进入编译器生成的 `__init`，调用
  `rt_world_init(ctx, init-desc)` 与 `scheme_world_init(ctx, init-desc)`，再由
  entry dispatch 选择跳转 rt entry 或 scheme entry（常量图/module 初始化在
  scheme 世界由编译器生成的 `__scheme-start` 执行）；
- 切换世界 = 保存/恢复 `world-context` 中的两世界固定角色现场；不使用机器
  `sp`/`ra`；GC 入口通过 context 与元数据指针读取 scheme 固定活动栈/
  snapshot/global roots，不假设 rt 的 `x25/x26` 是 scheme 堆分配寄存器；
- 当前 call-site live-map 由 per-call `boundary-state+0` 携带（rt 隐藏尾参数），
  不再写入全局 `world-context.scheme-live-map`；alloc slow path 也使用
  per-call `alloc-boundary-state` + `boundary-call`；旧
  `scheme-current-live-map` data 变量已删除。

### 2.3 scheme → rt 的边界调用

只允许一个方向：`scheme -> rt`。v1 采用 compiler-managed direct boundary
（Chez 调 C 同类分工；精确协议见 `scheme-v1.md §3.5` /
`scheme-rt-boundary.md §4`）：

```text
scheme compiler (boundary-call, safepoint)
  -> 按 rt callee frame-layout 在固定 rt-stack+64 直建 24B rt 帧头并写参数槽
  -> 保存 ctx + scheme x23..x27 + return-point live-map -> per-call boundary-state
  -> 经 x22 ctx 装入 rt x23..x27；栈检查；j <rt-entry>
  -> rt 正常返回序列 jr SFP[0]（SFP[0] 就是 scheme 调用点 ret-label）
  -> ret-label 保存 rt arena 状态、恢复 scheme x23..x27（x10 保持 raw rv）
  -> 按签名把 raw rv 写回 scheme 结果槽/包装为 scheme value
```

- 边界只支持 raw 标量/地址（`boundary-call` + `boundary-entry` manifest 转换），
  不支持聚合/变长参数；tagged value 的转换/包装由 scheme 编译器按签名完成；
- rt 不构造 scheme 对象；对象由 scheme lower 产出 `alloc` + 字段 store；
- 无 `boundary-args`、无 `argc`/`scheme-resume`/`rt-rv`、无运行期 entry-desc
  解析和通用 trampoline；每调用点 64B raw `boundary-state` 存在 caller frame，
  作为 rt 边界入口的隐藏尾参数；`world-context` 是 per-process 上下文；
- 可能 GC 的调用必须在 safepoint，活值在 home 槽；GC 通过隐藏
  `boundary-state*` 读取 live-map 和 saved scheme 状态；rt 帧/rt 栈不是 GC root。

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

- `lambda`（fixed 与 dotted/bare rest formals）、`define` variadic
  global closure、flat closure、词法捕获；`case-lambda`（type 18 closure +
  `case-desc` arity dispatch，fixed 与 rest clause，caller-side rest list
  构造）；`apply`（`app-list` 按 list 动态分派，rest clause 复用 tail）；
- 词法 `set!`；被捕获且被修改的变量 lowering 成 box；
- 动态调用 `(rator rand ...)`：closure 检查、arity 检查、trap；
- `if` 的真值规则：仅 `#f` 为假；
- 单值返回，`rv` 返回；
- 值域：精确整数 fixnum/bignum（fixnum 61-bit tagged；bignum type 15、
  32-bit limbs，算术结果归一化回 fixnum；除零/安全 fixnum 溢出 trap）、
  char、boolean/immediate、pair/list、symbol、immutable string
  （utf-string/utf-string-zero）、vector、bytevector、box、record、hash
  （type 16 handle + type 17 storage；mutable/immutable，`equal?`/`eqv?`/`eq?`
  key 模式）；无 flonum/ratio/complex/fxvector；
- `define-struct`：模块级 record 类型码分配；字段全部为 tagged value；
- 分配、safepoint、GC；`value/ptr/raw` 槽分类、代码侧 `frame-layout` 与
  per-safepoint/return-point `live-map`（精确活跃性，死槽不保活）；
- 固定单栈（溢出诊断停机）、尾调用语义保留（首版可 lower 为普通 call+return，
  随后优化为原地重建/尾调用优化）；
- **Racket 风格有界延续作为基础控制原语**：prompt tag +
  `call-with-continuation-prompt` / `abort-current-continuation` /
  `call-with-composable-continuation` + continuation marks/winders；
  `call/cc`（non-composable）、`call/ec`（escape）由同一套 prompt/
  metacontinuation 机制构造，不进入 IR/ABI 独立原语（见 `scheme-control.md`）；
- `trap` 走同一 prompt/abort 机制；one-shot 标记作为优化；
- prelude 与运行时原语：谓词、pair/list、fixnum/bignum 精确整数、char、string、
  symbol、vector、bytevector、box、record、hash、过程谓词、I/O、error/trap。

明确不做（v1 非目标）：

- primitive 作为一等值/continuation apply、多值返回、`call-with-values`、
  关键字/optional 参数；
- flonum/ratio/complex/浮点寄存器类；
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
  (exports ((scheme-export-decl name space key) ...))
  (imports ((scheme-import-decl local space key kind label
                               source-path export-name) ...)))
```

多模块 value/type require/provide 投影、provider-first 拓扑分析、冲突/replace 与
core 合并见 `scheme-modules.md`。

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

scheme 额外指令/标记（当前已实现）：

```text
alloc          ; 分配对象（size/type，慢路径进入 GC helper）
app / app-list ; 动态调用（closure/case-lambda/trap/arity/建帧/apply）
tailcall / tailcall-app / tailcall-app-list ; 直接/动态/apply 尾调用
boundary-call  ; compiler-managed scheme→rt raw 调用
trap           ; fatal trap 路径
safepoint      ; 标记点；约束活值必须在 home slot，并携带 live-map
global-get/set
snapshot-capture / resume-point / resume-continuation / abort-to-prompt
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
- 复合常量图中的 Scheme 对象由编译器生成的 scheme 初始化代码（`__scheme-start`）
  构造进 scheme heap，并存入隐藏常量 globals/登记 root；rt 不构造 Scheme 对象；
- 全局槽区按 `value` 类参与 GC 根扫描；
- `static` 折叠只处理纯表达式/不可变值；不改变 trap 时机与可观察行为。

---

## 5. 运行时、ABI 与 GC 的衔接

- **控制**：`scheme-control.md` 是唯一入口：语言参考 Racket 的 prompt tag、
  continuation prompt、abort、composable/non-composable/escape、marks/winders；
  基础原语是有界 prompt/abort/capture/resume，`call/cc`/`call/ec` 由同一机制
  构造；**v1 机器实现为固定单栈 + 有界帧切片 snapshot + 顶层偏移/resume 指令点**
  （`scheme-v1.md §4`）；有匹配 prompt 的 `trap`/错误分发仍待后续（当前 fatal
  `trap` 走固定诊断）；
- **运行时**：`scheme-runtime.md` 是唯一入口：采用 SFP 低地址帧、SFP[0] 返回
  地址、2 字帧头、固定单栈+溢出停机、有界帧切片 snapshot 复制恢复、活动栈/
  snapshot 精确 GC 扫描与独立段 world context；Chez 多段栈 split/段链为后续演进；
- **ABI**：`scheme-abi.md` §2–§6 是基础；按本文 §2 增加 world context 与跨
  世界 trampoline；动态调用、栈检查、溢出、underflow、prompt/abort/resume 的
  展开由 emit/helper 负责；
- **GC**：`scheme-gc.md` §6 的精确 STW semispace Cheney copying 已落地 bring-up，
  并由 `runtime/scheme/gc.rt` 用 rt 重写验证；v1 固定双 semispace、严格精确
  判定（tag 101..111/非法 tag000/非法 ptr trap）、有界帧切片 snapshot 扫描；GC 入口
  从独立 `world-context` 段读取 `seg/sfp/ap/lim` 与元数据指针，不依赖 rt 的
  `x25/x26` 语义；
- **safepoint**：只在分配点、`#%app` 求值后跳转前、有界延续恢复点设置；
  建帧的检查→复制→推进 `sfp` 区间内没有 safepoint；捕获/恢复使用 raw 地址/
  偏移，活值是 home 槽；
- **对象**：scheme lower 生成 `alloc` + 对象头/字段 store；type-desc 是 rodata
  数据；GC 按 tag + managed heap/immobile 区判定指针，再按 type-desc 扫描；
- **段**：v1 固定单栈（scheme 活动栈 A/B 可搬移栈块，帧随块搬移）+ v1
  immobile snapshot 段，段头 64B；GC 按当前 safepoint/
  return-point `live-map` + 代码侧 `frame-layout` 扫描活槽，死槽与 raw 槽跳过；
  两世界栈/段互不可见；snapshot arena 由 GC mark/sweep 回收不可达块并维护
  free-list，真正耗尽 fatal；
- **rt 运行时**：`runtime/` 下用 rt 实现 mem/alloc/object/gc/segment/io/trap
  等 raw 原语；`runtime/README.md` 的 R1–R8 是实施顺序参考。

---

## 6. 实施阶段与验收

| 阶段 | 内容 | 验收 |
|---|---|---|
| S0 | 设计冻结：`scheme-v1.md` + 表面语法/IR/边界协议细化 | 文档评审通过；冻结独立段/rt init/上下文/固定栈/有界帧切片 snapshot |
| S1 | scheme reader policy + 共享宏前端接入 + declare/parse/static | typed/raw module golden；quote/prelude 宏展开测试 |
| S2 | scheme core IR + lower 标量/控制流/直接调用 + layout/code-desc + prompt/abort IR 骨架 | 手写 core IR golden；直接调用在 QEMU 跑通 |
| S3 | closure/box/动态 `#%app` + closure 检查/arity trap + 有界延续基础 IR | 闭包捕获、set!、错误调用 trap、prompt/abort 语义测试 |
| S4 | 独立编译再组合 + 编译器生成 rt `__init` + 独立 section 表/linker；跨世界调用使用 compiler-managed direct boundary | init 双世界启动、entry 选择、`cons`/vector/string 分配与 raw 边界调用测试 |
| S5 | 固定单栈 + 栈溢出诊断停机 + 有界帧切片 snapshot + safepoint + semispace copying GC / 严格 corruption 策略 | GC 压力/保活/死槽测试；超深栈 `STACK OVERFLOW` 诊断测试；snapshot/GC 测试 |
| S6 | prelude + 运行时原语库 + `define-struct`/record | 列表/字符串/向量/record 程序 QEMU 跑通 |
| S7 | 有界帧切片 snapshot capture/resume + Racket 风格 prompt/abort/composable/`call/cc`/`call/ec` + marks/winders；异常/trap→prompt 分发后续 | prompt tag/abort/composable 组合、`call/cc` 正常/逃逸/多次调用、`call/ec`、dynamic-wind、multi-shot 测试（对齐 Racket `demo/control.ss`） |
| S8 | REPL/调试输出；可选 C adapter 独立评估 | 端到端示例与回归集 |

每个阶段只扩展必要的 scheme 操作与 backend 切面，保持 rt 回归测试全绿；任何
新 IR/布局数据都要求 `equal?` golden 和确定性测试。

---

## 7. 第一版设计决议与后续项

### 7.1 已冻结（详见 `scheme-v1.md`）

1. **编译/链接**：两个世界分别编译，再由组合器按独立 section 表组合；首版不合并
   段；`runtime-entry-desc`/`init-desc` 确定性生成；entry 可为 rt 或 scheme 函数。
2. **init**：`__init` 是编译器生成的 rt 函数，依次调用 rt/scheme world init，再由
   entry dispatch 选择跳转；rt 与 scheme 栈/堆独立；常量图由 scheme 初始化代码构造。
3. **边界**：`world-context` 独立段（192B）只保存两世界状态/GC 元数据；
   compiler-managed `boundary-call` 按 rt frame-layout 直建 rt 帧并写参数槽；
   只传 raw 标量/地址；无 `boundary-args`/运行期 trampoline。
4. **栈**：每个世界固定单栈；scheme 活动栈 A/B 栈块可整体搬移（Chez copy_stack，
   为后续分代/可搬移函数帧保留），溢出打印 `STACK OVERFLOW` 停机；
   不做 split/扩容/多段 underflow。
5. **continuation**：从 prompt 所属完整栈帧到 top-end 的帧切片捕获到 immobile
   snapshot stack-block + off/top-off + `resume-addr` 指令点；恢复零重定位纯字节
   复制；multi-shot 复用只读 snapshot；composable 用调用者快照 C 组合；snapshot
   arena 由 GC sweep/free-list 回收不可达块，真正耗尽 fatal。
6. **GC**：固定双 semispace（默认各 64 KiB），严格精确指针判定与 corruption trap；
   record type12 与 user `>=32` 全字段 value 扫描，v1 无运行时 type-desc 表；
   复合常量由 scheme 世界初始化并由隐藏 globals 进入 roots。
7. **v1 延后与后续落地**：v1 冻结时延后 primitive 一等值/continuation apply、TCO、
   多值、多段栈 split/段切片、snapshot 池化/压缩、堆扩容/分代/弱引用、flonum/ratio/complex、
   FFI、REPL；其中 primitive 一等值/continuation apply、TCO、fixnum/bignum、
   对象/record/hash、复合常量、record/type 模块投影已落地，其余仍未实现。

### 7.2 后续设计项（不阻塞 v1 冻结）

- 后续性能/控制演进：边界 raw 类型/寄存器快速路径、code-map 二分、snapshot
  池化/压缩（不可达回收/free-list 已实现）、整栈（非有界）continuation、Chez 式
  段切片 continuation、多逻辑进程调度；
- prelude/标准库扩展、错误对象/异常协议、REPL/打印；
- 多值/关键字/optional、flonum/ratio/complex、堆扩容/分代/弱引用、FFI；
- record raw 字段/运行时 type-desc 表；submodule/动态 require、模块路径 alias 归一。

## 8. 不变量（scheme consumer）

| ID | 不变量 |
|---|---|
| SC1 | scheme 是独立 language consumer；scheme 特性不反向进入 rt 前端/lower |
| SC2 | 阶段间只交换可打印 s-exp；纯 pass、诊断数据、确定性顺序 |
| SC3 | scheme 与 rt 共享机器协议骨架，但各自拥有独立固定栈、堆、GC 视图与 section |
| SC4 | rt 帧 3 字 raw 头（`SFP[1]=0`）；scheme 帧 2 字头（返回地址 + 父帧偏移）；两套固定栈独立，scheme GC 不扫描 rt 帧；rt 不长期持有 scheme 指针/值 |
| SC5 | 跨世界只能 scheme → rt，由 scheme 编译器按 rt ABI 生成 `boundary-call` 直建 rt 帧，并在每个调用点的 frame-local `boundary-state` 中保存 live-map/ctx/saved 状态，经隐藏尾参数传 rt 入口；无 mailbox/运行期 trampoline；边界签名只含 raw 标量/地址，`val` 不跨边界 |
| SC6 | safepoint 处 value/ptr 活值必须在 home 帧槽，寄存器不是 GC root |
| SC7 | rodata 不保存指向可移动 scheme 堆对象的裸指针；复合常量图由 scheme 初始化代码构造在 heap 并登记 root |
| SC8 | GC 严格精确：只按当前 safepoint/return-point `live-map` + `frame-layout` + tag + 合法 from/to heap 区间扫描活槽；非法 tag000/101..111/ptr trap；死槽/raw 槽跳过，不保活死槽 |
| SC9 | 动态调用做 closure/arity 检查；错误经 trap 路径，不静默执行 |
| SC10 | 所有布局/类型码/编译顺序确定；相同输入产生相同 s-exp/asm 结果 |
| SC11 | 控制模型参考 Racket：prompt tag/prompt frame/abort/composable capture/marks/winders 为基础；`call/cc`/`call/ec` 由同一机制构造，不进入 IR/ABI 独立原语 |
| SC12 | scheme 运行时结构：SFP 低地址帧、2 字帧头、固定单栈+溢出停机、prompt 帧边界到 top-end 的有界帧切片 snapshot 捕获/恢复（可重入；活动 A/B 栈块可搬移，snapshot 位于 immobile arena 并由 GC sweep 回收）、活动栈/snapshot 精确 GC 扫描（Chez 多段栈 split 为后续演进）；不得退回机器栈调用约定 |
| SC13 | scheme 帧内无 layout 指针；所有 safepoint/return point 必须有代码侧 `frame-layout` + `live-map` 映射；GC/捕获恢复按 live-map 精确重建活槽 |
