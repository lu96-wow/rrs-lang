# scheme 前端多模块：value/type require/provide 投影与 program 合并

> 状态：v1 多 runtime module、value/type 投影与模块初始化/`__scheme-start`
> 已实现并接入统一前端图/driver。
> 代码：`compiler/lang/scheme/{forms,imports,provides,program,lower}.rkt`；
> 测试：`compiler/tests/scheme/{multi-module-test,module-init-test}.rkt`。
> 相关：`scheme-syntax.md`（语言核心与模块协议）、`frontend-program.md`
> （统一程序图/入口选择）、`module-names.md`（space/冲突/replace）、
> `module-letrec.md`（模块 letrec 环境）。

## 0. 结论

scheme 前端从“一个 runtime 模块”升级为“按共享 module-graph 拓扑顺序分析多个
scheme runtime 模块”：

```text
macro-program（多模块 syntax）
  -> 选 scheme runtime 模块集合
  -> 按 runtime-phase 依赖边拓扑排序（provider 先于 importer）
  -> 逐模块 provider-first：
       project-scheme-imports   provider exports -> scheme-imports
       declare                  安装 imports + 本地 letrec + 解析 provides
                                -> scheme-declarations
       parse                    作用域已解析的名字 -> raw scheme-module
       closure/lower            -> core-module（标签带模块路径）
  -> 合并 core-module（函数拼接、globals 按 label 去重）
  -> entry 模块选择入口函数 -> scheme-program-analysis
```

关键决定：

1. **投影 `value` + `type` space**：value 声明包含函数和 module global，
   type 声明包含用户 record；macro space 继续由共享宏前端处理；label space
   留给后续阶段，显式 label selector 在本投影中忽略。`(type x)` 与
   `(struct-out x)` 已接入 record 导出/导入。
2. **跨世界 require 不作为 value 依赖**：scheme require 的 rt 模块由统一前端图
   标记为 `boundary` 边，并进入 rt world 编译闭包；scheme imports 投影找不到
   该 provider 的 scheme declarations 时直接跳过，不把 rt 名字投影进 scheme。
3. **名字身份跨模块保持 provider 标签**：import binding 直接携带 provider 的
   function/global key 与 label（`scheme-module-ref path name` /
   `(path name)`），importer 的调用/全局引用在 parse 后直接指向 provider 的
   core label；core 合并后无需二次解析。
4. **冲突默认报错，`replace` 是唯一覆盖方式**：import-import、import-local、
   export-export 同名不同身份都产生诊断；`(replace (require ...))` /
   `(replace (provide ...))` / `(replace (#%define-values ...))` 按 form 范围
   替换旧的同名数据。
5. **全部输出可打印 s-exp**：declarations/imports/exports/analysis 都是 tagged
   list；模块顺序、声明顺序、导入/导出顺序按源码/provider-first 顺序确定。

## 1. 数据形状

### 1.1 `scheme-declarations`

```scheme
(scheme-declarations
  (path <module-path>)
  (funs    ((scheme-fun-decl <key> <name> <label> <arity>) ...))
  (globals ((scheme-global-decl <key> <name> <label>) ...))
  (types   ((scheme-record-decl <key> <name> <type-code> <fields>) ...))
  (exports ((scheme-export-decl <name> <space> <key>) ...))   ; space = value | type
  (imports ((scheme-import-decl <local> <space> <key> <kind> <label>
                                <source-path> <export-name>) ...)))
```

- `funs`/`globals`/`types` 只包含**本模块定义**，按源码顺序；imported 名字不进入
  这些列表，因此 entry 选择只看本地函数。
- `exports` 是解析 provide 后的有效导出，按首次导出顺序；`space` 是 `value`
  或 `type`。`key` 是 `(scheme-module-ref <defining-path> <defined-name>)`，
  重导出/rename 后 key 仍指向最初定义模块。
- `imports` 是按 require 投影、应用冲突/replace 后的有效导入；它同时保存
  `kind`（`fun` / `global` / `type` / `boundary`）和 provider `label`，供：
  - importer declare 安装正确 payload；
  - 后续模块 re-export 时按 key 找到实际 label（不需要把所有 provider 声明
    复制进当前模块）。

### 1.2 `scheme-imports` 投影结果

```scheme
(scheme-imports
  (bindings ((scheme-import-decl ...) ...)))
```

`project-scheme-imports` 的输入是当前 `macro-module` 和
`path -> scheme-declarations` hash；输出 `(values scheme-imports diagnostics)`。
诊断是数据，不抛异常；只有 driver/frontend 边界把它转成异常。

### 1.3 `scheme-program-analysis`

```scheme
(scheme-program-analysis
  (entry-path <module-path>)
  (modules    ((<module-path> <scheme-analysis>) ...)) ; provider-first 顺序
  (core-module <combined core-module>)
  (entry       (scheme-entry <key> <label>))          ; 用户入口函数
  (start-label __scheme-start))                       ; 编译器入口 wrapper
```

`modules` 按拓扑分析顺序保存每个模块的完整 `scheme-analysis`（含 declarations/
raw/core/entry），可用于测试和后续模块级初始化规划。`core-module` 的 path 是
entry 模块路径；函数按 provider-first 顺序拼接；globals 先按出现顺序拼接并
按 label 去重（四个 `%scheme-control` 公共 globals 只保留一份）。

## 2. 顶层 form 与 replace 规范化

`forms.rkt` 的 `effective-scheme-forms` 把 module body 规范化为
`((form replace?) ...)`：

- 递归展开 module 顶层 `begin`；
- 遇到 `(replace form)` 时递归展开 `form` 并把 `replace?` 置为 #t；
- 对 `#%define-values`，若 `replace?` 存在则先删除此前同名的有效定义，再追加
  本次定义；非 replace 的重复定义仍保留，由 declare 报 duplicate 诊断；
- `require`/`provide` 原样保留（带 replace?），供 imports/provides 投影分别
  应用自己的 replace 规则。

declare 和 parse 都使用同一份有效 form 列表，避免“declare 看到 replace 后的
定义、parse 还看到旧定义”的状态分叉。

## 3. require 投影

### 3.1 输入与选择

`project-scheme-imports` 只处理 runtime phase 的 require：

1. `effective-scheme-forms` 中扫描 `(require spec ...)`；
2. 每个 spec 经 `parse-require-spec`（共享 `common/module-spec.rkt`）；
3. `require-spec-items` 展开显式 phase，只取 `phase-runtime`；
4. 对每个路径查找 `provider-decls`：
   - 宏模块、默认语法模块、rt 模块没有 scheme provider declarations -> 跳过；
   - 有 scheme declarations 的 provider -> 用其 `exports` 解析 selector。

支持的 selector 与共享协议一致：裸路径、`only-in`、`rename-in`、`prefix-in`、
`except-in`、`struct-out`、`for-phase runtime`。裸名字同时可匹配 value/type
导出；显式 `(value x)` / `(type x)` 精确匹配；显式 label/macro 等未支持 space
不归 scheme 投影报错。

### 3.2 查找 provider 声明

provider export 只存 key；实际 label/kind 查找顺序：

1. value space：provider 本地 `funs` -> `fun` + fun label；本地 `globals` ->
   `global` + global label；provider 自己的 `imports` -> 转发的 `kind` + `label`
   （支持任意层 re-export / rename-out）；
2. type space：provider 本地 `types` -> `record-type` + type-code/fields；provider
   自己的 `imports` -> 转发的 record-type payload。

都找不到时产生 `scheme-require` 诊断
`provider <path> has no declaration for export <local>`。

### 3.3 冲突与 replace

投影按 require form 源码顺序累计 import bindings：

- 同 `(space local)` 且同 key：幂等，不产生新条目；
- 同 `(space local)` 但 key 不同：普通 require 产生冲突诊断（当前实现文案为
  `conflicting value imports for <local>`）；`(replace (require ...))` 包住的
  form 用新 import 覆盖旧值；
- 显式 selector 缺失：value 报 `no such value export: <name>`，type 报
  `no such type export: <name>`。

### 3.4 安装到 declare 环境

`declare-scheme-module #:imports` 接收 `scheme-imports`：

- 在本地定义安装前，用 `macro-module-scope` 把每个 import 以 local 名安装到
  scope-world 的 value/type space；value binding payload 是
  `scheme-fun-binding` / `scheme-global-binding`（或 rt boundary binding），
  type binding payload 是 `scheme-record-binding`，携带 provider key/label；
  显式 `(type x)`/`struct-out` 导入会安装 record type 与生成 value 绑定；
- 本地定义安装时检查同名 import：
  - 普通本地定义同名 import -> 诊断 `import conflicts with local definition`；
  - 若本地定义位于 `(replace (#%define-values ...))` 下，该同名 import 在安装前
    被移除，本地定义生效；
- 本地定义仍按模块 letrec 在 parse body 前全部安装；重复本地定义（非 replace）
  仍报 `duplicate module definition`。

parse 通过共享 scope resolution 拿到 import binding 后：

- 函数调用位置 -> 直接 `s-call` 到 provider function label；
- 值引用/set! 位置 -> `s-global` / `s-set-global` 到 provider global label；
- record 类型位置 -> 直接使用 provider `scheme-record-binding` 的 type-code/fields；
- 因为 key/label 都是模块限定的，跨模块同名字符串不会冲突。

## 4. provide 投影

`project-scheme-provides` 消费当前模块有效 `provide` forms、本地定义顺序列表
`((name space key) ...)` 和有效 imports：

- 没有任何 `provide` form：默认导出全部本地定义（保持 v1 既有行为），按本地
  定义源码顺序；
- 有 `provide` form：按源码顺序解析所有 spec：

| spec | 行为 |
|---|---|
| `x` / `(value x)` | 查本地定义或 import 的 value 绑定，导出其 key |
| `(type x)` / `(struct-out x)` | 导出 record 类型及 constructor/predicate/accessor value 绑定 |
| `(all-defined-out)` | 导出全部本地 value/type 定义 |
| `(all-from-out p ...)` | 导出 source-path 匹配的 imports；无路径表示全部 imports |
| `(rename-out [spec new] ...)` | 对 spec 产出的每个 export 改名 |
| `(prefix-out pre spec ...)` | 给每个 export 名加前缀 |
| `(except-out spec n ...)` | 排除匹配的名字（裸名字排除所有 space） |
| `(for-phase runtime spec ...)` | 运行时 phase 导出；其他 phase 忽略 |

冲突与 replace：

- 同 `(space name)` 同 key：幂等；
- 同 `(space name)` 不同 key：诊断 `conflicting exports for <name>`；
- `(replace (provide ...))`：先按被包装 form 实际产出的 `(space name)` 删除旧
  export，再安装新 export（旧 export 和顺序项都移除）；
- 未定义导出：裸名字报 `undefined export`，显式 `(value x)` / `(type x)` 报
  对应 `undefined ... export`。

其他显式 space（`macro`/`label`）不由 scheme 投影导出/报错，留给对应 consumer。

## 5. 模块顺序、核心合并与入口

### 5.1 拓扑顺序

`program.rkt` 从 `macro-program-source-order` 中选出
`scheme-runtime-module?` 的模块：

- 至少含 `#%define-values` 的 scheme 模块，或
- 无宏定义的纯协议/重导出模块（`macro-module-definitions` 为空）。

依赖顺序使用共享 `module-graph-order`，边过滤条件：

```text
phase = runtime
且 from ∈ scheme runtime modules
且 to   ∈ scheme runtime modules
```

因此 scheme→rt boundary require、宏模块 require 不参与 scheme runtime 拓扑
顺序；runtime value/type require cycle 在拓扑阶段报 `module dependency cycle` 诊断
（若裸 require 可能先被宏前端的 macro require cycle 捕获，属于共享宏协议
语义）。

### 5.2 逐模块分析与合并

按拓扑顺序：

```text
imports = project-scheme-imports(mm, decls-by-path)
analysis = analyze-scheme-module(mm, #:imports imports)
decls-by-path[path] = analysis.declarations
```

任一模块产生诊断立即短路返回。全部分析成功后：

- 函数列表按 provider-first 顺序 append；label 带模块路径因此天然唯一；
- globals 按出现顺序 append 并按 label 去重；公共 control globals 只保留首次
  出现；
- 合并 core-module 的 path 设为 entry-path；
- 追加编译器生成的 `__scheme-start` 函数（见 §5.4）。

### 5.4 模块初始化与 `__scheme-start`

每个有本地 globals 的模块在 `lower-scheme-module` 中生成一个普通 scheme core
函数：

```scheme
(<module-path> #%module-init)     ; 0 参数，普通 scheme fun/meta
```

- 模块 globals 在 `scheme-data` 中全部以安全的立即数 `undefined`
  (`scheme-imm-undefined`) 初始化，而不是 0；因此在任何初始化分配触发 GC 时，
  尚未初始化的 global 槽仍是合法 tagged immediate，不会触发严格 GC 的指针
  trap；
- `<module-path> #%module-init` 按源码顺序 lower 每个 global initializer，并用
  `global-set` 写入对应模块限定 global 槽；初值可以是任意可 lower 表达式
  （box/closure/调用、跨模块引用等），不再限制为立即数字面量；
- initializer 内的 lambda 由 closure pass 扫描并归属于
  `<module-path> #%module-init` 的 owner label；被分配的对象与模块 init 函数
  的 safepoint/live-map 正常受 GC 精确管理；
- `__scheme-start` 是编译器生成的 0 参数 scheme 函数：按 provider-first 模块
  顺序对每个存在 globals 的模块调用 `<module-path> #%module-init`（每次调用前
  发 safepoint），然后 `tailcall` 用户入口函数；顶层 fake frame 的
  `SFP[0]=halt` 保持不变，因此用户 entry 的返回值直接回到 boot halt；
- `scheme-program-analysis.entry` 保留用户入口 `(scheme-entry key label)`；
  `start-label` 是 `__scheme-start`。统一前端图的 `entry.label` 仍表示用户入口
  label，scheme world 的 dispatch entry（`init-desc.scheme-entry`）使用
  `__scheme-start`；
- 入口函数必须 0 参数，否则 frontend 报诊断（wrapper 以 0 参数尾调用入口）。

### 5.3 入口选择

- entry module 来自统一前端图/reader 的入口信息；直接调用
  `analyze-scheme-program` 未给入口时取 source-order 第一个 scheme runtime
  模块（与 rt frontend 默认一致）；
- entry path 必须是 scheme runtime module，否则诊断；driver 仍要求整体入口
  语言为 scheme；
- entry 函数由入口模块 `scheme-declarations-entry` 选：优先本地 `main`，否则
  第一个本地函数；入口函数必须 0 参数；
- 非入口模块不要求有 `main`，也不会参与入口选择。

## 6. 与统一前端图/跨世界边界的关系

- `frontend/program.rkt` 对全部 scheme runtime modules 调用
  `analyze-scheme-program`，把合并后的 scheme core 放进
  `frontend-program.scheme-core`，入口 label 放进 `entry.label`；
- scheme module require rt module：reader/宏前端/模块图记录模块与 `boundary`
  依赖边，rt 模块进入 `analyze-rt-runtime-program` 的 rt world；scheme import
  投影跳过该路径的 scheme value 声明，rt 侧由 rt-first 分析投影
  `boundary-export` 声明给 scheme import（直接调用）；
- rt require scheme 仍由 frontend 图直接拒绝；
- 文件级多模块由前端 reader 选择器按 header 语言选择 rt/scheme 后端 reader 加载依赖，scheme 多模块文件
  编译走同一 `compile-scheme-file` 流程（根模块是 entry）。

### 6.1 rt struct 与 scheme record 不互通

- rt `struct` / `layout-struct` 是无 GC 的裸内存布局组合类型，属于 rt
  `declare` 的 type space（`type-decl`/`struct-decl`），支持按值传参/sret/
  `make`/`field-ref`；
- scheme record 是 GC 管理的 heap object（对象头 + type code + 全 value 字段），
  属于 scheme 自己的 type space；其值不能被当作 rt struct 传入 rt，反之亦然；
- 多模块 require/provide 只在同一语言世界内投影：scheme require rt 模块仅产生
  boundary 依赖，不导入 rt 的 value/type 声明；scheme 的 `type` space
  服务 scheme 模块间 record/type 导出与编译期 type code 分配，不合并 rt
  `struct-decl`；
- 跨世界边界只传 raw 标量/地址，rt 不构造或扫描 scheme 对象。

## 7. 当前限制与后续

已完成：

- 多 scheme runtime module 的 value/type require/provide 投影、selector/rename/
  prefix/only/except/struct-out/all-defined/all-from-out/for-phase runtime；
- provider-first 拓扑分析、core 合并、entry 选择、跨模块函数/global/record 引用与
  set!、QEMU 运行验证；
- 冲突诊断、replace require/provide/local define、文件级多模块 scheme require；
- 模块级 init 函数、任意非字面量 global initializer、复合常量/符号常量图、
  GC-safe 未初始化 global 根、`__scheme-start` 包装与 `init-desc.scheme-entry`
  接线、QEMU 验证；
- scheme record/type space：`define-struct`/`struct` 与 record 类型码 32 起确定性
  分配、type/value 导出/导入（含 `(type x)`、`struct-out`）、selector/冲突/
  re-export 规则与 rt struct 完全独立（见 §6.1）。

后续：

1. **完整模块路径 alias 归一**：符号模块路径与文件路径模块身份统一（当前
   reader/file loader 已有绝对文件模块路径；跨文件符号路径别名待补）；
2. **子模块/动态 require**：v1 不做 submodule/动态加载；
3. **prelude 多模块化与标准库扩展**：默认语法/prelude 目前由 reader 注入，
   后续可按普通 scheme 模块走同一投影继续扩展。

## 8. 不变量

| ID | 不变量 |
|---|---|
| SMM1 | scheme 多模块按 runtime-phase 依赖拓扑 provider-first 分析；跨世界/宏模块依赖不参与 scheme runtime 排序 |
| SMM2 | module 名字身份由 `(path, name)` 决定；跨模块引用直接解析到定义模块的 key/label；re-export 保留最初定义 key |
| SMM3 | scheme 投影 value + type space；显式 label/macro selector 不由 scheme 消费；跨世界 rt require 不向 scheme 投影名字 |
| SMM4 | import/local/export 冲突默认诊断；replace 仅对包装的 form 生效并移除旧数据 |
| SMM5 | declarations/imports/exports/analysis 全部是确定顺序、可打印 s-exp；诊断是数据 |
| SMM6 | 合并 core 的 globals 按 label 去重且保持首次出现顺序；函数按 provider-first 顺序 |
| SMM7 | entry 必须是 scheme runtime module，入口函数只从该模块本地函数选择且必须 0 参数；非入口模块无需入口函数 |
| SMM8 | 有 globals 的模块生成 `(<path> #%module-init)`，按源码顺序写初始化值；所有 global 槽初始为 `undefined` immediate 以保证初始化期 GC 安全；`__scheme-start` 按 provider-first 调用模块 init 后尾调用用户 entry |
| SMM9 | scheme record/type space 与 rt struct/type space 完全独立；跨世界只允许 boundary raw 调用，不互导或互传组合对象 |
