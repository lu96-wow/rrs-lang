# 前端层：独立 reader、共享宏前端、模块图与混合 reader

前端层是 rt 基础层与各语言 lowering 之间的独立大层，负责把源文件变成可打印的
`macro-program`，再交给 rt/scheme 语言前端完成 value/type/label 声明与 lowering。
它包含四块正交能力：

```text
source
  ├─ 独立 rt reader
  ├─ 独立 scheme reader
  └─ mixed-reader selector（只分派，不共享 reader 核心）
        │  normalized module syntax
        ▼
共享宏前端（rt/compiler/macro）
  - scope/hygiene/phase
  - 宏展开 + `begin-for-syntax` / `syntax-rules` / `syntax-case`
  - require/provide 的 macro/phase 投影
  - 共享 module-graph + macro-graph
        │  macro-program（可打印 + 显式 phase-store）
        ▼
语言前端
  - rt/frontend：declare -> parse -> check -> optimize -> storage -> lower
  - scheme/compiler：declare -> parse -> closure -> lower
  - 各自投影 value/type/label 并合并多模块 core
```

## 1. 独立 reader

`rt/frontend/reader/` 与 `scheme/compiler/reader/` 是两个完整、独立的 reader
实现；它们不共享 reader 核心，也不通过语言策略参数复用同一实现。

每个 reader 自己拥有：

- lexer/datum reader：注释、括号族、字符串/字符/bytes/vector 字面量、转义符号；
- 语言策略：
  - rt 拒绝 quote/quasiquote，scheme 接受 quote/quasiquote；
  - reader 归一化 `#%utf8` / `#%string` / `#%bytes` / `#%vector`；
- module 规范化：
  - 首词 `rt`/`scheme` 简写自动补 `(module <path> <lang> ...)`；
  - 自动注入该语言的默认语法模块（`lang-lib/rt-default-syntax.rt` /
    `lang-lib/scheme-default-syntax.scm`）；
  - `require`/`provide` 中的相对路径按当前模块源目录解析为绝对 s-expr module
    path；
- loader：按 module path 递归读取依赖文件，返回模块列表、依赖与入口模块标识。

两个 reader 共享的只有 `rt/compiler/common` 中的基础数据/路径工具
（`syntax.rkt`、`scope.rkt`、`protocol-path.rkt`、`module-path.rkt`），不共享
词法、datum、module 规范化或 loader 实现。

## 2. mixed-reader：只做语言选择

`scheme/compiler/mixed-reader.rkt` 是跨语言文件/字符串的选择器，不是第三套
reader：

1. 用最小顶层扫描器定位平衡的顶层 form 边界、注释/字符串/字符/括号；
2. 根据模块 header 的 `rt`/`scheme` 标签或首词 shorthand 判断语言；
3. 把完整 chunk 交给对应独立 reader（`rt/frontend/reader.rkt` 或
   `scheme/compiler/reader.rkt`）解析与规范化；
4. 按语言分区默认语法模块、去重并合并为统一的模块列表；
5. 文件模式下递归依赖也按目标文件语言选择对应 reader。

它不解析 datum、不决定字面量语义、不实现 reader policy；同一源文件中可以同时
包含 rt 与 scheme 模块（例如 scheme 模块 require 用户 rt helper 模块）。

## 3. 共享宏前端

`rt/compiler/macro/` 是 rt 与 scheme 共用的宏前端，只处理 macro/phase 空间与
模块图，不处理语言 value/type/label 语义。

### 3.1 语法对象与作用域

- syntax 对象是可打印的 datum 记录：
  `(stx <datum> <scope-set> <srcloc> <props>)`；
- scope 与 scope-set 采用 Racket 风格作用域集合模型：
  `new-scope` / `add-scope` / `flip-scope`，binding 挂在作用域集合上，
  解析选择最大子集并检测歧义；
- 每次编译创建显式 `scope-world`，其中的表、scope/key/symbol 计数器随编译会话
  隔离，不共享全局可变状态；
- `hname` 是跨 pass 的统一模块/绑定身份，`spelling` 只用于展示与诊断。

### 3.2 宿主 Racket 作为 phase 解释器

宏前端本身在 Racket 中实现；phase 1 的语言不编译到目标代码，而由 Racket 作为
宿主解释执行：

- `phase-expand.rkt` 把 `begin-for-syntax`/phase 代码展开到小型 phase core
  （`#%define-values`/`#%letrec-values`/`lambda`/`if`/`begin`/`set!`/
  `quote`/`quote-syntax`/`syntax-rules`）；
- `phase-eval.rkt` 直接解释这个 phase core：变量存入显式 `eval-frame` 的
  mutable box，`lambda` 生成宿主 Racket 过程，应用通过宿主 `apply` 执行；
- `phase-prims.rkt` 把 phase 原语映射到宿主 Racket 过程，并暴露本项目自己的
  datum syntax 操作（不是宿主 Racket syntax object 操作）；
- transformer 值本身是宿主 Racket 过程：
  - `syntax-rules.rkt` 在宿主侧实现模式匹配/模板展开并生成 transformer 过程；
  - `syntax-case.rkt` 把 clause 编译成 phase code，由 phase evaluator 执行；
- `host-module.rkt` 允许编译器以 host module 形式提供 Racket 实现的 transformer
  表（仅暴露 macro interface）。

因此宏展开期状态（phase values、transformer 过程、可变 box）存在于宿主 Racket
编译进程中；进入下游的数据仍为可打印 s-exp（`phase-store.rkt` 中的不透明过程/
box 是显式标注的叶子，不跨阶段打印）。

### 3.3 展开流水线

1. `expand-program.rkt`
   - 注册所有顶层模块到共享 `module-graph`；
   - 遇到未加载依赖时通过 `#:load-module` 按需加载并注册；
   - 记录完整 require/provide 协议形式与 require 边（含 phase/origin/replace?/
     form-index）；
   - 只对可能导入宏的依赖递归展开，检测 macro require cycle；
   - 输出 `macro-program`：`source-order`、`expansion-order`、`modules`、
     `module-graph`、`macro-graph`、`phase-store`。
2. `module-expand.rkt`
   - 建立模块 scope 与 phase frame；
   - 两遍式 module letrec：先建立宏/phase 定义绑定，再展开模块 body；
   - 处理 `define-syntax`、`begin-for-syntax`、`replace`、`require`/`provide`；
   - 输出可打印 `macro-module`（语言标签、宏定义/绑定、协议、macro interface、
     language-facing syntax）。
3. `expand-basic.rkt` / `phase-expand.rkt`
   - 运行期 phase 只展开真正的宏头，语言形式保持 opaque；
   - syntax phase 展开 phase code 及其宏；
   - quasiquote 在宏边界保留模板，只展开深度 1 的 unquote 内表达式。
4. `interface.rkt` / `protocol-projection.rkt`
   - `require`/`provide` 的 macro/phase 投影支持 rename/prefix/only/except/
     all-defined/all-from/for-phase/for-syntax/replace；
   - 精确报告宏/阶段名缺失、冲突与 phase mismatch；
   - `macro interface` 与 `macro graph` 记录可打印投影结果。

### 3.4 宏协议边界

- 宏前端只认识 macro 与 phase 绑定，不读写 value/type/label 空间；
- `require`/`provide` 形式仍保留在语言语法中，rt/scheme 语言前端分别对
  value/type/label 空间做自己的投影；
- 默认语法模块本身是普通语言模块，经同一 reader/宏前端展开；
- phase 隔离：`begin-for-syntax` 与 phase 值只存在于 syntax phase，
  `for-syntax`/`for-phase` 控制投影，不泄漏到 runtime core。

## 4. 共享 module-graph

`rt/compiler/common/module-graph.rkt` 是语言无关的模块图：

```scheme
(module-graph
  (source-order (<path> ...))
  (nodes ((<path> (module-node <path> <lang> <require-forms> <provide-forms>)) ...))
  (require-edges ((require-edge <from> <to> <form> <spec> <phase>
                                <origin> <replace?> <form-index>) ...)))
```

- 图本身不按空间过滤；节点保存模块语言与协议形式，边保存解析后的 require spec、
  phase、来源（源码/宏生成）、replace 与 form 顺序；
- `expand-program` 在展开过程中以 mutable builder 线性构建图，结束时冻结为
  可打印 immutable 图；
- 各消费者做自己的投影：
  - 宏前端：`module-graph->macro-graph`（可能导入宏的边）；
  - rt 前端：按 runtime phase 过滤 value/type 边做 provider-first 跨模块投影与
    core 合并；
  - scheme 前端：按 runtime phase 过滤 value/type 边做 import/provide、type code、
    global/init 与 `__scheme-start` 合并；
  - 跨世界：scheme -> rt require 保留为 boundary 依赖，rt 模块不把 value/type
    投影进 scheme 作用域。

## 5. 语言前端接手

宏展开后，语言前端消费 `macro-module`（及 `macro-program` 的多模块图）：

- **rt**：
  `declare -> parse -> check -> optimize -> storage -> lower`；
  多模块程序按 runtime require 边 provider-first 排序，投影 value/type 导出并合并
  core module，入口由入口模块的第一个函数声明确定；
- **scheme**：
  `declare -> parse -> closure -> lower`；
  多模块程序做 value/type import/provide 投影、record type code 分配、program-wide
  function-value 收集、core/global/init 合并与 `__scheme-start` 合成；
- 语言前端只处理自己语言的 value/type/label 语义与 AST/core lowering；
  状态相关构造由 scheme 前端转交 `scheme/state/compiler/`；
- 所有 pass 纯函数，阶段间数据可打印；诊断作为数据返回，只在 driver 边界抛异常。

## 6. 不变量

| ID | 不变量 |
|---|---|
| FE1 | rt 与 scheme reader 是两套完整独立实现，不共享 reader 核心或语言策略参数 |
| FE2 | mixed-reader 只扫描 header、分派 chunk、合并默认模块，不解析 datum 或实现语言策略 |
| FE3 | 宏前端只处理 macro/phase 空间与共享 module-graph，不读写语言 value/type/label 语义 |
| FE4 | phase 1 代码由宿主 Racket 解释/执行，不进入目标代码；下游数据保持可打印 s-exp |
| FE5 | scope-world、phase frame、transformer/phase-store 是显式编译会话状态，不依赖全局共享可变表 |
| FE6 | 所有 require/provide 投影按 phase 与空间精确进行；冲突默认报错，只有显式 replace 覆盖 |
| FE7 | 跨世界依赖只允许 scheme -> rt；rt 模块不向 scheme 作用域投影 value/type |
