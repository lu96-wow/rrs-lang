# 模块与语法规范（`rt`）

> 状态：已确认第一版语法/模块走向。
> rt 表面语法唯一真源见 `design/rt-syntax.md`；完整编译流水线、ABI 与运行时规范见
> `design/rt-flow.md`。旧 ABI/world/interface 文档已归档到 `history/2026-12-23-pre-rt-rewrite/`。
> 宏前端与 scope/hygiene 基线来自 backa；本文规定新实现必须保持的对外语法与边界。

## 0. 已确认的决策

1. **模块语言类型只有 `rt`**。不设独立 `asm` 模块类型；汇编通过 rt inline `asm` 或编译器生成 boot。
2. **模块形式**：`(module <path> <type> form ...)`。
3. **模块路径**：内部核心路径用列表路径：
   ```text
   (a b c)        ; 相对路径分量
   (/ a b c)      ; 绝对路径分量
   ```
   单符号路径可规范化为单元素列表；文件系统字符串只在 reader/loader 边界出现。
4. **规范协议形式用 Racket 风格**：`require` / `provide`、`only-in` / `except-in` / `prefix-in` / `rename-in`、`for-phase` / `for-syntax`、`replace`。
5. **命名 phase**：沿用 backa 的 `runtime` / `syntax` / `meta-syntax`，不引入整数 phase tower。
6. **不静默遮蔽**：同名冲突默认报错；`(replace <form>)` 是唯一显式覆盖方式。
7. **语言边界**：rt 有独立 reader/语言核心；文件扩展名不决定语言，以 module header 为准。

---

## 1. 模块形状

### 1.1 完整形式

```text
(module <path> rt
  (require ...)
  (provide ...)
  <form> ...)
```

- `<path>` 为列表路径（或可规范化的单符号）；进入核心后统一为列表路径；
- 文件模式下要求每个文件恰好一个 module；字符串/程序模式下允许多个 `(module ...)` 顺序出现（与 backa reader 约定一致）；
- 可选 reader 简写：文件首 datum 为 `rt` 时，自动包装为 `(module <环境推导路径> rt ...)`，并注入默认语法模块 require；简写只是 reader 归一化，不是第二套模块语义；
- 顶层 module 只在程序/文件顶层合法；第一版不做 submodule/动态 `require`。

### 1.2 模块体 letrec 语义

- 模块级定义按 letrec 语义展开：在展开 RHS/body 前先为全部定义/导入/导出建立名字绑定；
- 变量运行期初始化按源码顺序执行；变量前向引用合法（由模块 letrec 环境/初始化顺序保证）；
- 宏定义与模块绑定一样按 letrec/前向可见语义处理：源码中先使用后 `define-syntax` 的宏也可展开（先安装占位绑定，强制求值在环境阶段完成）；宏生成的定义/协议表单在环境阶段部分展开时发现；
- `define-syntax`/`begin-for-syntax` 等宏展开期形式由 macro frontend 消费并完全消失，不进入 rt declare；
- 展开后的 rt 模块顶层只允许 `design/rt-syntax.md §2.1` 列出的声明/协议形式，**不允许普通求值表达式**；无 init 的 global 由 module init 按序处理。

---

## 2. 模块路径与解析

### 2.1 核心路径

```text
(a b c)       ; 相对路径
(/ a b c)     ; 绝对 Linux 路径 /a/b/c，文件唯一身份
symbol        ; 规范化为 (symbol) 单组件路径（兼容/缩写）
```

- `common/module-path.rkt` 定义路径身份；`common/module-spec.rkt` 负责协议表单路径互转：
  - `file-path->module-path`：文件路径 → `(/ ...)`；
  - `module-path->file-path`：逆变换；
  - `module-source-directory`：绝对路径模块的目录，用于解析相对 require；
  - `resolve-protocol-form`：规范化 `require`/`provide` 中的路径。

### 2.2 路径解析规则

- 文件系统字符串/带扩展名路径只在 reader/loader 与协议边界出现；
- 进入宏核心后只保留绝对列表路径 `(/ ...)`；
- 相对路径相对于当前模块的绝对目录解析；当前模块没有绝对源路径时使用相对路径报错；
- 依赖记录按首次出现顺序去重；依赖先于依赖者加载（postorder）；
- 默认语法模块通过 `(module-path . file-path)` 映射加载，但依赖/注入统一使用其规范化 module path；
- 同一个规范路径在程序中只能定义一次（同一路径多语言/重复定义报诊断）。

### 2.3 文件与语言选择

- 文件扩展名不决定语言；由完整 module header 的 `<type>` 或首词简写决定；
- rt reader 实现自己的词法/datum/module/loader；前端 selector 只检测 header 并委托；
- 第一版文件扩展名约定仅作编辑器/loader 搜索辅助（`.rt`），不参与语言语义。

---

## 3. 规范协议形式（Racket 风格）

### 3.1 `require`

支持的主要规范形式：

```text
(require <path>)
(require (only-in <path> id ...))
(require (except-in <path> id ...))
(require (prefix-in <prefix> <path>))
(require (rename-in <path> [old new] ...))
(require (for-phase <phase> <require-spec> ...))
(require (for-syntax <require-spec> ...))
```

- 可嵌套组合（如 `prefix-in` 内嵌 `only-in`）；
- 裸 `<path>` 默认导入所有 space 中 provider 导出的名字；
- 可用显式 space 选择器消歧/精确投影：
  `(value x)`、`(type x)`、`(macro x)`、`(label x)`；
- 裸名字可以同时命中多个 space，由各 consumer 分别投影；用户主要写裸名字；
- `require` 在顶层（以及 `begin`/`replace` 容器内）由 reader 规范化路径，宏展开阶段对宏生成的 `require` 再走同一规范化。

### 3.2 `provide`

支持的主要规范形式：

```text
(provide id ...)
(provide (rename-out [old new] ...))
(provide (prefix-out <prefix> id ...))
(provide (except-out id ...))
(provide (all-defined-out))
(provide (all-from-out <path> ...))
(provide (struct-out <record-name>))
(provide (for-phase <phase> <provide-spec> ...))
(provide (for-syntax <provide-spec> ...))
```

- 裸 `id` 导出同名的各 space 绑定；
- 可选显式 space selector `(value id)` / `(type id)` / `(macro id)` / `(label id)`；
- re-export 必须保留原 `hname`/binding identity，不通过名字字符串重新绑定。

### 3.3 冲突与 `replace`

- 同 phase、同 space、同本地名的重复定义/导入/导出默认报错；
- 不允许“后一个静默覆盖前一个”，不允许依赖遍历顺序决定胜者；
- `(replace <form>)` 只包裹 module 顶层单个 form，允许替换同 phase/space/local-name 的旧绑定或导出；
- `replace` 必须同时更新：scope 绑定表、definitions、bindings、import-bindings、export 解析；旧的 definition/import/export 数据从 effective 结果中移除；
- `replace` 不是普通表达式，只在模块顶层合法。

### 3.4 R7RS 兼容层（后置）

- 兼容层不得引入第二套内部模块/绑定语义。

---

## 4. 空间、绑定身份与卫生

### 4.1 内部 space

内部绑定空间固定为：

```text
value
type
macro
label
```

- 用户视图中名字是一套名字，不需要写 space；
- v1 中 `label` 空间在协议中保留，但 rt declare 不生成/导出用户可定义的 label 绑定；
- 各 consumer（宏前端、rt 核心）只投影/处理自己的 space；
- 宏前端只拥有 transformer / phase-language value，不解释 value/type/label 语义；
- rt 语言核心负责自己的 value/type/label 环境、接口和运行时依赖。

### 4.2 语法对象、数据表示与打印能力

语法对象本身是数据结构（`compiler/common/syntax.rkt` 的 `stx` / scope-set / srcloc / props）。
以下 `(srcloc ...)` / `(stx ...)` 只是可打印视图（`printable->datum` / `stx->datum`），
不是层间数据格式：

```text
(srcloc source start end)      ; 打印视图
(stx e scopes srcloc props)    ; 打印视图；实际为 struct
```

- `scopes` 是 scope-set；`props` 是确定性 alist；
- 每个 reader 节点带 srcloc；宏生成节点尽量继承触发 form 的 srcloc，origin/provenance 记录在 props；
- **层间只传数据结构**：编译器各层之间的契约（declare / raw AST / typed AST / Core IR /
  分析数据等）必须是 struct / variant / vector / hash / path-value / ID 等确定数据结构；
  不得把 `(tag ...)` tagged list、`printable->datum` 结果或打印文本当作下一层输入；
- printable / `->datum` / `->string` 是单向的展示/导出/诊断/测试能力：只能由数据结构生成，
  不得把打印结果反解析回核心层作为语义数据；
- 只有 reader 消费源文本、外部 assembler/image 边界消费其自身格式（如 asm items/rich-data）
  属于显式外部表示边界；这些边界由独立适配器转换，不把外部格式扩散进前端/IR/数据模型；
- `datum->syntax` 只在明确 API 边界构造源语法（如 reader/诊断/宏接口），不用 datum 传递语义数据。

### 4.3 scope-set 与绑定解析

沿用 backa/Racket 语义：

- scope 有单调递增 id 和稳定 key；scope-set 不可变、按 id 降序；
- 绑定挂在新 scope 集合的最大 scope 上；resolve 选择“是标识符 scope 集最大合法子集”的唯一绑定，歧义报错；
- 绑定身份与 scope-set 成员关系分离：
  - 局部绑定：fresh key；
  - 模块绑定：`module-id`（path + phase + defined-symbol）与稳定的 `symbol-id`/`hname`；
  - 跨模块导入解析为 provider 的稳定 ID，不通过名称字符串匹配；
- `hname` 的 spelling 只用于显示/诊断/导出名；
- `free-identifier=?` 比较解析后的绑定身份（未绑定则比较符号文本）；`bound-identifier=?` 比较符号 + scope-set；
- 宏引入的新标识符通过 introduction scope 保持卫生；transformer 应用遵循 Racket 双重 flip/scope 规则。

### 4.4 宏前端边界

宏前端（基于 backa 的 `common/scope.rkt`、`common/syntax.rkt`、`common/phase.rkt`、`common/module-spec.rkt`、`macro/*`）只回答：

```text
哪些名字是宏？
宏展开成什么？
宏依赖谁、展开顺序是什么？
展开后的 syntax 是什么？
```

宏前端输出：

- `macro-program` / `macro-module`：展开后的 language-facing syntax、scope/宏绑定、宏接口、module-graph/macro-graph、phase-store；
- `require`/`provide`/`replace` 保留给语言核心各自投影自己的 space；
- `#%define-syntaxes` / `begin-for-syntax` 等纯宏定义不进入运行期输出；
- 未知语言形式原样保留；不猜测 value/type/label 语义。

---

## 5. Phase（命名 phase）

沿用 backa 命名 phase，不引入整数 phase 顺序：

```text
runtime      运行期/phase 0
syntax       展开期（宏语言）
meta-syntax  元展开期
```

- `for-syntax` 是 `(for-phase syntax ...)` 的糖；
- `#%define-values` 绑定在当前 `ctx` 的 phase；
- `#%define-syntaxes` / `define-syntax` 将 transformer 绑定到 `runtime` phase 的 macro space（其 transformer 表达式在 `syntax` phase 求值）；
- `begin-for-syntax` body 在 `syntax` phase 求值，内部只允许相应 phase 的定义/表达式；
- `quote-syntax` 只在展开期合法；
- phase 0 代码不在展开期执行；phase > 0 代码不进入目标镜像；
- phase 冲突/跨 phase 引用按命名 phase 显式规则处理，不隐式 `phase+1`。

### 5.1 require/provide phase shift 规则

`require` item 的请求 phase 与 provider export binding phase 决定导入结果：

```text
require item phase | export binding phase | result binding phase
runtime            | runtime               | runtime
syntax             | runtime               | syntax
syntax             | syntax                | syntax
meta-syntax        | runtime               | meta-syntax
meta-syntax        | syntax                | meta-syntax
meta-syntax        | meta-syntax           | meta-syntax
```

- 只允许向上 shift（`runtime -> syntax -> meta-syntax`）；向下的 phase 请求必须产生诊断，不能静默丢弃；
- `(require (for-syntax lib))` 把 `lib` 的 runtime 导出导入到 importer 的 `syntax` phase，因此在 phase 1 transformer 代码中可用，而 runtime phase 不可见；
- `define-syntax` / `begin-for-syntax` 绑定按其自身 space/phase 导出；`(provide (for-syntax x))` 用于导出 syntax-phase 定义；
- 导入的 binding 在 scope table 中按 `result binding phase` 安装，transformer 值仍由稳定 `hname` 在 phase-store 中查得；
- 无匹配导出或非法 phase shift 按协议诊断报错，不静默跳过。

---

## 6. `rt` 语言规范

> 完整 rt 语言/类型/布局/运行时设计见 `design/rt-flow.md`；表面语法见
> `design/rt-syntax.md`；
> 本节只保留模块表面语法摘要。

### 6.1 定位

`rt` 是独立静态强类型、显式内存/布局的 raw 低层语言，可单独运行，并通过
`rt-interface` 导出 raw 接口产物：

- 复用 backa 的 rt 表面语法/类型系统/layout/核心 IR 方向；
- 无 closure、`apply`、`case-lambda`、GC、continuation、prompt；
- 无隐式 truthiness/运行期类型检查；调用目标编译期确定或通过 `lambda-ptr` 间接调用；
- 支持 inline `(asm ...)`（不设独立 asm 模块类型）；
- 第一版不提供独立 asm module、完整 layout module、动态链接。

### 6.2 类型（沿用 backa rt）

```text
τ ::= b8 | b16 | b32 | b64
    | s8 | s16 | s32 | s64
    | addr
    | (ptr τ)
    | bool | void | never
    | (lambda-ptr (τ ...) τ)
    | S                         ; 已声明 nominal struct/layout-struct 的裸名
    | (array τ n)
```

- `b*`/`s*`：机器整数；`addr`/`(ptr τ)`：raw 指针/地址；
- `struct`/`array` 是值聚合，raw 存储，不参与寄存器分配；
- `val`、`char`、`string`、`bytes`、`vector` 已从 rt 核心类型/字面量删除；
  字符串/字节等由 rt 库以 raw 内存实现；rt reader 归一的
  `#%utf8`/`#%string`/`#%bytes`/`#%vector` 在 rt parse 直接报错。

### 6.3 模块与协议

- 模块形式同为 `(module <path> rt (require ...) (provide ...) form ...)`；
- `require`/`provide` 使用同样的 Racket 风格规范形式与 space 选择器；
- rt 默认语法模块（`#%rt-default-syntax`）也是普通 rt 模块，由 reader 注入；其
  `define-syntax`/`begin-for-syntax` 在宏前端阶段消费；
- 模块级值定义语法：`(define (type name) [init])`（全局 raw 槽，可被读/`set!`；
  init 省略时为零初始化/保留存储，见 `rt-syntax.md §4.2`）；
- rt 编译器为导出函数/全局/模块 init 产出通用 raw `rt-interface`（签名/frame/
  section/依赖）；
- rt 内部多模块按 provider-first 拓扑分析并合并 core；各模块生成 init，按拓扑顺序在 entry 前执行。

### 6.4 inline asm

- inline `(asm ...)` 是 rt 表达式级形式，属于一个 core instruction，不跨基本块；
- asm 通过 `fixed-reg` 可接触任意 GPR（包括固定角色寄存器）时必须遵守 `design/rt-flow.md` 中的 raw ABI 定义；
- asm 不提供 `la` 等伪指令；取地址用 rt 的显式地址操作/后端 relaxed 形式；
- `x0` 不可作为 fixed-reg；其他固定角色寄存器只有 runtime 使用者按 ABI 修改其语义。

---

## 7. Reader / Loader

### 7.1 独立 reader

- `rt` reader 实现词法/datum/module/loader，使用显式 reader policy；
- 前端 selector 扫描顶层 chunk 的 module header/首词并委托 rt reader；
- 扩展名不决定语言；语言由 module header 决定；
- reader 产出的初始 syntax scope 为空；宏前端建立模块 scope；
- rt reader 拒绝 quote/quasiquote/unquote 语法（rt 语言无 quote 语义）。

### 7.2 字面量归一化

- rt reader 读取整数/布尔/列表等核心字面量，保留 srcloc；字符串/字符/向量/
  字节向量在 reader 归一化后由 rt parse 直接拒绝；
- 字面量最终值由 rt 前端 literal translator/核心决定，reader 不执行语言求值。

### 7.3 依赖加载

- `read-module-file` 返回规范化 module path、dependencies、entry-module；
- 递归加载依赖按 postorder；`seen` 按绝对文件路径去重；
- 宏展开后发现的依赖可通过 loader 回调按 module path 加载并校验路径一致；
- 默认语法模块在顶层加载一次并复用映射；
- 诊断统一带 `srcloc`，确定性排序/顺序，不依赖 hash 遍历顺序。

---

## 8. 诊断与确定性

- 所有阶段诊断使用统一数据形状：`(diagnostic kind who message srcloc form)`；
- 错误只在 driver/CLI 边界转成异常；
- reader/宏/语言核心/后端不通过打印文本或行列号反推位置；
- 集合/模块/依赖/导出/诊断输出必须显式排序或保持源码顺序；
- 跨阶段数据全部是确定性数据结构（struct/variant/vector/hash），并提供可打印视图用于展示/诊断/diff。

---

## 9. 第一版实现顺序（语法/模块相关）

1. 从 git 历史恢复 backa 的 `common/scope.rkt`、`common/syntax.rkt`、`common/phase.rkt`、`common/module-spec.rkt`、`common/module-path.rkt`、`common/protocol-path.rkt`、`common/module-graph.rkt`、`macro/*`，跑通其现有测试；
2. 收敛模块语言为 `rt`，列表路径/规范化/默认模块注入；
3. 恢复 backa rt reader 与 default syntax module；
4. 建立 rt 核心 forms 与 prelude 宏基线；
5. 接入 ABI 常量/布局生成与最小垂直切片；
6. 后续补 rt 标准库、显式内存/聚合与 runtime helper。
