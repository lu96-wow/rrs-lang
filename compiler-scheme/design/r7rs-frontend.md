# R7RS-small 变体前端边界（Racket 风格模块/宏）

> 状态：边界基线；module 协议投影、默认语法模块、`(scheme base)` facade 与
> `(scheme control)` 控制/多值/mark API 模块已落地。
> ABI/GC/延续见 `scheme-abi.md`、`scheme-gc.md`、`scheme-compiler.md`。

## 0. 目标与不做什么

目标语言是 **R7RS-small 变体**：

- R7RS-small 的核心表达式、数据、控制与基础库语义；
- **Racket 风格模块协议**：`(module path scheme ...)`、`require`/`provide`、
  列表模块路径、命名 phase；
- **Racket 风格定界延续**（prompt/abort/composable/marks/winders），R7RS
  `call/cc`/`call-with-values` 在其上实现；
- 宏展开阶段由宿主 Racket 执行（phase 0/1；`meta-syntax` 只保留命名）；
- 目标程序不依赖宿主 Racket 运行时。

不做（本阶段）：

- 不直接支持 R7RS `define-library` 或 R6RS `library` 表面形式（以后可加适配层）；
- 不支持 `#lang` 行语法；模块用显式 `(module ... scheme ...)` 或 `scheme` 简写；
- 不追求 R6RS/Loko 兼容；
- `(scheme file/process-context/time/eval/load/repl)` 后置；初始只保证
  `(scheme base)` 与测试必需的 read/write 基础。

## 1. Reader 与模块入口

- Reader 由 `compiler-scheme/reader/scheme.rkt` 与共享 datum 词法器组成；
- 模块语言标识：`scheme`；默认注入模块：
  - `#%scheme-default-syntax`（派生语法宏）；
  - `(scheme base)`（R7RS-small 基础库 facade）；
  - `(scheme control)`（默认编译的 control 运行时模块，提供
    `call-with-continuation-prompt` / `abort-current-continuation` /
    `default-continuation-prompt-tag`、`call/cc`、`call-with-composable-continuation`、
    `call/ec`、`values`/`call-with-values`、`current-continuation-marks`/
    `continuation-mark-set-first`/`continuation-mark-set->list`）。
- 模块路径是列表路径（`module-path` 值）；`(scheme base)` 是语言内建模块，
  不进入运行时模块 init 图；其核心语法/原语由编译器前端识别；
- 文件入口：`read-program-file` 按 require 依赖加载；后续会为相对路径与
  内建模块解析补统一的绝对路径规范化（当前 inline/字符串入口优先）。

## 2. 模块协议投影

Racket 风格 `require`/`provide` 的运行时值命名空间由
`compiler-scheme/lang/scheme/module-project.rkt` 投影，复用共享
`compiler/common/module-spec.rkt` 的 spec 模型。

支持：

```text
require:
  path | (only-in spec name ...) | (except-in spec name ...)
  | (prefix-in prefix spec) | (rename-in spec (old new) ...)
  | (combine-in spec ...) | (for-phase phase spec ...) | (for-syntax spec ...)

provide:
  name | (all-defined-out) | (all-from-out path ...)
  | (rename-out (spec new-name) ...) | (prefix-out prefix spec ...)
  | (except-out spec name ...) | (combine-out spec ...)
  | (for-phase phase spec ...) | (for-syntax spec ...)
```

- 运行时值用全局 gid 表示；模块环境缓存 `local-name -> (gid, source-path)`；
- provider-first 拓扑顺序计算导出表，`all-from-out` 可重导出；
- 同名不同 gid 冲突诊断；provide 未定义绑定诊断；
- 宏/phase-value 命名空间仍由共享 `compiler/macro` 处理；
- `(scheme base)` 的核心原语/语法在当前阶段作为 parser 内建名称识别，
  后续由 base 库表统一约束可见性。

## 3. 核心形式与派生语法

核心形式（parser/宏前端直接处理）：

```text
define / #%define-values / lambda / if / begin / set! / quote /
define-syntax / syntax-rules / syntax-case / module / require / provide
```

`lambda` 支持 proper list 形参与 dotted/rest 形参（`(lambda (a . rest) ...)`），
可变参数函数最多接收 `abi-max-extra-args = 8` 个余下实参；`#%define-values`
当前只支持单值定义，`quote` 当前只支持 fixnum/bool/null 字面量。

默认语法模块当前提供：

```text
define let let* letrec letrec* begin0 case cond when unless and or
append list with-continuation-mark dynamic-wind
```

`append` 展开到 `(scheme control)` 提供的 `%append2`；`dynamic-wind` 展开到受信的
`%dynamic-wind` 以正确传递多值 thunk 结果。`case-lambda`/`vector`/`define-struct`/
`struct` 宏在对应运行时对象落地前已从默认语法清理，避免悬空展开。

多值语义按 Racket：`values` 结果只在 `call-with-values`、`let-values`/`define-values`
（后两者尚未实现）、continuation/abort/prompt handler、`dynamic-wind` 等专用边界解包；
普通单值位置（let 绑定 RHS、函数/原语实参、`if` test、`set!`/define RHS、main 返回）
由 parser 插入 `%single-value` 检查，收到多值/零值 bundle 时 trap `result arity`（exit 20）；
`begin` 非末表达式保持丢弃任意值数的语义。

后续补 R7RS-small 派生形式：`quasiquote`（含 pair/symbol 字面量物化）、
`do`、`let-values`/`let*-values`、`define-record-type`、`parameterize`、
`guard`、`delay`、`cond-expand`、`include`；基础数据类型（char/string/symbol/
vector/bytevector/hash 等）先于异常/condition 系统落地，异常系统按
`design/scheme-exceptions.md` 采用 Racket 风格 condition 与 R7RS 精简兼容面；
这些基础类型与异常系统稳定后再补 `case-lambda`、record 构造与标准库操作。

## 4. 值命名空间与字面量

- 词法绑定用唯一 binding id；模块全局用唯一 gid；不按源名字跨 pass 查表；
- 当前字面量支持 fixnum/bool/null；char/string/symbol/pair/vector/bytevector
  与 quote/quasiquote 对象按 ABI 对象布局分阶段接入；
- 字符串按 R7RS 支持可变操作，字面量/常量字符串标记 immutable；
- 数值塔分阶段：fixnum + flonum + bignum → rational/complex；先稳定数值分派
  接口与对象类型码。

## 5. 验收

- 模块 require/provide 投影 host 测试 + QEMU 垂直测试；
- 未知模块/未定义 provide/绑定冲突/循环依赖诊断；
- 默认模块注入与用户显式 `(require (scheme base))` 不重复编译；
- 每个新增语法/宏同时有正例与负例测试，并更新本文件与
  `scheme-compiler.md`。
