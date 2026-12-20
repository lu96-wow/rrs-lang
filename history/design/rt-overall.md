# rt 重建：总体设计

> 状态：当前重建总入口，描述已落地的垂直片与明确的后续边界。
> 细稿：表面语法见 `rt-syntax.md`；前端数据见 `rt-frontend.md`；lower 见
> `rt-lower.md`；后端见 `rt-liveness-regalloc.md` 与 `rt-spill-plan.md`；
> ABI 见 `rt-abi.md`；inline asm 见 `rt-asm.md`；宏前端见 `macro-frontend.md`。
> 上一版草案 `rt-core-rebuild.md` 仅作历史参考。

---

## 0. 结论

`rt` 重建后只保留四种自己拥有的代码表示：

```text
typed AST (rt-module)
  -> core IR
  -> final core IR
  -> asm
```

syntax 来自宏前端，image 是后端产物；中途的分析数据（`cfg`、`live-info`、
`weights`、`ra-problem`、`allocation`、`spill-map`、`spill-plan`、
`frame-layout`）全部是可打印 s-exp。

### 0.1 四条总原则

1. **一个边界只出一种表示。** 不存在
   `core-expr → flow-core → flow-cfg → BIR → MIR` 这样同一条控制流被反复改写的链路。
2. **所有跨阶段数据都是 s-exp。** tagged list、symbol、integer、boolean、proper
   list；可打印、可 diff、可直接 golden。Racket struct 只允许出现在纯算法内部，
   不能成为阶段之间的契约。
3. **阶段是纯函数。** `input -> (values output diagnostics)`；状态作为显式
   accumulator 传递，不用全局 parameter、可变 hash、`set!` 累积。
4. **确定性是正确性的一部分。** 遍历顺序、id 分配、spill 选择、寄存器候选、
   section 顺序都显式固定；不依赖 hash 迭代顺序。

### 0.2 当前 rt 编译全流架构图（已落地部分）

```text
源文件 / 源字符串
  │  reader/loader：独立 rt reader（#%... 规范化；拒绝 quote）
  │    shorthand `rt` 自动包 module；require 解析为绝对 s-exp path
  │    产出：syntax 模块列表 + 依赖 + (entry-module <path>)
  ▼
syntax modules
  │  macro frontend：expand-program
  │    宏展开、宏 require/provide 投影、phase-store
  │    产出：macro-program { syntax, module-graph, macro-graph, expansion-order, phase-store }
  ▼
macro-module
  │  flow/flow.rkt + lang/rt/frontend-flow.rkt（按数据 key 编排）
  │    declare   macro-module + imports + entry-module
  │              -> rt-declarations + entry-function
  │    parse     + declarations -> raw rt-module      （键已解析；类型 #f）
  │    check     -> checked rt-module                  （类型收口；literal/place）
  │    optimize  -> typed rt-module                    （纯常量折叠/let 常量传播）
  │    storage   -> storage-plan-module                （vreg/slot/param/sret）
  │    lower     -> core-module                        （标量/控制/调用/聚合/asm）
  │                 + #%image-init（有入口模块且 image-init?）
  ▼
core-module（globals + funs；全部可打印 s-exp）
  │  core/verify.rkt：verify-core
  │  flow/flow.rkt + core/backend-flow.rkt
  │    backend-fun-flow（每函数）：
  │      verify -> dce -> cfg -> liveness -> weights -> interference
  │        -> allocate -> spill-slots -> build-spill-plan
  │        -> materialize  = final core fun（无 vreg）
  │    backend-module-flow：
  │      final-module -> frame-module -> frame-map -> emit-module
  ▼
asm（label/insn/raw；短 j/b、li、la；inline asm raw）
  │  image.rkt：make-image
  │    relax-code      : 显式 site/form 状态，j/b 单调升级为长跳转
  │    asm-upstream    : asm s-exp -> upstream item + 尺寸
  │    blockify -> validate -> layout -> check -> bind-labels -> encode -> build
  ▼
flat image（segments/symbols/bytes；boot 入口 -> #%image-init/main）
  ▼
QEMU / 硬件
```

边界与当前缺口：

- 每个 pass 都是 `input -> (values output diagnostics)`；跨阶段数据全部是
  s-exp；算法内部状态另放 accumulator，不进入契约。
- 顶层 driver 入口：`compiler/driver.rkt` 组合
  reader -> expand -> 统一 `analyze-frontend-program`（rt 入口选择、多模块
  排序、value/type import 投影、逐模块 analyze 并合并 core module）->
  `run-backend-module-flow` -> 独立 rt `world-artifact`（`rt-text`/`rt-data`/
  `rt-rodata` + `boot`/`init-desc`/固定 rt 栈与 arena section）-> section
  linker 输出 flat image；`#%image-init` 仍由 `init-desc` entry-dispatch
  进入；CLI 入口是 `compiler/main.rkt`（`racket compiler/main.rkt FILE.rt -o
  OUT.bin`，依赖文件由 require 自动加载）。
- `racket compiler FILE.rt` 不能直接运行目录；必须显式指向 `main.rkt`（或包一层
  shell 脚本）。顶层 driver 目前仍按函数顺序组合，没有把 reader/macro 阶段并入
  同一个 `flow` 对象。
- `layout-bind`/`bind-rt-entry` 消费、label space 投影、正式 code-map、
  hole/bss 段仍未接入；value/type import 投影与多模块 core 合并已接入。
- 当前切片已覆盖 lower -> core IR -> image -> QEMU；长跳转/分支松弛
  位于 backend emit 之后、upstream layout 之前，保持 image 前的 asm 数据可打印。

### 0.3 宏前端只做宏

`compiler/macro/` 是**宏前端**（原 `frontend/`），职责严格限定在语法层：

| 宏前端拥有 | 宏前端不拥有 |
|---|---|
| reader / syntax object / srcloc | value/type/label 的命名空间 |
| scope set / hygiene / introduction scope | value/type/label 的 binding identity |
| 宏展开 / 宏定义 / phase store | 语言 module interface / 导出类型 |
| 宏 require/provide / 宏依赖图 | 运行时 value/type 依赖图 |
| 把未知语言形式原样保留 | 语言属性/attribute、核心类型、函数签名、协议 |

宏前端输出 `macro-program`：

```scheme
(macro-program
  (source-order ...)
  (expansion-order ...)
  (modules
    ((path . (macro-module path lang syntax macro-bindings macro-protocol macro-interface)) ...))
  (module-graph ...)   ; shared syntax-level require/provide graph
  (macro-graph ...)    ; macro-relevance projection
  (phase-store ...))
```

- `require` / `provide` / `replace` 形式保留在 language-facing syntax；宏前端只产生
  自己的**宏投影**，不猜测其他 space。
- `syntax` 中宏已经展开，语言形式仍是 opaque syntax；语言核心（rt）从同一份
  syntax + `common/scope` 自行建立 value/type/label 环境和身份。
- phase 是命名 symbol（`runtime` / `syntax` / named-symbol），没有全局顺序；
  `for-syntax` 只是 `(for-phase syntax ...)` 的糖。
- `syntax-property` 对宏前端 opaque；`layout-bind` / `bind-rt-entry` 也是 opaque。
- 详见 `macro-frontend.md`、`module-names.md`、`module-letrec.md`。

---

## 1. 目标与非目标

### 1.1 目标

- Scheme 风格 S-expression 语法 + C 风格显式内存模型；静态强类型；
  **无闭包、无捕获、无 apply、无 case-lambda**。
- 保留纯栈/分段栈调用骨架（`sfp/seg/slim/seg-ap/seg-lim/rv`、24B 帧头、
  caller 建帧、栈传参、返回序列），并区分 rt 的静态直接调用、raw 类型和值聚合。
  rt 帧统一为 raw/no-scan 帧；`layout`/GC 扫描不属于 rt trunk。
- 每个 pass 可以单测：手写 typed AST、手写 core IR、手写 cfg/live sets。
- 宏前端、rt 前端、后端可以并行实现，只要遵守数据契约。

### 1.2 非目标（当前明确不做）

- C ABI / FFI 兼容；C 参数寄存器、C callee-save、C 栈帧；
- closure、`apply`、`case-lambda`、continuation、prompt（scheme consumer 以后再设计）；
- 浮点、向量寄存器类、多寄存器类；
- 完整 layout module / 动态链接；当前使用固定段布局；
- 完整 asm module；只做表达式级 inline `asm`；
- 语言级 GC/allocator/safepoint/root map：rt 编译器不生成，也不生成 per-frame
  `layout`；scheme↔rt 边界需要保活时走显式边界层/root table。

---

## 2. 旧实现的问题与重建取舍

| 问题 | 旧实现 | 重建后的约束 |
|---|---|---|
| 表示过多 | `core-expr → flow-core → flow-cfg → BIR → MIR` | 单 core IR；RA 只换操作数产出 final IR |
| AST 可变类型 | 先 `#f`，后原地 `set-expr-type` | raw AST 与 typed AST 分离；typed AST 所有节点类型已收口 |
| 名字解析分散 | declare/binders/parse/typecheck 各自带环境 | rt declare 建立环境与身份；parse 只做局部 binder；lower 后无名字 |
| 隐式上下文 | `current-src` parameter、可变 ctx/hash | 显式 state / 纯函数 / 数据化诊断 |
| 分配后重写 | spill 循环重新生成 vreg、重算 liveness | 一次 liveness、一次分配；spill 只离图；materialize 纯重写 |
| ABI 与 RA 耦合 | barrier/save/restore/ABI 展开 pass | call 是普通指令；call-live 强制 spill；ABI 只在 emit 展开 |
| 顺序不确定 | hash 遍历、集合遍历 | 固定 id 顺序、升序邻接、固定候选寄存器表、确定排序 |
| 存储分类混在 lower | lower 现场判断变量落点 | storage-plan 一次纯扫描；lower 只消费 plan |

保留但重新表示的结论：

- 一次 liveness、一次分配；spill 只是节点离图，不重算活集；
- 干涉边是 `defs × (live-after ∪ defs)`，不是 `defs × live-before`；
- 跨 call 存活的值在本 ABI 下必须离开寄存器；
- materialize 只做局部重写，插入的 load/store 只用物理寄存器；
- frame layout 在 materialize 之后一次定稿。

---

## 3. 设计原则

### 3.1 纯 pass 与诊断

```text
pass : input × options -> (values output (listof diagnostic))
```

- 不读全局状态，不修改输入；
- 诊断是数据：`(diagnostic kind who message srcloc form)`（见 `diagnostics.md`）；
- 只有 driver 边界把 diagnostics 变成异常；
- 需要的 "next id" 属于显式状态，随输出返回。

### 3.2 s-exp 数据

```scheme
(tag field ...)
```

- 空表 `'()`；公开数据不用 Racket vector/hash/struct；
- 节点来源用显式 `src`：`#f` 或 `(src file start end)`；
- 名字身份用 hname 的 datum 形式；不把闭包/Racket 对象放进契约；
- 每个产物可直接 `equal?` golden。

### 3.3 显式状态

lower / check / storage / allocate / spill 都用显式 accumulator 或局部纯状态；
任何中间步骤可单独断言。

### 3.4 确定性

- 列表保持源码顺序或显式排序；id 从 0 单调递增；
- 寄存器候选固定顺序；邻接表升序；victim tie-break 固定；
- block/slot/section 顺序由数据决定。

### 3.5 来源与 ABI

- reader/parse 保留 srcloc；lower 写入 core 指令；
- materialize 插入指令继承原指令 src；
- ABI 复用纯 Scheme 帧/分段栈协议，详见 `rt-abi.md` 与 `scheme-abi.md`。

---

## 4. 数据契约总表

### 4.1 rt 前端

`rt-declarations`（`declare` 输出）：

```scheme
(rt-declarations
  (path m)
  (types   ((type-decl key name type) ...))
  (funs    ((fun-decl key label ret param-types) ...))
  (globals ((global-decl key label type) ...))
  (structs ((struct-decl key size align fields) ...))
  (exports ((export name space key) ...))
  (imports ((import name space key) ...)))
```

模块实现由 `rt-module` 表示：

```scheme
(rt-module
  (path m)
  (globals ((rt-global key label type init) ...))
  (funs    ((typed-fun ...) ...)))
```

parse/check/lower 显式消费 `rt-declarations`，不把声明内容复制进 `rt-module`。

`raw/typed rt-module` 的 body 统一 AST：

```scheme
(ast tag src type field ...)
```

完整字段集、place 形状、`storage-plan-module` 见 `rt-frontend.md`。
要点：

- `raw` 的类型字段允许 `#f`；`typed` 的每个 AST/place 类型非 `#f`；
- `let` 是严格顺序绑定；block 顶部 `define-var` 是 block letrec scope；
- `storage-plan` 分类：聚合/取地址变量/聚合参数/sret 走 slot；
  标量参数 = param slot + 入口 load 成 vreg；其他 raw scalar（含 `val`）走 vreg；
- 前端类型 `char` / `string` / `bytes` / `vector` 在 lower 时投影到当前
  backend 最小类型视图（`char`→b32，`string`/`bytes`→`(ptr b8)`，
  `vector`→array）。

### 4.2 core IR

```scheme
(module path globals funs)
(global label type init)
(fun label name params ret vregs slots entry blocks src)
(param slot-id)
(vreg id type kind name key)
(slot id type kind name)
(block label instrs term src)
```

- `vregs` / `slots` 是函数内确定性清单；指令只引用 id；
- `vreg kind ∈ {param, local, temp, asm, fixed}`；
  `slot kind ∈ {param, local, aggregate, sret, spill, ptr}`；
- 每个 block 恰好一个 terminator；没有 fallthrough；
- 操作数：`(v id)`、`(s id)`、`(g label)`、`(c label)`、`(i n)`、
  final 才有 `(p preg)`；
- 指令集合：

```text
const mov binop cmp norm lea load store copy-bytes zero-bytes
global-get global-set call asm
```

- terminator：`jump` / `brz` / `brnz` / `ret` / `tailcall`；
- `load/store` offset 只能是立即数；动态地址先 `lea`/`binop`；
- slot 出现在地址位置表示帧内地址，出现在值位置表示槽读值；
- 没有 `label` 指令、没有 spill/reload 伪指令；
- core IR 不变量：id 唯一、vreg def 类型一致、每个 vreg 至少一个 def、
  `live-in(entry) = ∅`。

### 4.3 后端分析数据

按当前实现顺序，数据形状如下（详 `rt-liveness-regalloc.md`、
`rt-spill-plan.md`）：

```scheme
(live-info
  (nvregs n)
  (live-in (bits ...)) (live-out (bits ...))
  (call-live (v ...))
  (barrier-sites ((pos kind (v ...)) ...))   ; kind = call | tailcall | asm
  (dead-pure (pos ...)))

(weights
  (ref   ((v weight) ...))
  (save  ((v weight) ...))
  (moves ((v1 v2 weight) ...)))

(ra-problem
  (nvregs n) (k k) (candidates (...))
  (adj (...)) (fixed (...)) (forbidden (...))
  (forced (...)) (spillable (...)) (unspillable (...))
  (cost (...))
  (moves ((v1 v2 weight) ...)))

(allocation
  (colors ((v preg) ...)) (spilled (...)) (forced (...)) (stats ...))

(spill-map
  (slots ((slot id type kind name) ...))
  (homes ((vreg slot-id) ...))
  (remat ((vreg const-operand) ...)))

(spill-plan
  (segments ((v ((start end preg load? store?) ...)) ...))
  (stats ((segments n) (cached-vregs m))))

(frame-layout
  (size n) (align n) (header 24)
  (params ((i offset kind width align) ...))   ; kind = raw | sret
  (slots ((slot-id offset) ...)))
```

- 分析 leaf 互相不内嵌：`cfg` 独立，`live-info` 不保存 `cfg`；需要 cfg 的
  consumer 显式接收 `fun + cfg + live-info`；`spill-map` 分离槽定义与 home 映射；
- `interference` 消费 `weights`，`ra-problem.moves` 唯一表示为加权三槽；
- `call-live` 直接进入 `forced-spill`；不参与颜色竞争；
- `spill-slots` 做参数槽 home 复用、同 size/align 槽复用、const remat；
- `spill-plan` 在 barrier 之间（含有限跨线性 block）缓存 spilled vreg；
- final IR 与 core IR 同形但无 vreg；`emit` 之后只有 asm。

### 4.4 asm / image

```scheme
(asm item ...)
(item = (label L) | (insn mnemonic operands...) | raw)
```

- operand：`preg | imm | (sym label)`；
- inline asm 在 final IR 变成 `raw` item，emit 原样交给 upstream；
- image 走 refs 下 RISC-V 后端的 `core-flow`：validate → layout → check →
  bind-labels → encode → flat image；
- image 前由 `relax.rkt` 对 asm 控制转移做单调松弛：`j` -> `jump-auipc-jalr`，
  b-type -> `branch-jal` -> `branch-auipc-jalr`；site/form 状态和 `relax-info`
  都是可打印 s-exp；
- `asm-upstream.rkt` 是 asm -> upstream program item 形状与尺寸的唯一转换点；
- hole/bss/code-map/正式 boot 仍是后续工作。

---

## 5. 前端语义要点

完整表面语法与类型规则以 `rt-syntax.md` 为准。总设计层面的约束：

- **名字**：value/type/macro/label space 内部化；用户只写裸名字；模块级名字是
  letrec；冲突默认错误；`(replace ...)` 是唯一覆盖方式；hname 是唯一身份。
- **类型**：整数 width/signedness 完全一致，无隐式提升/截断；
  `addr`/`b64` 前端身份不同；`(ptr τ)` 保留 pointee；聚合按完全相同的类型
  赋值/传参/返回；`val` 只做赋值/传参/返回/tag 检查和借用。
- **控制/顺序**：`if` 三支必需并 join；`when`/`while` 结果 void；
  `return` 与当前函数返回类型一致；`let` 顺序绑定，block `define-var` 是
  block letrec；`begin` block 可含局部定义。
- **place**：`var / field / index / deref`；`field-ref` base 必须是 struct place；
  `index-ref` base 必须是 array/vector place；`deref` 取 typed ptr 或显式
  `(deref raw T)`；`get-addr` 得到 `(ptr place-type)`。
- **聚合**：`make` / `make-zero` / `array-of` / vector literal；值聚合，不进
  寄存器分配；当前前端 parse/check/storage 已支持，lower 尚未落地。
- **inline asm**：分析边界不是分配边界；`in/out/inout` 复用变量 vreg，
  `temp` 才新 vreg；`fixed-reg` 只钉 temp；效果覆盖由 asm 后端校验。

---

## 6. lower

```text
typed AST + storage-plan + rt-declarations -> core IR
```

- 输入名字已解析成 key，类型已收口，存储分类已由 storage-plan 决定；
- 内部 `lower-state` 显式携带 `next-vreg/next-slot/next-block/next-ret/
  next-const`、vregs/slots、done/current block、diagnostics；
- 控制流直接构造 block + terminator：`if`/`while`/`when`/`return` 不递归改写同一棵
  语法树；`return` 后继续在无前驱新块接收后续语句，最后 prune 不可达块；
- tail 位置把直接/`lambda-ptr` 调用降成 `tailcall`；聚合返回转发当前 sret 指针；
- block 顶部 `define-var` 先按 plan 预绑定整个 block，再按源码顺序执行
  initializer；顺序 `let` 逐项 lower init → 写位置 → 扩 env；
- literal：整数/boolean/char 为立即数；string/bytes 生成确定性 const global；
- place：var/field/index/deref 计算地址，读写走 load/store；
- inline asm：复用变量 vreg、temp 新 vreg、调用 `asm-check` 得到 reads/writes。

当前 lower 支持标量/控制/调用/global/place/顺序 let/block define-var/
char/string/bytes/asm/tailcall；聚合构造/赋值/读/传参/返回/sret、vector literal
仍报 diagnostic（见 `rt-lower.md` 与 `rt-frontend.md`）。

---

## 7. 数据与内存设计

### 7.1 类型与布局

- `struct`：自然布局，字段顺序+对齐，总大小对齐到最大 align；
- `layout-struct`：显式 size/align/offset，仍为 nominal 值聚合；
- `array`/`vector`：stride = align(sizeof elem, alignof elem)，size = stride*n；
- 聚合内禁止 `val`；
- 布局函数纯计算，struct 声明数据由 declare 提供。

### 7.2 存储与槽分类

只在 `rt storage` 做一次：

```text
aggregate / vector          -> slot(aggregate)
address-taken scalar       -> slot(local | param)
scalar param               -> param slot + entry load 成 vreg
其他 raw scalar（含 val）  -> vreg
hidden sret                -> slot(sret)，使用 hidden sret 指针参数
module global              -> global label
```

- spill 槽在分配后追加，不影响源级分类；
- 聚合槽/取地址槽不进寄存器分配；`val` 是 opaque 8 字节 raw word，可进 vreg。

### 7.3 帧区域与 no-GC 约定

- 帧头 24B：`SFP[0]` 返回地址、`SFP[1]` no-scan/reserved 标记（rt 写 0）、
  `SFP[2]` 父帧段内偏移；
- 帧内是单一 raw 槽区：参数/局部/聚合/sret/spill 槽都按自然对齐排列；
  没有 `ptr/raw/value` 分区；
- `val` 只是 opaque 8 字节 word；rt 编译器不生成 alloc/safepoint/trap，也不生成
  per-frame `layout`/`code-desc` 或 value 区初始化；
- scheme GC 不扫描 rt 帧；若未来 rt 作为 scheme runtime 被调用，跨 GC 边界的
  scheme 对象由 boundary adapter/root table/handle 显式保活；
- 可选 boundary metadata（layout/code-desc）由边界适配层生成，不是 rt 函数产物。

---

## 8. 后端

> 实现细节以 `rt-liveness-regalloc.md`、`rt-spill-plan.md` 和
> `compiler/core/README.md` 为准。

### 8.1 流水线

```text
core IR
  -> eliminate-dead-pure       迭代删除死纯指令
  -> build-cfg                 dense block id / succ / pred / rpo / depth / positions
  -> liveness                  块 live-in/out bitset + barrier sites + call-live + dead-pure
  -> compute-weights           ref/save/moves 权重（4^min(depth,5)，move weight 2）
  -> interference              defs × (live-after ∪ defs) -> ra-problem
  -> allocate                  simplify/select + forced spill + 加权 move hint
  -> spill-slots               spill-map（槽复用、parameter home、const remat）
  -> build-spill-plan          barrier-local / 线性 block 寄存器段
  -> materialize               按 plan 物化最终 IR（无 vreg）
  -> frame-module              frame-layout / frame-map（统一 raw 槽）
  -> emit-module               asm（含 call/tailcall/栈检查/overflow/underflow）
```

`compiler/core/backend-flow.rkt` 通过编译流管理层组织各 stage；
`compiler/core/pipeline.rkt` 保留 `run-backend` / `run-module-backend` 结果
视图。编译流管理层（`flow/flow.rkt`、`design/compile-flow.md`）只负责
数据 alist 与 stage 依赖/产出编排，pass 不接收 flow context、也不透传无关数据。

### 8.2 liveness 与寄存器分配

- vreg id `0..n-1` 稠密；block id 按布局稠密；指令位置扁平 `pos`；
- `live-info` 只存块级 `live-in/out`、`call-live`、`barrier-sites`、`dead-pure`，
  不内嵌 `cfg`；
  逐位置 live-before/after 由反向 fold 派生；
- `call-live(v) ⇒ forced-spill(v)`；本 ABI 无 callee-saved scratch，跨调用 live
  值在 home 槽写回/读出；
- 干涉边只来自 `defs × (live-after ∪ defs)`；同一指令的 defs 互相干涉；
- `asms` 额外用 all-asm-vregs clique 表达 fixed 活跃整个 asm；
- 分配器只消费 `ra-problem`：simplify 低度节点入栈，高压力时按
  `(cost, -degree, id)` 选 victim；select 取候选寄存器中的第一个可用色
  （优先加权 move hint）；
- 候选寄存器固定 16 个：`x8 x9 x10–x17 x18–x22 x28`；
  spill scratch `x5/x6/x7`，emitter scratch `x29/x30/x31`；
  固定 ABI 角色 `x27 sfp / x26 ap / x25 lim / x24 slim / x23 seg / x10 rv`，
  其中 `x10` 只在返回边界是 `rv`，其余时候可作普通候选寄存器。

### 8.3 spill / materialize

- `spill-map` 在分配后确定 home 槽或 remat，槽追加到 fun slots；
- `spill-plan` 在 barrier（call/tailcall/asm）之间寻找缓存段；同位置段不共用
  寄存器；不支持时退回逐次 scratch load/store；
- materialize 按 `op-schema` 的操作数角色重写；插入指令只用 preg，不产生新
  vreg；`dst-mem`/`mem-value` 的 spilled vreg 直接槽操作；
- final IR 无 vreg；frame layout 一次定稿。

### 8.4 inline asm

`rt-asm.md` 是唯一契约：

- asm 是一条 core 指令，不跨基本块；raw instrs 中操作数只能写 asm-name；
- `in/out/inout` 绑定 rt 变量已有 vreg，不做边界复制；`temp` 才新建 vreg；
- `fixed-reg` 只钉 `temp`，预着色不可 spill；
- reads/writes 由 asm-analysis 从 raw instrs 计算；effects 必须覆盖；
- liveness 直接用 `reads/writes`；interference 对所有 asm vregs 建 clique；
- materialize 把 asm-name 换成 preg，spilled 的 asm vreg 用 scratch load/store；
- emit 输出 raw item；image 透传给 upstream backend。

---

## 9. ABI 概要

### 9.1 rt ABI（`rt-abi.md`）

- 与 scheme 共享机器骨架：固定角色寄存器、24B 帧头、caller 建帧、纯栈传参、
  `SFP[0]/SFP[2]/seg` 返回、分段栈 overflow/underflow、tailcall 原地重建；
- rt 差异：rt 无 GC/闭包/高阶控制流；帧槽统一 raw；`val` 是 opaque 8 字节 word，
  可寄存器分配；编译器不生成 safepoint 或 per-frame `layout`/`code-desc`；
- rt 帧 `SFP[1]=0` 表示 raw/no-scan；scheme GC 不扫描 rt 帧，边界对象由显式
  root table/handle/adapter 管理；
- 当前落地：统一 raw frame layout、call/tailcall/栈检查/4096B 段 overflow/
  underflow smoke、固定返回序列、inline asm、聚合参数/返回/sret；
- 聚合全局初始化：读者产生 `(entry-module <module-path>)`，rt 语言核心从入口模块
  的第一个函数声明产生 `(entry-function <key> <label>)`；lower 生成 `#%image-init`
  wrapper（聚合 global init 后 tailcall 该入口函数），由 `#:image-init?` 控制是否发射；
  `emit-module-data` 发射 global storage；boot 按 `#:image-init?` 跳到 wrapper 或
  入口函数；
- 完整 scheme 边界与运行时栈段服务待实现。

### 9.2 Scheme ABI / GC（设计稿）

- `scheme-abi.md`：纯 Scheme ABI，closure 动态调用、arity 检查、safepoint、
  continuation/prompt；不引入 C ABI/C 栈；
- `scheme-gc.md`：精确、stop-the-world、单线程、semispace Cheney copying GC；
  `value`/`ptr`/`raw` 槽分类、tag + managed heap 区间判定、`type-desc` 对象扫描、
  immobile segment 栈扫描；
- 这两个文档是未来 scheme consumer 的设计，不是当前 rt 实现的一部分。

---

## 10. 验证与测试

每个边界都有 verify/测试：

| pass | 校验/测试 |
|---|---|
| `rt declare/parse/check/storage` | `tests/rt/frontend-test.rkt`；typed AST 类型收口、storage 分类 |
| `rt lower` | `tests/rt/lower-test.rkt`、`tests/core/image-qemu-test.rkt`（lower→QEMU） |
| `core verify` | block/terminator、id 唯一、vreg 类型、操作数角色、call 目标 |
| `cfg` | succ/pred 对称、rpo、dense id、positions |
| `liveness` | use/def、live-in/out、call-live、barrier-sites、dead-pure |
| `weights` | ref/save/moves 确定排序 |
| `interference` | 邻接对称/升序、forced 离图、fixed 冲突 |
| `allocate` | 每个 vreg 有颜色或 spilled；forced ⊆ spilled；不可着色诊断 |
| `spill-map` / `spill-plan` | 槽兼容/复用、segment 不跨 barrier/busy pregs |
| `materialize` / `final verify` | final IR 无 vreg、slot 有 offset、插入 src 继承 |
| `frame` / `emit` | 帧区域/参数偏移、call/tailcall 展开、返回序列、overflow/underflow |
| `image` | upstream core-flow 编码 + QEMU `OK`/`AOK`/200 层递归 |
| `asm` | `tests/core/asm-test.rkt` + `tests/rt/frontend-test.rkt` |

还要保持的测试性质：

- 数据 golden 全部 `equal?`；
- 同一输入连续运行结果相同；
- 不同 hash seed 下输出不变（id/排序/候选/scratch 固定）；
- 不可达块 prune 后仍通过 CFG/verify。

---

## 11. 文件布局与当前进度

```text
compiler/common/        ; syntax/scope/module-spec/module-graph/protocol-path
compiler/macro/         ; 宏前端：model/binding/interface/expand/host-module

compiler/lang/rt/
  reader.rkt syntax.rkt literal.rkt names.rkt errors.rkt datum.rkt
  types.rkt declare.rkt parse.rkt check.rkt storage.rkt lower.rkt frontend.rkt api.rkt

compiler/core/
  api.rkt bitset.rkt types.rkt ir.rkt schema.rkt registers.rkt
  cfg.rkt liveness.rkt dce.rkt weights.rkt interference.rkt
  allocate.rkt spill.rkt spill-plan.rkt materialize.rkt
  asm.rkt asm-analysis.rkt frame.rkt emit.rkt
  emit/{memory,ops,call}.rkt
  image.rkt boot.rkt pipeline.rkt verify.rkt riscv-api.rkt
```

实施状态：

| 阶段 | 状态 |
|---|---|
| 宏前端（M1–M6） | 已完成：`macro-program`、`module-graph`、宏投影、命名 phase、宿主模块 |
| 顶层 driver（多模块 value/type） | 已完成：`compiler/driver.rkt` + `compiler/main.rkt`；多模块 import 投影、拓扑顺序与 core 合并已接入 |
| rt 前端 `declare/parse/check/storage/lower` | 已完成单模块 v1；未接入项见 §11 |
| 后端 B1–B9 | 已完成：core IR/verify/cfg/liveness/interference/allocate/spill/materialize/frame/emit/image/boot |
| 表达式级 asm A1–A6 | 已完成并接入前端 lower |
| spill-plan / 权重 / DCE / tailcall / 栈 overflow-underflow | 已完成 |
| R7 聚合数据切面（lower/sret/init） | 已实现：聚合构造/read/赋值/if/let、按值参数复制、hidden sret 返回、聚合 global init 经 `#%image-init`；聚合 tailcall 转发 sret（保守 fallback） |
| layout-bind/bind-rt-entry、label space 投影、完整 runtime graph | 未完成（value/type import 投影已接入） |
| 长跳转/分支松弛（`relax.rkt`） | 已实现：`j` -> `jump-auipc-jalr`，b-type -> `branch-jal` -> `branch-auipc-jalr` |
| code-map、hole/bss 正式段 | 未完成 |
| 可选 scheme boundary adapter / root table | 未完成（不属于 rt trunk） |
| scheme consumer / scheme GC | 设计稿，无代码 |

---

## 12. 不变量（更新版）

| ID | 不变量 |
|---|---|
| RT1 | 宏前端只产出宏/phase 数据；不安装 value/type/label binding |
| RT2 | rt declare 建立 value/type/label 环境；parse 之后没有 scope；core IR 只含 hname/key |
| RT3 | lower 之后没有语言形式；控制流全部是 block + terminator |
| RT4 | 标量/`addr`/`(ptr τ)`/`lambda-ptr`/`val` 可进 vreg；聚合、取地址槽固定 slot |
| RT5 | 聚合不参与寄存器分配，只按完全相同类型赋值/传参/返回；`val` 是 opaque raw word |
| RT6 | load/store offset 在 core IR 中只允许立即数；动态地址先 lea/binop |
| RT7 | call/tailcall 是普通指令；clobber 通过 liveness/barrier-sites/forced spill 表达；ABI 只在 emit 展开 |
| RT8 | liveness 只算一次；allocate 不重算 liveness；spill 只让节点离图 |
| RT9 | 跨 call 的 vreg 强制 spill；不插入 save/restore；call-live 的唯一表示在 live-info |
| RT10 | materialize 不产生新 vreg、不改变块/terminator；final IR 无 vreg |
| RT11 | frame layout 在 materialize 之后一次定稿；环境槽身份稳定 |
| RT12 | 每条指令有显式 src；插入指令继承原指令 src |
| RT13 | 所有 id、颜色、spill、scratch、section、候选寄存器顺序确定 |
| RT14 | 阶段只交换可打印 s-exp；诊断是数据；只有 driver 边界抛异常 |
| RT15 | frame 区域/槽分类与 `rt-abi.md` 一致：统一 raw 槽区、24B 帧头、no-scan 标记；无 GC layout |
| RT16 | inline asm 是分析边界：in/out/inout 复用变量 vreg，fixed 只钉 temp，reads/writes 来自 raw instr 分析 |
| RT17 | core verify 要求 `live-in(entry)=∅`、vreg id 稠密、每个 vreg 有 def、block label 唯一 |
| RT18 | 每个产物可 `equal?` golden；任何阶段不依赖 hash 迭代顺序 |
