# 统一前端：reader → 语言 reader → 程序图 → 入口选择 → 统一后端

> 状态：统一前端图 + 双入口 driver 已实现。reader 架构为两个独立后端
> reader（`lang/rt/reader/`、`lang/scheme/reader/`，各自完整实现，不共享核心、
> 不用策略参数）＋一个前端 reader 选择器 `frontend/reader.rkt`（按 module
> header / 缩写标签选择后端 reader 并委托整模块/文件读取）；统一前端图在
> `compiler/frontend/program.rkt`，支持混合模块语言节点、boundary 边分类、
> rt→scheme require 拒绝、按语言前端分析、以及 scheme/rt 两种入口语言选择。
> scheme driver 已把 runtime sources 与用户 rt 模块合并进同一统一图分析；
> rt driver 也已接到同一统一图，并与其他 world 一样产出独立 world-artifact，
> 再由 section linker 组合成 flat image（rt 入口使用 `init-desc.entry-world = rt`
> 的 `__init` 分发路径）。
> scheme 多 runtime module 的 value require/provide 投影、拓扑分析与 core 合并
> 已实现（见 `scheme-modules.md`）。

## 1. 构造流水线

```text
source text / files
  -> frontend reader selector       compiler/frontend/reader.rkt
       scan top-level form boundaries + module header/shorthand language
  -> select independent backend reader
       lang/rt/reader/              full rt reader/loader: quote rejected,
                                    rt default syntax
       lang/scheme/reader/          full scheme reader/loader: quote allowed,
                                    scheme default syntax
  -> syntax modules + dependency graph
  -> shared macro frontend          expand-program
       macro-program + module-graph + macro-graph
  -> unified frontend program graph compiler/frontend/program.rkt
       per-module language (rt | scheme), role (runtime | macro), dependencies
       per-language frontend analysis (rt core / scheme core)
       entry selection: path + language (scheme | rt) + entry label
  -> unified core backend           verify/.../frame/emit
  -> world artifacts + section linker
  -> flat image
```

## 2. 独立后端 reader 与前端选择器

- `compiler/lang/rt/reader.rkt` + `reader/`：完整独立的 rt 后端 reader：
  tokenizer/datum/syntax/module/loader 全在 rt reader 内；固定 language `rt`、
  拒 quote/quasiquote、固定注入 `lang-lib/rt-default-syntax.rt`、拒绝非 rt
  module。没有可选语言策略参数。
- `compiler/lang/scheme/reader.rkt` + `reader/`：独立的一份 scheme 后端 reader：
  固定 language `scheme`、支持 quote/quasiquote、固定注入
  `lang-lib/scheme-default-syntax.scm`、拒绝非 scheme module。它与 rt reader
  不共享核心实现。
- `compiler/frontend/reader.rkt` 是**前端 reader 选择器**：
  - 对字符串：识别首个 `rt`/`scheme` 缩写，或按顶层 form 分割后用 module
    header 的 lang 字段选择对应后端 reader；每个 module 块交给选中的 reader
    读取并规范化，selector 只合并返回的 default modules + user modules；
  - 对文件/依赖：按 header 选择 reader；`read-program-file` 递归遍历依赖时
    每个依赖文件重新按 header 选择 reader（支持 scheme 文件 require rt 文件），
    并把对应语言的默认语法模块集合传给所选 reader；
  - 支持 `rt`/`scheme` 简写和 `(module <path> rt|scheme ...)` 完整写法；
    文件扩展名不决定语言（`.src` 等任意扩展名同样可用）；
  - selector 自己只做轻量顶层边界/header 扫描，不实现 datum 解析/语言策略。
- 默认语法模块只注入给同语言模块（rt reader 只注入 rt default，scheme reader
  只注入 scheme default；selector 按语言 partition defaults）。
- **scheme -> rt require 作为 boundary 依赖**：scheme 模块可以 require rt 文件/
  模块，rt 模块及其依赖进入 rt world 编译闭包；rt 的类型/struct/global 不进入
  scheme 作用域，scheme 仍通过 `%rt-call` / boundary manifest 调用 raw entry。
- `rt -> scheme` 跨世界 require 由 frontend 图直接拒绝。

## 3. 统一 frontend program graph

输入是共享宏前端产出的 `macro-program`（带同步模块图和每个模块的
`macro-module-lang`）：

```scheme
(frontend-program
  (entry (entry (path <module-path>)
                (language rt | scheme)
                (label <entry-label>)))
  (modules
    ((frontend-module
       (path <module-path>)
       (language rt | scheme)
       (role runtime | macro)
       (runtime? b)
       (dependencies (<module-path> ...))
       (entry? b))
      ...))
  (module-graph <printable module-graph datum>)
  (worlds
    (worlds
      (rt-present? b)
      (rt-core <core-module | ()>)
      (rt-entry-label <label | #f>)
      (scheme-present? b)
      (scheme-core <core-module | ()>)
      (scheme-entry-label <label | #f>))))
```

规则：

- 每个模块语言来自 reader 规范化后 module form 的 lang 字段；
- 只有对应语言 runtime module 进入该语言前端；纯宏模块作为 graph node 保留
  但标记 `macro`；
- runtime 依赖来自共享 `module-graph` 的 runtime phase 投影，每条依赖标为
  `same-world` / `boundary` / `unknown`；
- 跨语言边只允许 `scheme -> rt`，反向直接产生 frontend diagnostic；
- `scheme` runtime modules 走 scheme 前端，`rt` runtime modules 走 rt 前端；
- 入口路径优先取 reader 标记的根模块，否则取第一个 runtime module；
- 入口模块语言决定 `entry.language`；对应前端必须产生 entry label，否则返回
  `frontend` 诊断；
- graph 全部是可打印 s-exp（module-graph 先投影为 datum，core module 本身
  可打印）。

## 4. 当前已接入与后续

已接入：

- `compiler/scheme-driver.rkt` 读取用户程序 + runtime source modules 合并为一个
  统一 program 后调用 `analyze-frontend-program`；required rt modules 与 runtime
  world 一起分析/后端编译，derived `rt-abi-export` 包含用户 rt 函数；scheme
  driver 校验入口语言为 scheme；
- `boundary.rkt` 支持绝对文件路径模块标签的 boundary-entry 名称编码
  (`//var/.../helper.rt/fn` ↔ `(/ var ... helper.rt fn)`)；
- `compiler/tests/frontend/program-test.rkt` 覆盖：
  - 同一程序中 rt runtime module + scheme runtime module + scheme `require`
    rt module 的 boundary 边；
  - scheme entry 选择与双 world core；
  - rt entry 选择（rt entry label 来自 rt 前端）；
  - rt -> scheme require 被 frontend 拒绝；
  - 缺入口函数的 frontend 诊断；
  - graph 打印/重新读取仍是有效 graph；
- `compiler/tests/frontend/cross-language-test.rkt` 覆盖：
  - 源串中 scheme module require rt module，scheme 直接调用 `boundary-export`
    函数，QEMU 运行确认边界调用；
  - 文件级 scheme `.scm` require rt `.rt` 文件（混合 reader 按语言注入默认语法/
    编译 rt world），QEMU 运行确认。

已接入的 rt 入口：

- `compiler/driver.rkt` 现在走 `analyze-frontend-program -> rt core -> 独立 rt
  world-artifact -> linker`；不再使用旧的 `analyze-rt-program + boot-items +
  make-image` 旁路；
- rt-only 镜像的 `__init` 在生成代码里直接初始化 rt 固定栈/假帧/context，
  不依赖 scheme runtime world；`init-desc` 保持固定 176B 布局，未使用的
  scheme world 字段填 0，入口分发走 `entry-world = rt` 分支；
- rt 入口镜像的 section 表为 `boot / rt-text / rt-data / rt-rodata /
  boundary-rodata / world-context / rt-stack / rt-arena`（无 globals/rodata
  时对应空 section 被省略），可独立写成 world-artifact 后离线链接。

后续：

1. 多语言文件依赖的逐模块 reader policy 已按 module header 语言精确判断
   （rt/scheme 简写与 `(module ...)` 完整写法）；进一步可支持完整符号模块
   路径与文件路径的 alias 归一；
2. scheme 多 runtime module value require/provide 投影已实现（见
   `scheme-modules.md`）；后续扩展 type/label/record space 与模块初始化 wrapper；
3. 常量图/module 初始化 wrapper `__scheme-start`。
