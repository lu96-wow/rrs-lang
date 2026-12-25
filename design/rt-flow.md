# rt 编译流水线与运行时设计（v1 完整设计草案）

> 状态：**完整设计草案**。表面语法以 `design/rt-syntax.md` 为唯一真源；本文件定义
> 从源码到 flat image + `rt-interface` 的完整 pass 链、数据形状、不变量与实现顺序。
>
> 旧实现和旧设计已归档在 `history/2026-12-23-pre-rt-rewrite/`；宏前端
> `compiler/{common,macro,reader,frontend}` 保留为本项目基础，不在本次重写范围内
> （除必要的 rt 协议对接/诊断适配外不重写其语义）。

---

## 0. 总览与硬不变量

### 0.1 完整流水线

```text
source text/files (.rt)
  │
  ├─ rt reader（保留的 reader/loader + 默认语法模块注入）
  │    -> syntax modules + module path + entry-module + dependencies
  │
  ├─ macro frontend（保留的 compiler/macro）
  │    -> expanded macro modules（cond/unless 与便利宏已展开）
  │       require/provide/replace 等协议形式保留给 rt declare 投影
  │
  ├─ rt declare
  │    -> declarations：
  │       bindings（value/type 空间）、struct/layout 布局、函数签名、
  │       global 类型、exports/imports、module init、entry、依赖拓扑
  │
  ├─ rt parse
  │    -> raw AST：局部绑定 local-id 已解析；节点类型未定；place/asm 形状已解析
  │
  ├─ rt check
  │    -> typed AST：所有类型收口、literal 范围检查、place/聚合/asm 检查完成
  │
  ├─ rt optimize
  │    -> optimized typed AST：纯常量折叠、不可变 let 常量传播、常函数调用折叠
  │
  ├─ rt storage
  │    -> storage-plan：vreg / slot / param / sret 分类、address-taken、dense ID
  │
  ├─ rt lower
  │    -> Core/LIR：block + vreg/slot operand + terminator；
  │       if/when/while/let/define-var/place/aggregate/asm/lambda-ptr 全部降为 LIR；
  │       生成模块 init / %rt-start / 静态数据描述；不可达块 prune
  │
  ├─ backend/rt
  │    verify -> optimize -> analyze -> liveness -> regalloc -> assign
  │      -> materialize(asm spill) -> frame -> emit
  │    -> located asm items + metadata + data/rodata/bss
  │
  ├─ rv64/image
  │    layout / relax / encode（外部 riscv-compiler 编码）
  │    -> flat image
  │
  └─ rt-interface / raw link artifact
       -> 导出函数/全局/模块 init/frame ABI/section/依赖的 raw 契约
```

### 0.2 硬不变量

1. **rt-only、RV64-only、单 hart 顺序一致**；不引入多语言 profile/shared core IR。
2. **一条 LIR 链**：typed AST → LIR → optimized LIR → located LIR → asm；不造
   MIR/Core/Final 多套 IR。
3. **单一指令分析源**：所有 LIR 指令（含 inline asm）的 uses/defs/effects/clobbers/
   fixed 由 `analyzer.rkt`（asm 由 `asm-analysis.rkt`）唯一提供；优化/活跃性/干涉/
   分配/物化共用，不在各 pass 重复写 case。
4. **无 GC/closure/continuation**：rt 帧为 raw/no-scan 帧，不生成 GC root map/
   safepoint/alloc；rt 编译器不生成自动 trap。
5. **无隐式转换**：类型检查/寄存器和 ABI 展开不得引入语法层未声明的转换；所有跨类型
   变换必须在 typed AST 中显式为转换原语。
6. **聚合不参与寄存器分配**：struct/array 值只在帧槽/全局槽/参数槽/sret 中按字节
   复制/清零；标量/addr/ptr/lambda-ptr 可进 vreg。
7. **层间数据结构化**：raw/typed AST、declarations、storage-plan、LIR、分析结果、
   metadata 全部使用 struct/variant/vector/hash/ID；打印 datum 只用于 dump/诊断/
   导出/测试，不作为 pass 输入。
8. **确定性与溯源**：dense ID、源码顺序、升序邻接、固定寄存器候选/tie-break；
   AST/place/声明/LIR 指令/合成指令/data 元数据保留 `srcloc` 或 `origin`。
9. **诊断是数据**：pass 返回 `(values output diagnostics)` 或通过 pass 局部
   diagnostic recorder 收集；用户错误不中途抛宿主异常，只有 driver/CLI 边界转异常。
10. **ABI 单一来源**：寄存器/帧/段/接口常量只在 `compiler/abi/raw.rkt` 与
    `compiler/abi/riscv64.rkt` 声明；`backend/rv64/target.rkt` 只做 profile 视图。
11. **语法真源唯一**：`design/rt-syntax.md` 冻结表面语法；实现不得在 parser/checker
    中静默新增形式或改变求值顺序。

---

## 1. 目录与职责

```text
compiler/
  common/                保留：printable/scope/phase/path/module-graph/diagnostic
  macro/                 保留：宏展开/phase/协议投影/模块图
  reader/                保留：datum/module/loader/policy
  frontend/reader.rkt    保留：语言入口选择器
  abi/
    raw.rkt              rt raw ABI 常量（帧/段/参数/接口常量唯一来源）
    riscv64.rkt          平台/寄存器/指令 profile
    layout.rkt           raw ABI facade
    api.rkt              导出统一入口
  lang/rt/
    diagnostic.rkt       结构化诊断、pass 边界收集
    types.rkt            前端类型 + core 类型投影 + 布局查询
    declarations.rkt     binding/decl/struct/field 记录
    raw-ast.rkt          raw AST/place/asm 节点
    ast.rkt              typed/optimized AST 节点
    declare.rkt          macro-module -> declarations
    parse.rkt            declarations + syntax -> raw AST
    check.rkt            raw AST -> typed AST
    optimize.rkt         typed AST 纯常量/let 常量/常函数折叠
    storage.rkt          typed AST -> storage-plan
    lower.rkt            typed AST + plan + decls -> Core/LIR
    frontend.rkt         declare/parse/check/optimize/storage/lower 编排与对外 API
    interface.rkt        rt-interface 构建
    interface-io.rkt     版本化确定性文件编解码
  backend/rt/
    ir.rkt               LIR 记录/operand/指令/terminator/global/asm desc
    verify.rkt           LIR 结构/operand/类型/def/terminator 校验
    analyzer.rkt         统一 inst-info + use/def/effects/clobbers
    asm-analysis.rkt     inline asm 方向/effects/fixed/reads/writes 校验
    optimize.rkt         常量折叠/局部传播/常量分支/死块/死纯 def
    liveness.rkt         CFG + bitset live-in/out + 指令 live 边界 + call-live
    regalloc.rkt         干涉图 + fixed precolor + Chaitin simplify/select
    assign.rkt           vreg->preg/slot + spill slot coloring + caller-save map
    materialize.rkt      asm spill bind materialization + final operand 检查
    frame.rkt            frame-layout（参数/slot offset/size/align/sret）
    emit.rkt             located LIR -> RV64 asm items/metadata/data
    compile.rkt          后端编排 facade
  backend/rv64/
    target.rkt           平台 profile/内存图/寄存器角色/emitter scratch 与 relax 预留 scratch
    frame.rkt            frame builder 契约
    metadata.rkt         code-desc/frame-layout/code-map/descriptor data
    jump.rkt             逻辑控制转移（短 branch/jal）+ 数值范围 helper
    relax.rkt            控制转移松弛层（B→branch-jal→auipc，JAL→auipc，±2GiB）
    runtime-abi.rkt      平台 boot/栈 adapter 标签契约
    asm.rkt              asm 容器
    image.rkt            校验 -> 松弛 -> 多段布局 -> flat image 适配外部编码器
  driver.rkt             source/file -> image / interface / artifact
lang-lib/
  rt-default-syntax.rt   默认语法模块：cond/unless 与便利宏
tests/
  ...                    分层测试（见 §14）
```

---

## 2. 跨 pass 数据模型与不变量

### 2.1 共同基础

- 标识符：module-path 使用 `common/path.rkt` 的 `path-value`；模块绑定使用稳定
  binding id（内部可先保留 `path__name` scoped symbol，但必须集中在 declare/ID
  层，后续可替换为稳定 ID/label chain 而不改下游 pass）。
- 局部 ID：`local-id`（整数，函数内 dense）、`field-id`/字段 key、`type-id`、
  `function-id`/`global-id`/`module-id` 均为强类型或明确命名空间记录。
- 来源：所有 AST/place/declaration/LIR 指令/asm raw instr/global/data 记录带
  `srcloc`（源位置）或 `origin`（合成来源：lower、init、descriptor、平台 adapter）。
- 诊断：

```text
diagnostic(kind, who, code, message, srcloc-or-origin, form, site)
```

  位置信息不能丢失；宏展开生成的节点继承触发 form 的 srcloc；lower 合成指令继承被
  降级 AST 节点的 origin/srcloc；frame/embed 错误指向对应函数/参数/global。

### 2.2 pass 输出契约

每个用户输入相关的 pass（declare/parse/check/optimize/storage/lower/verify/
materialize）返回 `(values output diagnostics)`；内部辅助可抛仅代表编译器内部错误的
异常（不变式破坏），但用户错误必须以 diagnostic 返回；driver 边界统一转异常/文本。
每个 pass 必须确定性：不依赖 hash 遍历顺序；集合输出按 ID/源码顺序/显式排序。

---

## 3. 保留的 reader/macro 前端边界

### 3.1 reader

- 保留的 reader/loader 负责词法、datum、`()`/`[]`/`{}`、注释、`#;`、转义符号、
  module header/简写、默认语法模块注入、相对 require 路径归一化、依赖加载和后端
  reader 诊断。
- rt 专属词法拒绝项（quote/非整数/`#%utf8/#%string/#%bytes/#%vector` 等）可在
  reader policy 或 rt parse 边界产生 diagnostic；必须保证 `quote` 等语法不会进入
  macro/declare。
- reader 输出 syntax modules（带 srcloc/scope），并把入口模块标注为
  entry-module；默认语法模块 `lang-lib/rt-default-syntax.rt` 被注入普通 rt 模块。

### 3.2 macro frontend（保留）

- 复用现有 hygiene/scope/phase/模块图/宏展开：`define-syntax`、`begin-for-syntax`、
  `syntax-rules`、`syntax-case`、`quasiquote`（宏 phase 内）、模块 letrec 宏预绑定、
  provider-first 展开、宏 require/provide 投影、`replace` 宏投影。
- 宏前端不拥有 rt value/type/label 绑定语义；它只把宏展开完，保留 `define`、
  `require`、`provide`、`replace`、`struct`、`lambda-ptr`、`entry` 等未知语言形式
  为 opaque syntax。
- `cond`/`unless` 在默认语法模块中展开为 `if`/`when`/`let`/`begin`/
  `lambda-ptr-call`；§7.3 便利宏展开为 `field-ref`/`index-ref`/`addr-of`/`set!`/
  `bitcast`/`if`/`let`/`while`/`define` 等核心形式；rt 后续 pass 不识别这些宏名。
- 宏展开产生的 `begin`/`replace` 顶层容器由 declare 归一化；宏生成的标识符已带
  hygiene 身份，不靠显示名重新绑定。

### 3.3 与 rt declare 的交界

declare 消费 macro-program 的 `macro-module` 列表与入口模块标记；按 `runtime` phase
投影 value/type label 协议，不复制宏绑定；宏 phase 的绑定不进入运行时。

---

## 4. rt declare pass

### 4.1 输入/输出

输入：macro-program（模块列表、展开后 syntax、模块图/协议投影、entry-module）。
输出（`declared-program` / `declared-module`）：

```text
declared-program(
  entry-module, entry-function?, modules[provider-first])
declared-module(
  path, init-label,
  bindings,              ; 名字空间投影后的本地/导入绑定
  types, structs,        ; type-decl / struct-decl / field-decl
  functions, globals,    ; 签名/类型/链接 label/源语法位置
  exports, imports,      ; value/type 空间导出/导入记录
  dependencies)
```

- `struct-decl`：`type-id, name, size, align, fields[(field-id, name, type, offset, srcloc)]`；
  单一 `(struct S ...)` 形式：命名字段 `(τ name)` 与无名 padding 字段 `(τ)` 按顺序
  计算偏移，可选 `(align N)` 显式指定并校验 struct 对齐；无名 padding 不产生
  field-decl。
- 函数声明：`function-id, source-name, binding-id, link-label, params[(type,id,name,srcloc)],
  ret-type, body-syntax, srcloc`。
- global 声明：`global-id, binding-id, link-label, type, init-syntax, init-kind, srcloc`；
  `init-kind = static-bytes | loader-zero | runtime-init | undefined` 在 declare/storage
  阶段确定并由 lower/emit 消费；静态物化必须满足 §9.3 的顺序保持条件。
- `lambda-ptr` 声明糖展开为 global 声明 + `(lambda-ptr-ref target)` 初始化表达式；
  目标函数必须已声明（模块 letrec 可前向，解析后校验）。
- `entry`：按语法 §2.6 决定 `entry-function`；必须存在且无参数。

### 4.2 协议与错误

- `require` 投影 value/type 绑定；导入是 alias 指向 provider 身份；不复制函数体/struct
  布局；跨模块类型/布局查询 provider 的 declarations。v1 的 `label` 空间在协议中保留
  但 declare 不生成/投影 label 绑定，相关未定义引用按诊断处理。
- `provide` 投影 value/type；`struct-out S` 导出 type 绑定；冲突导出/导入诊断。
- `replace` 替换同 phase/同 space/同本地名字的绑定/定义/导出；被替换项从有效表移除；
  不允许多个冲突定义静默覆盖。
- 模块图按 runtime value/type 依赖做 provider-first 拓扑；循环依赖报诊断。
- 模块级名字全部 letrec 预绑定（函数/全局/类型/宏投影结果）；初始化顺序不在 declare
  重排（按源码/模块拓扑在 lower/init 保持）。

### 4.3 绑定身份与 label

- 绑定 id 与 label 生成规则集中在本 pass：函数入口 `rt_fn_<binding-id>`、全局
  `(rt_global <binding-id>)`、模块 init `rt_module_init_<path-id>`、call descriptor
  `rt_call_desc_<function-id>`；输出确定、可复现。
- `path__name` scoped symbol 仅作为当前实现的 binding-id 编码；下游只认 ID/label，
  不按显示名查找。

---

## 5. rt parse pass

### 5.1 输入/输出

输入：declared-program + 每模块展开 syntax。输出：`raw-program`（函数 body/全局 init
为 raw AST，节点 type = #f 或仅保留已知声明类型用于定位，check 重新收口）。

### 5.2 raw AST 节点

所有节点带 `srcloc`/`origin`。核心节点集合（与 `rt-syntax.md` 对应）：

```text
raw-int(value)  raw-bool(value)
raw-var(local-id | global-ref, name)
raw-define-var(local-id, type, init-or-#f)        ; block 内 define
raw-set(place, rhs)
raw-if(test, then, else)
raw-when(test, body-block)
raw-while(test, body-block)
raw-block(exprs)                                  ; begin/函数体/let/when/while body 统一
raw-let(bindings[(local-id, type, init)], body-block)
raw-return(value-or-#f)
raw-call(callee-function-id, args)
raw-call-ptr(target-expr, args)
raw-lambda-ptr-ref(function-id)
raw-prim(op, operands)                            ; operands 含 expr/type/field-key 变体
raw-read(place)
raw-addr-of(place)
raw-make(struct-type-id, fields[(field-name, expr)])
raw-zero(type)
raw-array-of(elem-type, elems)
raw-asm(binding/fixed/effects/instrs)
```

place 变体：

```text
place-var(local-id | global-ref, type? , srcloc)
place-field(base-place, field-name, srcloc)
place-index(base-place, index-expr, srcloc)
place-deref(ptr-expr, explicit-type-or-#f, raw?, srcloc)
```

- 表面对应：`(field-ref p f)` -> `raw-read(place-field...)` 或作为 `place` 存入
  `set!`/`addr-of`；`(index-ref ...)`/`(deref ...)` 同理。`cond` 已被宏展开，不在
  raw AST。
- `(define ...)` 在 block 内归一化到 `raw-define-var`；模块级函数/global 在 declare
  处理，不进入函数 body AST。
- `(define (lambda-ptr ...))` 糖已在 declare 展开为 global + init。
- primitive 操作数中类型实参（`truncate`/`load`/`size` 等）使用 `type-operand`；
  raw AST 中 `make`/`field-ref`/`offsetof` 的字段保留 `field-name`，到 check 阶段
  根据 base/owner struct 类型解析为 `field-id` 并诊断不存在/重复/歧义（parse 不做
  需要表达式类型才能完成的字段解析）。
- 局部绑定：参数、let、block define-var 分配 dense local-id；遮蔽产生新 id；AST 引用
  只保存 id；源名只用于诊断。`raw-call` 目标解析为函数绑定 id；未绑定/函数当变量/
  变量当函数调用均诊断。
- `asm`：parse 解析 bind 条目的变量解析、temp 类型、fixed-reg 名称规范化、effects
  token 校验、raw instr 形状；不计算 uses/defs（check 校验类型/方向，后端 asm-analysis
  计算 reads/writes）。

### 5.3 求值顺序保留

parse 不重排表达式/实参/字段/元素；所有 surface 顺序信息保留到 check/lower。

---

## 6. rt check pass

### 6.1 输入/输出

输入 raw-program + declarations；输出 typed-program（immutable typed AST，所有节点
类型非 `#f`，无 ivar）。

typed AST 与 raw AST 同 tag，但节点带收口后的 `type`（以及 place type；`rt-prim` 带
解析后的操作类型；`define-var` 节点 type=void、绑定类型在 btype 字段）。typed `call`
保留 callee function-id；`call-ptr` 保留运行期 target 表达式及静态签名结果类型；
`lambda-ptr-ref` 带目标函数签名类型。

### 6.2 类型检查算法

1. **字面量**：整数 fresh ivar；`bool` 为 bool；在 expected/context 中统一；
   finalize 后未约束默认 `s64`；逐 literal 按具体类型范围检查。
2. **变量/global**：查 local/global 类型；不在环境报 unbound；引用身份必须是解析后的
   id，不按名字重查。
3. **原语**：
   - 算术/位/比较/布尔按 `rt-syntax.md §5.14` 的可变参数 arity class（fold-left/
     chain/all-equal/fixed）检查：所有操作数同型、结果类型/规范化类型记录在 typed
     `rt-prim`；
   - 转换/指针/内存/查询按固定规则；类型参数/字段参数不当作表达式检查；
   - `load/store`、`ptr-*`、`deref`/`addr-of` 的类型规则逐项实现；`load bool` 读非
     0/1 字节为 UB，`b8->bool` bitcast 禁止；asm out/inout 的规范表示约束由后端
     按同一规则校验/诊断；
   - 所有原语实参从左到右保持源码顺序；不短路。
4. **控制/绑定**：
   - `if` test=bool；分支 join 同型/never 吸收/void 不混合；
   - `when`/`while` test=bool；while literal `#t` 类型为 never；
   - block/let/return/never 规则；`return` 匹配当前函数 ret；
   - `let` 顺序扫描，init 只看到前面绑定；block define-var 先预绑定整个 block 的名字，
     initializer 按源码位置检查；
   - `make` 字段覆盖/无重复/字段类型匹配；`make-zero` 只接受聚合；
     `array-of` 元素统一到声明 elem 类型且 n>=1；字段名在此阶段解析为 field-id。
5. **place**：
   - field base 必须 struct place；按 base 类型解析 field-name -> field-id 并检查存在/类型一致；
   - index base 必须 array place；index 收口 b64；
   - deref 类型规则；addr-of 结果 `(ptr place-type)`，标量地址被取址的记录提交给
     storage-plan（也可以在 storage 重新扫描，check 可计算 facts）；
   - 读 place 归一化 read；写 set! 类型完全相同；聚合赋值要求同型。
6. **调用**：
   - 直接调用 callee 签名参数/返回匹配；
   - `lambda-ptr-ref` 目标函数存在并得到签名；
   - `lambda-ptr-call` 目标类型是 `(lambda-ptr (τ...) ret)`，实参逐个匹配，结果 ret；
   - 聚合参数/返回类型按 nominal/array 完全匹配。
7. **asm**：
   - bind 变量必须可解析且是 scalar vreg 可表示类型；temp 显式类型合法；
     fixed-reg 合法/不重复/不钉 x0/只钉 temp；effects token 合法；raw 指令形状/操作数
     基本合法（具体 reads/writes/effect 覆盖由后端 asm-analysis 在 lower 后验证，或
     check 复用同一分析器并在前端报告）。前端与后端必须使用同一 asm 规则表，避免
     两套校验不一致。
8. **finalize**：递归把 ivar 解析为具体类型/默认 s64；检查合法类型；输出 typed AST；
   错误全部形成 diagnostic。

### 6.3 穷尽性

check/storage/optimize/lower 对核心 tag/place/asm 变体必须显式穷尽 dispatch；未知/
未处理节点产生内部错误或诊断，绝不静默 `else` 丢弃。

---

## 7. rt optimize pass（前端）

输入/输出：typed AST -> optimized typed AST（同形状）。

规则（迭代到不动点，保持语义边界）：

1. 纯常量原语折叠：整数/布尔算术/位/比较/逻辑（含可变参数折叠为完整常量）、
   `truncate/zext/sext/bitcast`（可证明常量时）、`sizeof/alignof/offsetof/array-bytes`；
   `load/store`/place/set!/call/asm/可能有副作用的不折叠；除零不折叠（literal 除零
   可诊断）；移位按目标类型宽度掩码后的计数折叠（所有整数移位均有确定语义）。
2. 不可变 let 常量传播：仅当 let 绑定是标量/raw、初值为常量、且绑定从未被 `set!`/
   `addr-of`/asm out/inout 写入时，将读取替换为常量；不能跨越可能改变它的 barrier。
3. 常函数识别与调用折叠：无副作用、静态确定返回标量常量、参数未被使用/无内存/call/
   asm/place 读写的函数可标记 constness；实参均常量时折叠调用；迭代到不动点；
   具备 call/asm/memory/除零等不确定性时不折叠；跨模块 constness 可合成。
4. 常量 bool test 收口：将可证明为 `#t/#f` 的 `if`/`when`/`while` test 替换为 bool
   literal，供 lower 做无条件 jump/prune；不在 optimize 中删除分支控制结构本身
   （控制结构统一由 lower 处理，避免两处维护控制流规则）。
5. 不重排任何有副作用求值；所有替换保持 srcloc/origin；数值折叠按目标类型宽度回绕，
   除法/余数按类型分派，移位按宽度掩码。

优化输出仍可交给 storage/lower；不生成 Core/LIR 指令。

---

## 8. rt storage pass

### 8.1 输入/输出

输入：optimized typed AST + declarations；输出每函数 `storage-plan`：

```text
storage-plan-function(
  vregs:   plan-vreg(id, ref, type, kind=param|local|sret-ptr?, name)
  slots:   plan-slot(id, ref, kind=param|local|aggregate|sret, type, name)
  params:  plan-param(index, ref/param-id, slot-id, type)
  address-taken: local-id/global-ref 集合
)
```

- ID 在函数内 dense：vreg id `0..nv-1`，slot id `0..ns-1`，param 按源签名顺序。
- 全局变量不占函数 slot；引用为 global label；函数参数槽是 ABI 参数区槽，plan 记录
  其 slot 与入口读取 vreg。

### 8.2 分类规则（一次扫描，纯函数）

1. 聚合类型（struct/array）的局部/let/define-var/参数 -> slot(kind aggregate/param)。
2. 被 `addr-of`/需要的 place 取地址的标量局部/参数 -> slot(kind local/param)；
   `address-taken` 通过 AST 中 `addr-of` 根变量及 `deref/place` 需要的事实收集。
3. 标量/addr/ptr/lambda-ptr：参数 -> param slot + plan-vreg（入口显式 load）；
   局部 -> vreg(kind local)。
4. 聚合返回函数 -> hidden sret 参数槽（kind=sret/param）与调用者结果临时 slot；
   plan 标记 sret 相关 slot；具体 ABI 参数槽在 frame 阶段定 offset。
5. 聚合临时值（make/read/array-of/调用结果/赋值源等）在 lower 中追加临时 slot；plan
   提供初始 source slots，lower 可在函数内追加 temp slots（保持 dense 确定性顺序）。
6. asm in/out/inout 绑定：只接受 vreg-backed 标量（全局由 lower 生成临时 vreg +
   global-load/store）；绑定到 slot/aggregate/address-taken 变量在 lower 报诊断。

### 8.3 plan 校验

- 每个 source 绑定恰有一个位置；vreg 不被聚合使用；聚合不进入 vreg；参数/返回/sret
  一致；id 无洞/无重复；错误以 diagnostic 返回；输出顺序按源码声明顺序。

---

## 9. rt lower pass

### 9.1 输入与环境

输入：optimized typed AST + declarations + storage-plan + 模块 global 表。

- **扁平 env**：lower 开始为函数构建一次 `local-id -> location`（loc-vreg/loc-slot）
  以及 global/function/type/struct/field 查询；let/block 不扩展 env，只按源码顺序写
  预分配位置；block define-var 名字在入口已在 env 中。
- 类型投影：前端类型到 core/LIR 类型：
  - 标量/addr/ptr/lambda-ptr 保留宽度语义（1/2/4/8B）；
  - struct/array 聚合在 LIR 中只以 slot/地址/大小/align 表示，不作为 vreg 值；
  - `lambda-ptr` 8B raw 值（descriptor 指针）。
- 所有 lower 输出 block 必须有且仅有一个 terminator；输出前按可达性 prune 不可达
  block 并清理/重编号 block/vreg/slot（保持 dense 与确定顺序）。

### 9.2 四上下文 continuation lowering

```text
lower-expr  ast k        ; 值上下文：正常完成调用 k(operand,state)；
                         ; never/return 路径不调用 k
lower-discard ast        ; 丢弃上下文：不消费值
lower-tail ast           ; 尾位置：必须产生终止路径（ret/tailcall/...）
lower-place place k      ; 位置：计算地址/k(addr,state)，子表达式 never 不调用 k
```

- `k` 是编译期 continuation（以函数/状态传递实现）；不构造闭包、不改变 pass 契约。
- `never` 路径通过“未调用 k”表达；block/let/if/return 正确短路后续指令。
- 若一个 block 因 never 路径结束且末尾是非 terminator 指令（如调用返回 never 的
  函数/helper），lower 必须补发 `unreachable` terminator，保证每块恰有一个 terminator。
- 值结果表示：标量/addr/ptr/lambda-ptr 用 operand(vreg/imm/global? in LIR)，聚合用
  临时 slot 地址/位置描述；void 用专门 unit/无值路径，不作为真实值消费。

### 9.3 各核心形式 lowering

#### block / begin / define-var / let

- block：直接 `define-var` 已在 env 预绑定；按源码顺序执行：非最后项 `lower-discard`，
  最后项按调用者上下文（expr/discard/tail）；空 block 为 void。
- define-var：若 init 存在，`lower-expr` 求值并写入预分配位置（scalar mov/store 或
  聚合 copy-bytes）；init 省略不生成写；节点值 void。
- let：逐 binding：`lower-expr init` -> 写绑定位置 -> 后续可见；绑定位置已由 storage
  分配，顺序遮蔽用 local-id 区分；init/body never 短路不生成后续。

#### if / when / while / return

- if 值上下文：分配结果目标（标量 vreg/聚合目标槽）；test lower 到 bool；literal
  test -> 只发无条件 `jump` 到选中分支（不生成 branch），未选分支块不生成可达路径；
  非常量 -> `branch(bne test 0 then else)`；两臂 lower-expr 写同一目标后 `jump join`
  （已终止臂不补 jump）；一臂 never 不连边；两臂 never 不建可达 join；prune 删除不可达。
- if discard：不分配结果，两臂 `lower-discard`；尾上下文：两臂各自 `lower-tail`，不建
  join，两个都终止则整路径终止。
- when：test；literal `#f` 跳过 body（直接继续），literal `#t` 直线执行 body；非常量
  branch 到 body/join；body 按 discard；body 正常完成 jump join，return/never 不补
  jump；整体 void。
- while：head/test/body/end；test literal `#f` 直接到 end 不生成 body；literal `#t`
  body 后回跳 head 且无退出边（类型 never 路径，不生成可达 end）；非常量 branch
  body/end；body discard；return/never 不补回跳；仅 test 非 literal `#t` 时 end 可达
  并继续。while 结果 void（literal `#t` 为 never）。
- return：void `(return)` -> `ret`；非 void `(return e)` -> lower-expr e 到值/结果，
  聚合复制到当前 sret 指针，`ret`；若 e 是直接/间接调用且当前是尾位置，降
  `tailcall`/`tailcall-ptr`（返回聚合则转发当前 sret 指针）；return 类型 never，不
  调用 continuation。

#### 调用、lambda-ptr、尾调用

- 直接调用：callee 签名/标签从 declarations 查；实参按源码顺序 lower（标量到 vreg/
  临时槽，聚合到值槽地址/复制）；调用结果标量用新 vreg，聚合在 caller 分配结果临时
  slot 并把其地址作为 hidden sret 实参；emit `lir-call` 带参数描述与 sret。
- `lambda-ptr-ref f`：lower 为 descriptor 地址常量/global 地址（descriptor 在
  rodata 由后端根据函数 frame 布局生成）。
- `lambda-ptr-call`：lower target 表达式 + 静态签名 + 实参 + sret；emit `lir-call-ptr`；
  target 值运行时为 descriptor 指针，后端从 descriptor 读 frame-size/param offset/
  entry 做动态建帧与栈检查。
- 尾调用：`lower-tail` 中直接/间接调用 -> `tailcall`/`tailcall-ptr`；聚合返回转发
  sret；参数重叠/聚合参数由 emit 保守判定（安全原地或 fallback call+ret）；LIR 保留
  callee/signature/args/sret 信息供 emit 判定。
- 尾递归/深递归：复用当前帧/分段栈 overflow/underflow 与 ABI 一致。

#### place / read / set! / addr-of

- place 地址：
  - var：loc-slot -> `addr-of slot 0`（slot 地址用帧基址 + offset 在 emit 展开）；
    loc-vreg 标量若未被取地址不生成地址（若需要地址必已在 storage 放 slot）；
  - field：base place 地址 + 常量 field offset（可由 `addr-of`/`binop` add 生成）；
  - index：base 地址 + index * stride(elem)（index b64，乘加按 64-bit 地址算术；
    不越界检查）；
  - deref：ptr 表达式值（`(deref raw τ p)` 将 p 按 64-bit 地址使用，类型为显式 τ）。
- read 标量：load(type, dst, addr, 0)（offset 已在地址计算中）；read 聚合：分配临时
  聚合 slot，`copy-bytes(dst-slot-addr, src-addr, size)`；值复制语义。
- set!：先求 RHS（标量到值/聚合到 temp slot 地址），再 left-to-right 求 place 地址，
  标量 `store(type,value,addr,0)`，聚合 `copy-bytes(addr, rhs-temp, size)`；结果 void。
- addr-of place：返回 place 地址作为 `(ptr τ)` 值（标量已被 storage 放 slot）；全局
  地址用 global addr；不能对非 place/rvalue 取地址。
- 聚合一元读/赋值不进入 vreg；size/align/field offset 全部来自 declaration 查询。

#### 聚合构造与复制

- make：分配临时聚合 slot；`zero-bytes(slot, size)`；按字段书写顺序求值每个字段并
  写入对应 offset（标量 store / 聚合 copy-bytes）；返回临时 slot 地址。
- make-zero：分配临时聚合 slot，`zero-bytes(slot, size)`。
- array-of：分配临时数组 slot；按元素顺序求值并写入 stride 偏移（或先 zero 再写）；
  返回 slot 地址。
- 聚合参数：callee 参数 location 是 param slot；caller 调用前通过 `copy-bytes`/emit
  复制到 callee 参数区；被调修改副本不影响 caller。
- 聚合返回：函数有 hidden sret 指针参数（参数槽）；返回时 copy-bytes 到该指针；调用
  点传结果临时槽地址；不通过 rv；tailcall 转发当前 sret。
- 小聚合可选优化（按槽 load/store）在第一版可统一用 copy-bytes/zero-bytes 保证正确性；
  后续可加内联宽度复制优化，但不得改变语义。

#### 指针、内存、转换、查询

- `ptr-add/ptr-sub` -> 64-bit 地址加减（保留类型仅在前端；core/LIR 为 8B 值）；
  `ptr-diff` -> 64-bit 减法；`ptr-null` -> const 0；`ptr-null?` -> 比较 = 0。
- `load/store`：τ 决定宽度/符号 load/store；`p` 求值为地址；`off` 若为编译期常量且
  能编码为立即数则保留 offset，否则先 `addr + off` 再 offset 0；求值顺序按语法。
- `truncate/zext/sext/bitcast` -> LIR `cast` 指令，emit 按源/目标宽度做截断/规范化
  或直接 mov；`bitcast` 同宽零开销。
- 编译期查询已在 optimize/lower 折叠为 b64 immediate；若未折叠（理论上不应）lower
  也可直接计算结果。

#### asm

- 依据 env/plan 解析 bind：
  - 本地标量 vreg -> 直接复用该 vreg；
  - 全局标量 -> 生成临时 vreg：`in/inout` 前 `global-load`，`out/inout` 后
    `global-store`（不生成复制到变量槽）；
  - `temp` -> 新 vreg(kind=asm, type)；
  - 聚合/slot/取地址变量 -> diagnostic。
- fixed-reg 转成 vreg->preg fixed map；只允许 temp；
- 调用共享 asm-analysis 计算 reads/writes/effects/方向/definedness/非法指令/effects
  覆盖；生成 `lir-asm`（pre-RA 带 binds/fixed/effects/raw instrs）；
- 结果：第一个 out/inout 对应 vreg（全局绑定时为临时 vreg 的值），无 out/inout 为
  void/unit；不在边界生成隐式复制 mov；全局读写由上述显式 global-load/store 完成。

#### 全局初始化、模块 init、`%rt-start`

- 程序 globals 按声明/源码顺序列出；每个 global 有 type/size/align/section/init-kind：
  - 无 init -> loader-zero/bss（若平台不保证清零则由 boot 先清零）；
  - 显式零常量 -> loader-zero/bss；
  - 静态常量可物化进 data 仅当满足顺序保持条件：**在该 global 的源码初始化点之前，
    不存在可达的初始化表达式/调用可能读取它**（保守证明失败则不得静态物化）；静态
    字节按类型宽度小端，聚合 padding 按确定规则为零；
  - 其他（非常量表达式/聚合/指针/lambda-ptr 等，或存在前序可观察读取的常量）->
    bss/预留 slot + 运行期 module init 按源码顺序求值并写入（标量 global-store /
    聚合 copy-bytes 到全局地址）。
- 每模块生成 `rt_module_init_<path>` 函数：无参数 void；按 provider-first，模块 init
  只初始化本模块 globals；初始化表达式可调用本模块/依赖模块函数，global 名字前向
  可见；运行期语义是源码顺序写入，静态 data 物化不得改变该可观察顺序。
  （模块 init 是编译器生成的内部函数，不是 rt 默认库函数。）
- `%rt-start`：按拓扑顺序调用所有模块 init，再调用 entry；entry 返回值按 entry 的
  ABI 返回（void/raw 直接返回；聚合通过 hidden sret，由 boot/profile 预留结果槽
  传入并在返回后丢弃/处理）；入口模块 init 在 entry 前完成；所有 label 确定性生成；
  boot 在调用 `%rt-start` 前必须按契约保证 bss 零初始化。
- lambda-ptr 全局/descriptor 地址在 init 中可写 global；descriptor 本身 rodata 由 emit
  生成（entry 相对偏移/frame-size/param offsets）。

### 9.4 lower 输出与 verify 前检查

- 输出 `lir-program(entry, functions, globals)`；每个 `lir-function` 含 name、nparams、
  ret、nvregs、blocks、slots（storage-plan + 临时槽）、call-arg/sret metadata；
  blocks 中每个块以 terminator 结束；所有 vreg/slot/block id 确定 dense；
- 每条 LIR 指令带 origin/srcloc；literal 值已按类型范围校验/规范化；
- prune 不可达 block（从 entry BFS/DFS），保持原顺序过滤并重编号，确保 cfg/verify
  合法；对生成的 init/start 函数同样处理。

---

## 10. Core/LIR 指令集与数据形状

### 10.1 程序/函数/块/全局

```text
lir-program(entry, functions[vector], globals[vector])
lir-function(name, nparams, ret-type, nvregs,
             slots[vector lir-slot], sret-param?, blocks[vector])
lir-block(label, instrs[vector], term)
lir-slot(id, kind=param|local|aggregate|sret|spill|temp, type, size, align, name?)
lir-global(name/label, type, size, align, section=data|bss|rodata,
           init-kind: static-bytes|loader-zero|runtime-init|undefined,
           init: init-zero|init-imm(value)|init-bytes(bytes/relocs?)|
                 init-runtime(expr/lowered in init))
```

- 聚合类型的 `lir-slot` 记录 size/align/kind；frame 阶段转 byte offset；
- `nparams` 只计数源参数（不含 hidden sret）；`sret-param?` 为真时物理参数区在源参数
  之后额外追加一个 8B hidden sret 槽；call 的 `args` 只含源参数，sret 地址由 `sret?`
  单独携带；
- 参数槽在 function metadata 中记录源参数 index、type、width/align、kind raw/sret/
  aggregate、sret 标记；具体 offset 由 frame 阶段得出（hidden sret 追加在源参数后）；
- global 静态可物化 scalar 进 data（须满足 §9.3 顺序保持条件）；loader-zero/bss 或
  runtime-init 由 module init 写；最终 image 生成 section。

### 10.2 operand

```text
vreg(id) | imm(value) | preg(name) | slot(index/id) | global(name) | label(sym)
         | code-ref(function-id) | type-value? (仅查询已折叠，不进 LIR)
```

- assign 前只用 vreg/imm/slot/global/label/code；assign 后无 vreg，出现 preg/slot/
  imm/global/label；后端 emit 只消费 located LIR。
- slot 作为地址操作数表示帧槽地址；slot 作为值操作数表示槽读/写（emit 展开）；
  聚合 slot 只作为地址/复制来源，不作为标量值。

### 10.3 指令

```text
param(dst, index)
const(dst, imm)
mov(dst, src)
unop(op, type, dst, src)          ; neg/bnot/lnot
binop(op, type, dst, a, b)        ; + - * / rem band bor bxor shl shr sar
                                  ; = != < <= > >= land lor
cast(op, src-type, dst-type, dst, src) ; truncate/zext/sext/bitcast
load(type, dst, addr, offset)     ; offset: imm-only in LIR after lower
store(type, value, addr, offset)
global-load(dst, global, type)    ; scalar global load (typed width/sign)
global-store(global, value, type) ; scalar global store
addr-of(dst, target)              ; target: slot | global | code-label | label
copy-bytes(dst-addr, src-addr, size-imm) ; memory copy (aggregate value copy)
zero-bytes(dst-addr, size-imm)           ; aggregate zero
call(dst?, callee, args[vector call-arg], sret? ) ; direct call
call-ptr(dst?, target, sig, args[vector call-arg], sret?) ; indirect call
asm(desc)                         ; pre-RA: binds/fixed/effects/raw instrs
```

`call-arg`：

```text
call-arg-raw(operand, type, width, align, index)
call-arg-aggregate(addr-operand, type, size, align, index)
```

（函数签名/ABI layout 也可由 callee/签名查询；LIR 显式保留参数角色，emit 不猜测。）

### 10.4 terminator

```text
jump(target)
branch(op, a, b, true-label, false-label)  ; op: beq/bne/blt/bge/bltu/bgeu
ret(value?)                                ; void 返回 #f；标量/ptr/lambda-ptr 在 rv
unreachable                                ; 无后继；typed never/不可达路径的终止符
tailcall(callee, args[vector call-arg], sret?)
tailcall-ptr(target, sig, args[vector call-arg], sret?)
```

- 每个 block 恰有一个 terminator；无 fallthrough；无隐式 label 指令；
- `ret` 不携带聚合值（聚合返回已通过 sret 写入）；`ret` 的 value 类型必须与函数 ret
  匹配（void/raw/ptr/lambda-ptr）；ret 为 `never` 的函数不生成正常 `ret`，以 never
  路径的 terminator（如 tailcall 或 call+unreachable）结束；
- 没有语言级 trap terminator；rt 不提供默认 fatal helper，显式致命失败由用户函数
  或 asm（如 `ecall`/`ebreak`/平台 halt）实现；调用返回 never 的函数后由 lower 生成
  `unreachable` 终止当前块；`call`/`tailcall` 的 effects 为 call + memory barrier；
- `unreachable` 不发射正常返回路径（可发射零字节/调试标记）；若运行期意外到达属于
  UB；CFG/liveness 视其为无后继终止。

### 10.5 指令语义与效果（analyzer 单源）

| 指令 | uses | defs | effects | clobbers |
|---|---|---|---|---|
| param/const | - | dst | pure | - |
| mov/unop/binop/cast | operands | dst | pure | - |
| load | addr | dst | reads-memory | - |
| store | value,addr | - | writes-memory | - |
| global-load | global | dst | reads-memory | - |
| global-store | global,value | - | writes-memory | - |
| addr-of | target(如动态) | dst | pure | - |
| copy-bytes/zero-bytes | src/addr | - | writes-memory (+reads for copy) | - |
| call/call-ptr | args (+target) | dst? | call, reads-memory, writes-memory | all allocatable |
| asm | asm-analysis reads | asm-analysis writes | asm effects/barrier | fixed/clobber |
| jump/branch/ret/unreachable | operands | - | pure | - |
| tailcall(-ptr) | args (+target) | - | call/memory barrier | all allocatable |

- `clobbers='all` 表示全部可分配寄存器（本 ABI 无 callee-saved）；
- asm 的 uses/defs 来自 raw instr 分析（第一次写前读为 use，写入为 def），fixed 预着色；
  asm clique 覆盖所有 asm vreg；
- 所有效果查询/干涉/DCE/调度都消费 `inst-info`，不在 pass 另写规则。

---

## 11. 后端 pass 设计

### 11.1 verify

- 输入 LIR，输出原 LIR / diagnostics；检查：
  - 每 block terminator 存在且唯一；label 唯一；succ 目标存在；`unreachable` 无后继且
    只出现在类型/控制流不可达路径；
  - vreg id 0..nvregs-1 dense、每个 vreg 有定义、operand 角色合法；
  - slot id dense、slot size/align/type 合法；global 引用存在；
  - 调用 callee/signature/arg 数与类型匹配（含 sret/aggregate）；
  - sret 只在聚合返回函数出现，return/tailcall 一致；
  - asm desc 字段完整；
  - final/located LIR 阶段检查无 vreg、slot/preg/imm/global/label 合法（可拆 final
    verify）。

### 11.2 optimize（LIR）

- 常量折叠/代数简化（unop/binop/cast/const，窄整数规范化；不折叠除零；移位按目标
  宽度掩码后的计数折叠）；
- 同块 const/mov 传播，遇非纯指令（call/asm/load/store/global 写）停止/失效；
- `branch` 两常量可 eval -> 无条件 jump（若 lower 未删尽）；同 target branch -> jump；
- 不可达 block prune（与 lower prune 双重兜底但只做确定性清理）；
- 死纯 def 删除（liveness + analyzer effects；有副作用/内存写/trap/asm/call 保留）；
- 不跨 call/asm 屏障传播内存/常量；保持 srcloc/origin。

### 11.3 analyzer + asm-analysis

- `analyzer.rkt` 是 LIR 指令唯一 use/def/effects/clobbers/fixed 分析源；对每个指令/
  terminator 生成 `inst-info`（uses/defs/all-vregs/clique/fixed-map/precolored/
  clobbers/effects）。未知 op 内部错误。
- `asm-analysis.rkt` 对 asm desc 做方向/效果/fixed/temp 定义/raw instr 校验与
  reads/writes 计算，结果包装为 inst-info；effects 必须覆盖实际 memory/CSR/trap 操作；
  fixed 只钉 temp；x0 只读零；禁止 control-flow/la；load/store size 与类型匹配。
- raw 指令的寄存器/CSR reads/writes 由 `backend/rv64/instruction-effects.rkt` 适配到
  参考实现 `refs/racket-s-compiler/riscv/riscv-compiler/tools/instruction-effects`（统一
  使用 image target 的扩展集），不再在本项目维护 opcode 读写表；本层仅保留 rt 表面
  适配（structured load/store、历史 R-type 立即数扩展、绑定名/方向与 memory/trap 分类）。
- liveness/regalloc/assign/emit 不直接重新解释指令是否读写内存，只查 inst-info。

### 11.4 liveness

- CFG：block 顺序布局 dense、succ/pred 按固定顺序；RPO/逆 RPO 固定；
- 每块 bitset 块级 `block-use/block-def`；逆 RPO 不动点求 `live-in/live-out`；
- 逐指令 live-before/after 由块 live-out 反向 fold 派生；barrier sites 记录
  call/tailcall/asm 的 live-after−defs（call-live、asm-live）；
- `dead-pure` 由 analyzer effects 判定；
- 只跟踪 vreg；slot/global/内存内容不精确追踪，仅作为效果边界。

### 11.5 干涉与 regalloc

- 干涉边：
  1. defs × (live-after ∪ defs)；
  2. 同指令多 def 两两干涉；
  3. asm：all-vregs（bind ∪ fixed）两两 clique，fixed vreg 与 live-after 干涉；
  4. fixed-map vreg 预着色、unspillable，与同指令 all-vregs/live-after 干涉；
  5. 同指令读写/约束由 analyzer 提供。
- 可用寄存器 = `abi`/target 声明的 allocatable 集合（去掉保留 fixed roles 和 emitter
  scratch）；固定角色寄存器只能在受控 asm/fixed/平台 adapter 中使用；x10/rv 仅在
  返回边界角色，其他位置可分配。
- 图着色：fixed 计入度；Chaitin simplify/select 乐观；低度阈值；无低度节点按
  `spill-cost/degree`（cost 来自 use/def 计数与循环深度权重可选）选 victim；select
  优先 move hint，再固定候选寄存器顺序；无颜色则 spill；fixed 无颜色/冲突内部错误。
- 分配结果：`allocation(colors[v]=preg|#f, spilled, fixed-map, interference graph,
  move hints)`；每个 vreg 有 color 或 spilled。

### 11.6 assign（located LIR + caller-save + slot coloring）

- 为 spilled vreg 分配帧槽：按干涉图对 spilled vreg 做 slot coloring 复用槽；参数
  槽保留在 slot 0..nparams/params 区（具体用显式 slot 记录），spill/caller-save 槽追加；
- call 点：call-live = live-after − defs（含 call-ptr/tailcall? tailcall 无 live-out）；
  - home=slot 的值已在槽中，直接进入 call-live slot map；
  - home=preg 的跨 call live 值分配调用点临时 save 槽（不同 call 之间复用最大尺寸
    区域）；emit 在切换 sfp/建帧前 save，返回后 reload；分段栈 overflow 路径保持保存槽
    位于调用者父段帧中；
- asm 跨 call live fixed/普通值同样按此处理；asm 内部 fixed 不可 spill；
- 重写指令/terminator 的 operand：vreg -> preg/slot（imm/global/label/code 保留）；
  聚合 slot/地址操作数保持 slot/addr；输出 located LIR 带：
  `home[vreg], liveness, allocation, call-live-map, call-save-map, slot/param/sret
  layout plan`。
- 不再有新 vreg；后续 materialize/frame/emit 只消费 located LIR。

### 11.7 materialize（asm spill + final 检查）

- 目的：把 inline asm 的 spill 绑定变为物理寄存器操作，不产生新 vreg；
- 普通非 asm 指令的 slot operand 由 emit 模板按需 load/store scratch；只有 asm raw
  指令要求操作数是物理寄存器；
- 对每条 located `lir-asm`：
  - 遍历 binds：home=preg 的直接映射 asm-name->preg；home=slot 的绑定需要 scratch；
  - 从 emitter 保留 scratch 寄存器集合中选出**未被该 asm 的 fixed-reg 占用且不在
    raw 指令/该点其他冲突使用**的 scratch；每个 spilled bind 独立 scratch（asm clique
    保证同 asm 多个 bind 互不共享）；不足 -> diagnostic；
  - asm 前对 in/inout spill 生成 `load scratch, slot-home`；asm 后对 out/inout spill
    生成 `store slot-home, scratch`；raw instrs 中 asm-name 替换为对应 preg/scratch；
  - fixed temp 不可 spill，必须已着色到固定 preg；raw instr 中不得残留 vreg/asm-name；
  - effects/order 保留在原 asm 位置；pre/post load/store 继承 asm 原 srcloc；
- 输出 final asm desc 只含 effects + 已 materialize 的 raw instrs（操作数 preg/imm/
  CSR/symbol）；如无 asm 则 pass 可空跑。

### 11.8 frame layout

- 保持 **16B 帧头**：`SFP[0]` 返回地址、`SFP[1]` 父帧段内偏移（0=本段最老帧）；
  帧大小 16B 对齐；rt 帧纯 raw/no-scan，不生成 GC layout/root map；
- 采用显式字节偏移 frame-layout（兼容聚合/参数/宽度）：
  - 参数区从 offset 16 开始按源签名顺序排列：标量参数按 width/align 对齐（1/2/4/8B）；
    聚合参数占 `size` 字节（按字段 align 对齐）并按字节复制；隐藏 sret 参数追加在源
    参数之后，8B raw 指针槽；
  - 局部/聚合/sret/spill/caller-save slot 按 kind 与自然 align 顺序排布；slot 有
    `(id, kind, offset, size, align)`；所有参数/slot 的 offset 由本 pass 一次定稿；
  - 空帧/仅有 header 仍 16 对齐；大帧/对齐溢出报诊断；
- 输出 `frame-layout(function, size, align, header-size=16, params[], slots[])`；
  `code-desc`/`frame-layout` metadata 从它派生；`rt-interface` 使用参数槽 offset/
  width/align 与 frame-size。

### 11.9 ABI 展开（emit）

所有 ABI 细节只在此处展开：

- **直接调用**：
  1. 实参按源码顺序已求值到 caller 寄存器/临时槽/聚合槽；
  2. 栈检查：`sfp + caller_frame_size + callee_frame_size <= slim`；
  3. 新帧 `new = sfp + caller_frame_size`；写返回地址（调用点 ret-label）、parent=
     `sfp - seg`；保持 16B 头；
  4. 写参数：标量按 width 1/2/4/8B 从 caller 值写目标 param offset；聚合从 caller
     值地址按字节复制到目标聚合 param offset；聚合返回把 caller 结果临时槽地址写入
     目标 hidden sret 参数槽；
  5. `sfp = new`；跳/转 callee entry；
  6. 返回点恢复 caller 帧（由 callee 返回序列恢复 sfp），写 caller 返回值（标量/ptr
     放 rv；聚合已在 caller sret 槽）；溢出路径从新段重做建帧/参数复制；
- **返回**：`r=mem[sfp+0]`；`p=mem[sfp+1]`；`sfp=seg+p`；若 `p=0` 且非 bottom
  段 -> `rt_stack_underflow`；否则跳 `r`；void/raw 返回在 rv（void 写 0）；
- **间接调用 `call-ptr`**：
  - target 是 descriptor 指针（rodata，8B 对齐）：`+0 entry-descriptor 相对偏移（b64）`、
    `+8 frame-size(b64)`、`+16... ABI 参数 offset[]`（含 hidden sret 若适用）；
  - 建帧前读取 descriptor frame-size 做栈检查；fast path 用运行期 frame-size 建帧、
    按 descriptor param offsets 复制实参、写入 caller ret label/parent、读 entry 偏移相加
    后 `jalr` 跳转；溢出 slow path 按 `max(4096, align16(64 + frame-size))` 从 segment
    arena 分配新段并写 underflow 记录，再建帧；
  - 参数/返回值的 source 顺序与静态签名一致；不检查空指针/arity/类型；
- **尾调用**：
  - 目标 frame-size 已知（直接）或运行时读 descriptor（间接）；检查参数槽与当前帧
    安全重叠；无重叠/可安全复制时原地复用当前帧（返回地址/parent 不变，参数槽 ←
    实参，sret 转发，跳目标 entry）；
  - 聚合参数/非平凡重叠或无法静态证明时保守 fallback 普通 call + return（语义仍是
    尾调用）；`tailcall-ptr` v1 允许 fallback 普通间接 call + return（后续再优化原地
    动态重建）；
  - 栈 overflow 沿用分段栈新段与 underflow 链；
- **分段栈**：64B 段头（link/owner/limit/used/flags/ur.ret/ur.parent/reserved）；
  overflow 从 segment arena bump 分配新段、写 underflow 记录、在新段首帧建帧；段底
  underflow 恢复父 seg/slim/sfp 与返回地址；初始段/stack reserve 固定 profile；
- **控制转移松弛**：emitter 只发逻辑短形式（B-type branch、`jal zero`），不传 scratch；
  共享 `backend/rv64/relax.rkt` 在 validate 后、layout/check 前统一选择
  `B ±4KiB -> branch-jal ±1MiB -> branch-auipc-jalr ±2GiB` 和
  `jal x0 ±1MiB -> jump-auipc-jalr ±2GiB`，超 ±2GiB 报错。RISC-V 指令长度固定：
  正常路径以固定 slot 大小建 Fenwick 前缀和 + 静态区间点查询树，做单调 worklist
  （仅重查依赖区间包含已增长 slot 的分支；每个分支最多升级两次），不含 align 的
  代码无需重复全 layout；含显式 align 的代码回退到 measured-layout 迭代到最后稳定。
  长形式 scratch 使用 target profile 预留的 `R-t5`，allocator 通过
  `rv64-reserved-registers` 排除 emitter scratch 与 relax scratch，模板不依赖“某处
  t0/t4 已死”。`jump.rkt` 的数值 helper（`jump-instructions` / `branch-instructions`）
  与范围判断（`fits-*`）直接委托给 riscv-help；
- **asm/emit**：located asm 已 materialize；raw instr 原样输出为 raw asm item；普通
  指令按模板展开（slot operand load/store、立即数、比较、算术宽度/符号规范化）；聚合
  `copy-bytes`/`zero-bytes` 全部由 emit 内联展开（小常量直接 load/store，大块生成本地
  复制/清零循环），不引用编译器默认 runtime 库函数；
- **metadata/rodata/data**：
  - 每个函数 code-desc/frame-layout/code-map（raw 调试/调用元数据，不是 GC 扫描依据）；
  - 每个函数 call-descriptor（lambda-ptr 引用）进 rodata；
  - globals 按 section data/bss/rodata 排序输出：data 标量常量字节、bss 零保留、
    runtime init 槽；标签/重定位项只经 image 适配器；
  - 名称/符号来自 declare/binding id，输出确定。

### 11.10 image / encoding

- `backend/rv64/image.rkt` 适配外部 riscv 编码器：section layout（code/rodata/data/
  bss/initial stack boot data）、符号绑定/重定位、flat image 生成；确定性字节输出；
- boot/初始段/栈 arena 固定 profile；入口 `%rt-start`；镜像可加载到 QEMU `virt`
  0x80000000；
- 不在编码器内做语言语义；所有标签/地址由前面的 metadata/layout 决定。

---

## 12. 平台 adapter 与分段栈 arena

- 名称契约集中在 `compiler/backend/rv64/runtime-abi.rkt`；codegen 不写裸标签字符串。
- 平台 adapter 集合（仅机器/ABI 粘合，不是 rt 语言默认库函数）：
  ```text
  rt_boot / rt_halt
  rt_stack_overflow / rt_stack_underflow       ; 分段栈 asm adapter
  ```
- **rt 没有 GC，也没有默认库函数**：不存在 `rt_memcpy`/`rt_memmove`/`rt_memset`、
  runtime allocator/arena、默认 `trap` 或任何预置运行时库函数。聚合值复制/清零由
  emit 内联代码完全承担；显式内存分配、复制、致命失败等语义属于用户 rt 代码/显式
  asm，不由编译器偷偷链接或调用。
- 分段栈 arena 只是平台栈实现的保留区域（profile 固定），与语言级 allocator/GC
  无关；栈段耗尽走平台 fatal exit 码（1 通用/6 segment/7 interface/8 未实现/
  255 fatal）。
- 编译器核心不自动调用 alloc/trap/GC；lower/emit 只为聚合 `copy-bytes`/`zero-bytes`
  生成内联指令。

---

## 13. `rt-interface` 与 raw link artifact

### 13.1 `rt-interface`

```text
rt-interface(format-version, abi-version, target-profile, entry,
             modules[], functions[], globals[])
```

- module：path、init-label、dependencies、exports(name, binding-id, kind=function|
  global|type)
- function：binding-id、link-label、params[]、ret、frame-size、frame-align
  - param：index、name、type（前端类型投影/raw 描述）、width/align、slot-offset、
    slot-width、kind=raw|aggregate|sret；`params[]` 按源参数顺序列出，聚合返回时
    末尾追加一个 kind=sret 的 hidden 参数（index 连续）
  - ret：class=void|raw|sret|never、type、width、align；`never` 表示不返回（无正常
    返回路径）
- global：binding-id、link-label、type、size、align、section、mutable?
- platform：profile、word-bytes、frame-header-bytes=16、frame-alignment=16、
  param-slot-layout 约定；
- 确定性 `rt-interface->datum` 和版本化编解码；读取时校验版本/重复 id/导出引用/
  依赖图；核心 pass 只消费 struct。

### 13.2 raw link artifact

- 由编译器/链接层生成 raw artifact：sections（code/rodata/data/bss/init-desc）、
  symbols（函数/global/module init/平台 adapter/export）、relocations（data/descriptor/
  symbol 引用）、module init 依赖拓扑；
- 通用 raw linker 按 provider-first 合并模块、解析符号/重定位、拼接 sections 生成 flat
  image；不理解语言类型/宏/GC/高层 boundary；
- v1 至少支持整程序单镜像；分离编译/多 artifact 链接保留接口，符号和重定位表确定。

---

## 14. 诊断、确定性与测试矩阵

### 14.1 诊断/错误模型

- 所有用户输入相关错误形成 `diagnostic(kind, who, code, msg, loc, form, site)`；
  pass 返回 diagnostics，driver 边界统一转异常/文本；
- 内部不变式破坏允许抛内部异常（带 pass/函数/id 上下文），但不得把用户错误伪装成
  内部异常；
- 诊断顺序确定：按源码顺序/声明顺序/id 升序/固定遍历顺序；相同输入重复编译诊断
  文本/datum 一致。

### 14.2 确定性

- dense id：local/vreg/slot/block/function/global/string/const label；
- 所有 hash 输出排序：模块拓扑、exports、globals/functions、succ/pred、寄存器候选、
  spill victim tie-break、scratch 选择、section/symbol/reloc；
- 同一输入在不同 hash seed/重复运行下 image/interface/asm/dump 字节一致。

### 14.3 测试分层与验收

```text
tests/lang/rt-*.rkt
  reader/模块/协议/替换/重复定义
  declare/parse/check：全部类型规则、literal、place、聚合、布局、转换、内存、asm
  正例 + 负例；typed AST 类型收口/穷尽；同名字段跨 struct 按 base 类型解析
  optimize：常量折叠/let 常量/常函数/副作用边界/除零不折叠/移位掩码
  storage：分类/address-taken/param/sret/dense id/init-kind/golden
  lower：四上下文/never/tail/aggregate/sret/place/global init/prune/golden；
  never call 后补 unreachable terminator；常量 global 静态物化顺序测试
tests/backend/rt-*.rkt
  verify/analyzer/liveness/interference/regalloc/assign/materialize/frame/emit
  单元/golden/性质（对称性、dense id、无 vreg final、确定输出）
  asm-analysis 正负例
tests/runtime/ + tests/qemu/
  QEMU virt exit-code/UART smoke：
  标量/控制流/排序/while/cond/常量 cond 无分支
  struct/array/嵌套/整体复制/按值参数/返回 sret/聚合 global init
  place/field/index/deref/addr-of/load/store/ptr 算术/cast/查询
  lambda-ptr/call-ptr/tailcall-ptr/descriptor
  inline asm（bind/fixed/effects/spill）
  分段栈 overflow/underflow/深递归
  module init 顺序/多模块/global 数据段
tests/interface/ + tests/link/
  rt-interface golden/版本/确定性/编解码/负例
  raw artifact/linker/image 确定性与独立 QEMU
```

### 14.4 每阶段闸门

- 每阶段必须同时通过：正例、负例、golden/确定性、QEMU（如果触及代码生成）、文档同步；
- 没有测试的实现不算完成；发现设计缺口先改 `rt-syntax.md`/`rt-flow.md` 并更新本矩阵，
  不在代码里临时决定语义。

---

## 15. 实施顺序与交付边界

### P0：文档冻结（当前阶段）

- `design/rt-syntax.md`（已完成）
- `design/rt-flow.md`（本文件）
- 确认 ABI/frame 默认决策（16B 帧头、显式 byte-offset、natural-width 参数槽、
  sret 追加参数）；如有修改先改文档。

### P1：前端语义与布局链路（不含后端）

- `lang/rt/{types,declarations,raw-ast,ast,diagnostic}`；
- `declare`：模块协议/struct/layout/lambda-ptr/entry/绑定与拓扑；
- `parse`：全部表面形式 -> raw AST（含 place/agg/asm）；
- `check`：全部类型/字面量/place/聚合/内存/转换/asm 检查；
- `optimize`：纯常量/let 常量/常函数、常量 test 收口；
- 测试：frontend 正负例、布局 golden、srcloc/诊断/确定性。
- 闸门：前端全测试通过；typed AST 类型全收口；无未处理 tag。

### P2：storage + lower + 最小后端闭环

- `storage.rkt`、`lower.rkt`（四上下文、全部核心形式、聚合/place/内存/asm/global init/
  prune）与 Core/LIR 指令扩展；
- 先打通标量/控制流/直接调用/全局/scalar load-store/单模块 + 多模块 init，再接入聚合/
  sret/place/转换/asm；
- 后端补齐 LIR verify/analyzer/liveness/regalloc/assign/materialize/frame/emit 标量与
  新 op 支持；
- 闸门：lower golden/verify；QEMU 标量/控制流/cond 常量无分支/内存/聚合/sret/global。

### P3：ABI/frame/接口/lambda-ptr

- frame byte-offset 定稿、参数宽度/对齐/聚合参数/sret 参数、metadata；
- call-descriptor、`lambda-ptr-ref`/`call-ptr`/`tailcall-ptr`、动态 frame-size 栈检查/
  overflow；
- inline asm 源级全链路 + spill materialize；
- `rt-interface` 扩展（sret/aggregate/global size/align/section/param layout）；
- 闸门：QEMU lambda-ptr/asm spill/聚合参数返回/接口 golden。

### P4：raw link/image 与全局数据收口

- 平台 boot/栈 adapter 契约与分段栈 overflow/underflow；
- `%rt-start`/module init/entry/global data/bss/rodata 完整展开；
- raw link artifact + 通用 linker + 确定性 image + 多模块/provider-first QEMU；
- 闸门：独立 QEMU、接口/链接/确定性测试。

### P5：收口

- 全量负例/golden/性质测试；跨模块/接口/链接覆盖；文档与 `rt-syntax.md`/`rt-flow.md`
  逐项对照；清理所有 TODO/占位/临时 fallback（保留的 fallback 必须文档化并测试）；
- 可选后续（不属于 v1 必做）：spill-plan/remat、权重优化、重度常量传播、静态聚合
  常量物化/重定位；rt 用户态库/自举不属于编译器默认运行时。

---

## 16. 明确不做（v1 防止范围膨胀）

- 多语言共享 Core IR/backend profile、scheme 层/GC/continuation/prompt；
- 引用参考实现的 s-exp 阶段契约、feature/facet/store 框架、24B 帧头、val/char/
  string/bytes/vector/foreign 语言面；
- 自动 runtime 检查/隐式转换/隐式 truthiness；
- 分离编译优化、动态链接、增量缓存、完整 remat/spill-plan/循环高级优化；
- 独立 asm/layout 模块语法、layout-bind/layout-* 外部布局地址系统；
- 未在 `design/rt-syntax.md` 冻结的额外表面形式/宏（宏扩展只能使用标准核心形式与
  默认语法模块的 cond/unless 与 §7.3 便利宏，其他糖需先改语法文档）。
