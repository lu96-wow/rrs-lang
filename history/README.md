# lang — RISC-V 编译器与运行时

RISC-V 编译器项目。当前实现位于 `compiler/`，设计文档在 `design/`；旧设计/实现
资料归档在 `history-log/`，只作背景参考。

## 编译流水线

```text
源码 .rt
  -> lang/{rt,scheme}/reader/  两个独立后端 reader（词法/datum/module/loader）
     frontend/reader.rkt       前端 reader 选择器：按 header 选择 rt/scheme reader
  -> macro/                   reader syntax -> macro-program
  -> lang/rt/frontend-flow    declare -> parse -> check -> optimize -> storage -> lower
  -> core/                    verify/dce/cfg/liveness/weights/interference/allocate
                              -> spill -> spill-plan -> materialize -> frame -> emit
  -> core/{relax,asm-upstream,image} -> flat image
  -> QEMU / 硬件
```

所有阶段之间只交换可打印 s-exp 数据；pass 是纯函数，诊断是数据，只有 driver/CLI
边界把诊断转成异常。

## 目录

```text
compiler/
  common/      无阶段语义的底座：sexp/syntax/scope/phase/module-path/protocol-path/
               module-spec/module-graph/topo/diagnostic/compiler-site/error
  macro/       宏前端：model/binding/interface/graph/expand/expand-program/
               module-expand/phase-*/
  lang/rt/     rt 语言前端
    reader/    lexer / read-datum / module 规范化 / 文件依赖加载
    declare/   form 分类、类型语法与 struct layout、provide 解析
    parse/     context / module / expr / asm
    check/     state / unify / expr / finalize
    optimize/  constant fold / let 常量传播 / module pass
    lower/     state / expr / asm / module
    datum/     typed AST / place / storage-plan / declarations
  core/        rt 后端：IR/schema/cfg/liveness/interference/allocate/spill/
               spill-plan/materialize/frame/emit/{memory,ops,call}/verify/
               asm/asm-analysis/relax/asm-upstream/image/boot
  flow/        编译流管理层：stage 依赖/产出、数据切片、诊断短路
  driver.rkt / main.rkt   顶层 driver 与 CLI
  spec/        旧参考数据页/legacy golden
  tests/       编译器开发测试（自动发现、并行 runner）

design/        当前设计文档（入口见 design/README.md）
human-read/    架构与代码阅读笔记
history-log/   旧设计归档
runtime/       用 rt 写的运行时库（随每次编译走完整前端）
examples/      可运行样例
lang-lib/      语言默认语法模块（如 rt-default-syntax.rt）
tests/         完整 rt 语法 conformance / 负例（tests/syntax/）
refs/          本机参考资料（不入库）
```

## 当前状态

- ✔ 宏前端：reader/syntax/scope/hygiene、宏展开、命名 phase、`macro-program` +
  共享 `module-graph`/`macro-graph` 投影。
- ✔ rt 前端：`declare` / `parse` / `check` / `optimize` / `storage` / `lower`
  纯 s-exp pass；多模块 value/type require 投影、拓扑顺序与 core module 合并。
- ✔ 编译期标量常量直接使用普通宏（`define-syntax`/`begin-for-syntax`）展开为
  literal，不占运行时函数/global；`runtime/rt/object.rt`、
  `runtime/scheme/{abi,meta,objects,numbers,hash}.rt` 的 type code/ABI/metadata
  偏移常量已迁移为零参宏。
- ✔ 标量/控制流/调用/global/place/顺序 `let`/block `define-var`/char/string/bytes/
  inline asm/tailcall lowering。
- ✔ 值聚合：`struct`/`layout-struct`/`array`/`vector` 的构造、读写、整体赋值、
  按值传参、hidden sret 返回、聚合 global init（`#%image-init`）。
- ✔ 后端：verify/dce/cfg/liveness/weights/interference/allocate/spill/spill-plan/
  materialize/frame/emit/relax/image；3 字帧头、分段栈栈检查/overflow/underflow、
  tailcall、inline asm（fixed-reg/clique/spill scratch/raw item）。
- ✔ 默认语法模块 `lang-lib/rt-default-syntax.rt`：`cond`/`when`/`unless`；
  reader 自动注入并解析依赖文件。
- ✔ `racket compiler/tests/run.rkt` 并行测试与 QEMU smoke 测试。
- ✔ 统一前端首片：两个独立后端 reader（`lang/rt/reader/` 与
  `lang/scheme/reader/`，各自完整实现词法/datum/syntax/module/loader，无共享
  reader 核心或语言策略参数）＋前端 reader 选择器 `frontend/reader.rkt`
  （按 module header 的 `rt`/`scheme` 简写或 `(module ... <lang> ...)` 选择
  reader，文件扩展名不决定语言）；共享宏展开后由
  `compiler/frontend/program.rkt` 产出可打印 `frontend-program` 图（模块
  语言/角色/依赖、各语言 core、entry 路径/语言/label），入口可在图中选择
  `scheme` 或 `rt`；支持 scheme 通过 require 依赖 rt 文件/模块（boundary 边，
  rt 类型不进入 scheme 作用域，rt 模块并入 rt world），拒绝 rt→scheme
  require；scheme driver 已接入统一图分析；scheme 多 runtime module value/type
  require/provide 投影（含 record/`struct-out`）、provider-first 拓扑分析、
  冲突/replace、core 合并、
  模块 init/`__scheme-start` 与 entry 选择已实现（见
  `design/scheme-modules.md`）；rt 入口镜像 driver 也已接入统一图分析、
  独立 world-artifact 与 section linker（走 `init-desc.entry-world = rt` 分发）。
- ✔ scheme v1 垂直片（`compiler/lang/scheme/` + core scheme 切面）：reader
  quote policy、默认宏模块、declare/parse/closure/lower（拆分为 state/
  boundary/prim/control 等子模块）、16B 帧头 call/return/overflow/
  underflow、closure/box/动态 `#%app`、精确槽级 live-map/frame-layout/
  code-desc/code-map rodata、固定单栈 A/B 可搬移栈块 + 双 semispace 精确 copying
  GC（closure/box/prompt/winder/mark 对象扫描、活动栈/全局根/有界快照扫描）、
  prompt/winder/mark 正常路径与 control globals、**有界延续 capture/resume/abort**：
  prompt tag/`call-with-continuation-prompt`（含 abort handler 与 composable
  边界返回拦截）、`abort-current-continuation`、`call-with-composable-continuation`、
  `call/cc`/`call-with-current-continuation`、`call/ec`/`call-with-escape-continuation`、
  96B continuation 对象 + 有界帧切片 snapshot（`scheme-snapshot-arena`）、
  `snapshot-capture`/`resume-continuation`/`abort-to-prompt`/`resume-point`
  core 操作、精确 live-map 捕获/恢复点、winders 转移（post/pre）与 marks
  恢复、快照帧区 GC 精确扫描；`compiler/scheme-main.rkt`
  CLI 与 QEMU smoke；每模块 `(<path> #%module-init)` 按源码顺序初始化任意
  非字面量 globals（global 槽初值为 `undefined` immediate，初始化期 GC-safe），
  `__scheme-start` 按 provider-first 调用模块 init 后尾调用用户 entry，作为
  `init-desc.scheme-entry`。
- ✔ scheme v1 compiler-managed scheme→rt 边界：core 新增 `boundary-call`
  （schema/verify/liveness/live-map/emit），scheme 编译器按 rt
  frame-layout 直接建 rt 帧并写参数槽，每次调用在 caller frame 的 64B
  `boundary-state` 中保存 live-map/ctx/saved scheme 状态并通过隐藏尾参数传 rt，
  经 `x22 ctx` 切换/恢复两世界 `x23..x27`，rt 返回到 scheme 调用点 label 恢复
  世界；不再使用
  `boundary-args`/运行期 entry-desc trampoline；`boundary-entry` manifest
  （`fixnum`/`boolean`/`raw`/`addr`/`void` 转换 + leaf/may-gc flags）、
  `rt-abi-export` 可打印元数据生成与 manifest 校验、leaf/may-gc? flag
  代码生成特化、**per-call-site `boundary-state` raw frame slot**（隐藏尾参数
  传 rt 入口；无全局 live-map 写入）、scheme 后端直接消费外部
  `rt-abi-export`（不再要求目标在 scheme module code-info 中）、scheme 源码
  直接调用 rt `boundary-export` 函数、`compile-scheme-source/file` 的
  `#:runtime-sources` 已接入；
  rt runtime sources 支持多模块 require 编译（`analyze-rt-runtime-program`），
  boot 初始化 `scheme-runtime-state`/ctx GC 元数据；QEMU 测试通过
  `runtime/scheme/gc.rt` 的真实 `gc-collect-stack` 完成两次 semispace GC，验证
  live closure/box 经 hidden `boundary-state` 往返搬迁后仍可用；
- ✔ scheme 堆对象运行时（`runtime/scheme/objects.rt`，rt 实现、语义参考
  `refs/racket`）：对象头/type code、`object-alloc`（may-gc? 边界 slow path
  调用 rt GC）与 pair/list、vector、UTF-8 string、bytevector、symbol/record
  raw helper；scheme lower 以“size-only may-gc? 分配 + leaf 初始化/访问”
  组合保证 GC-safe（`lower/object.rkt` + `runtime/scheme/*.rt` 的
  `boundary-export` manifest）；已接入
  原语 `cons`/`car`/`cdr`/`pair?`/`null?`/`list?`/`length`/`list-ref`、
  `make-vector`/`vector?`/`vector-length`/`vector-ref`/`vector-set!`/
  `list->vector`、`make-string`/`string?`/`string-length`/`string-ref`/
  `string=?`/`string-append`、`make-bytes`/`bytes?`/`bytes-length`/
  `bytes-ref`/`bytes-set!`、`symbol?`/`symbol->string`/`string->symbol`/
  `box?`，以及默认宏 `list`/`vector`；GC 扫描扩展 user record 类型码 >=32；
  QEMU 测试覆盖对象构造/访问/越界 trap/移动 GC 后指针更新/构造参数跨 GC 保活。
- ✔ scheme interned symbol（语义参考 `refs/racket`/Chez）：symbol 对象 type 4
  size 24（`+8` name string、`+16` cached raw FNV-1a hash）；`quote` symbol
  在 parse 生成 `s-const`，lower 建立确定性隐藏常量 global 并在模块 init 中
  经 program-wide symbol intern table（`__scheme-start` 初始化的 vector bucket
  链 + hidden global root）规范化为唯一对象；支持 `string->symbol`、
  `symbol->string`、`symbol?`、跨模块同名字面量 `eq?`、symbol key hash 表与
  GC 搬迁后 canonical identity；共享 syntax 空列表哨兵改为宿主 `'()`，使
  `'nil`/`'()`/symbol `nil` 不再冲突；QEMU 测试见
  `compiler/tests/scheme/symbol-qemu-test.rkt`。
- ✔ scheme `case-lambda` 与 variadic lambda/define/apply：prelude 宏展开为内部
  `#%case-lambda`，每个 clause 编成独立 core function，一个 type 18 case
  closure 通过 rodata `case-desc` 按实参个数分派（源码顺序第一个匹配 clause、
  支持重复 arity）；fixed clause 精确匹配，dotted/bare rest clause 按
  `required-arity` 匹配并在 `app` caller 侧把多余实参一次性 bump 分配成
  rest list（连续 pair 块、GC slow path 复用 preceding safepoint live-map 并
  重试分派）；普通 `lambda` 与 `define` 也支持 dotted/bare rest formals；
  `apply` 构建参数 list 后经 `app-list`（按 list 长度分派、rest clause 直接
  复用 tail）调用 closure/case-lambda；所有 clause 共享 union free-key/boxed
  捕获与 GC 扫描，空 `case-lambda`/无匹配 arity/非 proper list apply 走 trap；
  QEMU 测试覆盖 fixed/rest 分派、重复 arity、rest list 内容/后续 GC、rest
  分配阶段强制 GC、variadic lambda/define、apply、闭包捕获/共享 box、嵌套
  case-lambda 与 trap。
- ✔ scheme 一等函数值与模块顶层表达式：命名模块函数可在值位置引用（parse
  `s-fun-ref`），lower 通过确定性的隐藏 global 缓存零环境 closure，程序级
  预扫描保证仅被 importer 作为值引用的 provider 函数也在其模块 init 中
  物化（同模块/跨模块 `eq?` 身份稳定、GC 搬迁后可用，QEMU 见
  `compiler/tests/scheme/function-value-qemu-test.rkt`）；新增 `module` body 表达式按
  源码顺序在模块 init 中求值（隐藏 `%top-expr` global）；默认 prelude 增加
  `letrec`/`letrec*`/named `let`/`begin0`、`cond` 的 `=>`/单表达式子句/
  空子句；原语增加 `boolean?`/`char?`/`procedure?`/`void`/`void?`。
- ✔ scheme primitive 一等值与 TCO：值位置的 primitive 在 parse 期合成模块
  局部 wrapper global/closure（exact arity -> fixed lambda；有限 arity range ->
  case-lambda；无上界变参 -> rest lambda + 隐藏递归 helper：fold/比较链/
  `apply` 参数打包/even hash pair 构造/`void`），随模块 init 初始化；
  `procedure?` 对 primitive 返回 `#t`，`apply` 支持 continuation rator
  （校验 0/1 参数列表并复用 continuation-apply dispatch，多参/非法列表 trap）；
  TCO：尾位置 direct call lower 为 core `tailcall`（slot 重叠时也用 temp 区
  搬运参数复用 frame）；动态 fixed-arity closure 调用 lower 为 `tailcall-app`
  （复用当前 frame、temp 区搬运参数、复制 hidden env、jump code-desc entry），
  rest-arity 动态尾调用先构造 rest list（GC slow path 后从 dispatch 重启）再
  复用 frame；尾位置 `apply` lower 为 `tailcall-app-list`（fixed 逐项拷贝，
  rest 复用 list tail，无分配）；QEMU 覆盖 100k 深度 direct/mutual/named-let/
  env-copy/rest-arity/apply/static-overlap 尾递归、primitive values、apply
  continuation 与 trap（见 `compiler/tests/scheme/tco-qemu-test.rkt`、
  `function-value-qemu-test.rkt`）。
- ✔ scheme record/type space（`define-struct`/`struct` 宏展开为内部
  `#%define-struct`）：编译期按 provider-first 模块顺序 + 声明顺序确定性分配
  type code（32 起）；生成 constructor/predicate/accessor value 函数，
  lowering 走 rt `record-init`/`record-set`/`record-type-p`/`record-type-ref`；
  declarations 增加 `types`/`scheme-record-decl`；require/provide 支持
  value+type space、显式 `(type x)`、`(struct-out x)`、rename/prefix/except/
  all-defined/all-from-out 与冲突/replace；多模块跨模块 record 构造/访问、
  GC 搬迁与错型 trap 已由 QEMU 测试覆盖。
- ✔ scheme 精确整数与 hash 表（语义参考 `refs/racket`）：
  `runtime/scheme/numbers.rt`（module `scheme.numbers`）实现 fixnum/bignum
  （type 15，sign + 32-bit limbs）归一化、任意精度 `+ - * quotient remainder
  modulo`、符号运算、比较/谓词/min/max 与安全 `fx*` 运算（溢出/非 fixnum trap）；
  `runtime/scheme/hash.rt`（module `scheme.hash`）实现 `equal?`/`eqv?` 与
  `equal?/eqv?/eq?` 三种 key 模式的 mutable/immutable hash 表（handle type 16
  + storage type 17，开放寻址、tombstone、原位扩容、assoc-list 构造），
  GC 扫描 handle/storage 的 key/value 窗口；lower 以 `lower/number.rkt` /
  `lower/hash.rkt` 生成 GC-safe “size query + object-alloc + leaf op” 调用；
  已接入 bignum 字面量、数值谓词/比较、多参数算术、`fx*`、`make-hash`/
  `hasheq`/`hasheqv`/`hash`/`hasheq`/`hasheqv`、`hash-ref`/`hash-set!`/
  `hash-remove!`/`hash-clear!`/`hash-length` 等，QEMU 覆盖大整数符号/除法/GC
  搬迁、hash 扩容/删除/immutable copy/GC 与错误 trap。
- ✔ scheme 复合常量与字面量：`quote` 常量图与 reader 字面量统一为 `s-const`
  可打印描述符（null/boolean/integer/char/symbol/string/bytes/vector/pair），
  每处常量分配确定性隐藏 global，模块 init 按依赖顺序以 GC-safe “分配 +
  leaf 初始化”构造；支持 `'()`/列表/虚线对/vector/UTF-8 string/bytevector
  literal、嵌套 bignum/符号/字符串/字符、以及跨 GC 搬迁；补 `case` 宏与
  `member`/`memv`/`memq`、`append`（`%append2` 二元 copy/link lower）和
  `quasiquote`/`unquote`/`unquote-splicing`（模板/dotted/vector 支持，
  unquote 内表达式正常宏展开）；QEMU 测试见
  `compiler/tests/scheme/constant-qemu-test.rkt`。
- ✔ alloc slow path 已迁到 rt GC：`alloc` IR 携带函数级 raw
  `alloc-boundary-state` 槽，slow path 通过 `boundary-call` 调用
  `scheme.gc/gc-collect-boundary`；删除生成 asm 的 `emit/scheme-gc.rkt` 及旧
  `scheme-heap-from/to`/`scheme-current-live-map` boot 变量；scheme 编译默认带
  rt runtime world，driver 缓存 rt world 产物并分开 emit rt/scheme 后合并
  asm/data items；引入固定角色 `x22 ctx`（per-process context 指针），boot
  初始化，boundary-state+8 保存/恢复 x22，boundary 代码不再引用静态
  `world-context` label。
- ✔ 独立 world-artifact / section 表 linker / 双世界 `__init`：rt 与 scheme
  分别产出 printable `world-artifact`（共 14 个命名 section：boot / rt-text /
  scheme-text / scheme-data / scheme-rodata / boundary-rodata / stack / heap /
  world-context / rt-stack / rt-arena 等）；`linker.rkt` 校验 section 表、
  连续放置 code sections、独立放置 data sections 并生成命名段 image；`init-desc`
  以标签相对偏移放在 `boundary-rodata`，boot 只读 `init-desc` 并对齐最小 rt
  固定寄存器后跳编译器生成的 `__init`；`__init` 走普通 rt ABI 调用
  `runtime/scheme/world_init.rt` 的 `rt-world-init`/`scheme-world-init`，再由
  `init-desc` dispatch 到 scheme/rt entry（QEMU 测试覆盖）；world-artifact
  支持文件序列化/读回校验，`compiler/link.rkt` 可读取独立 `.world` 文件并
  组合 image；relaxation 已按 section align/start 计算跨 section 距离。
- ✘ `layout-bind`/`bind-rt-entry` 的 driver/link 消费、label space module-graph 投影。
- ✘ hole/bss 正式段、完整运行时栈段服务（code-map 精确线性查找已实现，二分优化后续）。
- ✔ scheme 固定单栈与可搬移函数帧：活动栈由 A/B 两个固定大小栈块组成，
  调用/动态调用/尾调用检查失败打印 `STACK OVERFLOW` 停机；GC 通过 rt 将有效
  帧区整块搬移到另一块并更新 ctx/boundary-state/prompt 的栈基址，帧内保持
  seg-relative 链接（Chez `copy_stack` 模型，为后续分代 GC 保留可搬移帧）。
- ✔ scheme 有界延续：`call-with-continuation-prompt`/`abort-current-continuation`/
  composable/`call/cc`/`call/ec`、winders post/pre 转移、prompt 边界返回组合与
  多 shot 快照恢复；QEMU 测试见 `compiler/tests/scheme/continuation-qemu-test.rkt`。
- ✘ scheme 后续：整栈 snapshot continuation（当前为 prompt 帧边界到 top-end 的
  有界帧切片）、snapshot 池化/压缩（不可达块回收/free-list 已实现）、多逻辑进程调度、更多对象 API/prelude/REPL、
  error/异常协议、多值/关键字/optional、flonum/ratio/complex、堆扩容/分代/弱引用、
  submodule/动态 require 与模块路径 alias 归一（边界/init/段契约见
  `design/scheme-rt-boundary.md` / `scheme-v1.md`）。

## 跑

编译报错默认显示错误类型和用户源码位置；加 `--debug-errors` 附加编译器自身
源码位置用于调试，规范见 `design/diagnostics.md`。

```sh
# 全量测试：自动发现、raco make 预编译、多进程并行、每测试 300s 超时
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
racket compiler/tests/run.rkt -c core,rt -j 4

# 单入口编译：.rt -> flat image（依赖由 require 自动加载）
racket compiler/main.rkt examples/rt/app.rt -o /tmp/app.bin
timeout 3 qemu-system-riscv64 -machine virt -nographic -bios none -kernel /tmp/app.bin

# 查看 core IR / asm
racket compiler/main.rkt path.rt --core
racket compiler/main.rkt path.rt --asm

# scheme v1 多模块/混合程序：.scm -> flat image
racket compiler/scheme-main.rkt path.scm -o /tmp/app.bin
racket compiler/scheme-main.rkt path.scm --core
racket compiler/scheme-main.rkt path.scm --asm

# 独立 world artifact 落盘 + standalone linker -> flat image
racket compiler/scheme-main.rkt path.scm --emit-worlds /tmp/worlds
racket compiler/link.rkt /tmp/worlds/scheme.world /tmp/worlds/rt.world -o /tmp/app.bin
```

`tests/syntax/` 是按 `design/rt-syntax.md` 组织的完整语法与负例，运行约定见
`tests/syntax/README.md`。

外部依赖：`../racket-s-compiler/riscv/riscv-compiler`（含 `riscv-asm`、
`riscv-help`、`tools/instruction-effects`）。只有 `compiler/core/riscv-api.rkt`
直接依赖它。
