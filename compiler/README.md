# compiler

Racket 宿主 RV64 裸机交叉编译器。内部实现使用 struct / vector / hash，s-exp
只通过 `common/printable.rkt` 作为显式打印/导出能力出现在边界。

## 架构

```text
design/ + compiler/abi/           ABI 与语言/模块规范
        ↓
compiler/common/                  可打印能力、syntax/scope、路径、模块图、诊断
        ↓
compiler/reader/ + frontend/      共享策略 datum reader、rt/scheme 入口、混合 selector
        ↓
compiler/macro/                   scope/hygiene、phase 求值、宏展开、模块协议/图
        ↓
compiler/lang/rt/                rt typed AST + rt-interface 产物（lang/scheme/ 独立 scheme 前端 + rt-import）
        ↓
compiler/backend/rt/             rt LIR → analyzer → liveness → regalloc → assign → emit
compiler/backend/scheme/         scheme Core IR → LIR → optimize/liveness/regalloc/assign → emit + GC
        ↓
compiler/backend/rv64/           target/frame/metadata/jump/image 基础设施
        ↓
compiler/driver.rkt              rt/scheme source/file → flat RV64 image 驱动
```

规范入口：`design/rt-world.md`（rt）、`design/rt-abi.md`、`design/rt-interface.md`、`design/scheme-abi.md`、`design/scheme-world.md`。

### 分层说明

- `abi/`
  - `riscv64.rkt`：ISA profile、寄存器表、固定寄存器角色；
  - `raw.rkt`：rt raw frame/segment ABI 常量与 `raw-abi-version`；
  - `scheme.rkt`：scheme tagged value/object/type/frame-layout ABI 常量与编码 helper；
  - `layout.rkt`：聚合 `raw.rkt` + `scheme.rkt` 的 facade。
- `common/`
  - `printable.rkt`：`prop:printable` 能力，`printable->datum` / `printable->string`；
  - `scope-set.rkt`、`syntax.rkt`、`scope.rkt`：struct syntax、scope-set、scope-world、
    binding/hname 与卫生解析；
  - `path.rkt`：`path-value` 模块路径与文件路径边界转换；
  - `module-spec.rkt`：require/provide spec 的 variant struct；
  - `module-graph.rkt`、`topo.rkt`：hash 索引模块图与确定性拓扑排序；
  - `compiler-site.rkt`、`diagnostic.rkt`、`error.rkt`：结构化诊断与异常边界。
- `reader/`
  - `policy.rkt`：显式 rt/scheme reader policy；
  - `datum.rkt`、`syntax.rkt`：共享词法/数据解析，直接构造 struct syntax；
  - `module.rkt`、`loader.rkt`：module 归一化、默认语法模块注入、文件依赖遍历与环检测；
    协议表单路径归一化统一在 `common/module-spec.rkt`；
  - `rt.rkt`、`scheme.rkt`：按语言入口。
- `frontend/reader.rkt`：混合顶层文件/程序 selector。
- `macro/`
  - `model.rkt`、`phase-store.rkt`、`initial-env.rkt`、`context.rkt`；
  - `bindings` / `interface` / `protocol-projection` / `module-expand`；
  - `syntax-plan` / `syntax-rules` / `syntax-case` / `quasiquote` / `phase-eval` / `phase-expand`；
  - `expand-program` / `expand-basic` / `expand` / `graph` / `host-module`。
- `lang/rt/`：`declare.rkt`（模块/绑定 id、require/provide 投影、签名与入口）、
  `raw-ast.rkt`（raw AST）、`parse.rkt`（expression → raw AST，函数内 dense local-id）、
  `types.rkt`（类型与整数字面量 ivar 统一）、`check.rkt`（raw → immutable typed AST）、
  `interface.rkt`（rt 编译器 raw 接口产物：导出函数/global/模块 init/frame ABI，
  不含 scheme 转换/GC 语义）、`interface-io.rkt`（版本化文件编解码）、
  `frontend.rkt`（facade）。
- `lang/scheme/`：scheme 独立前端（`ast.rkt`/`parse.rkt`/`frontend.rkt`）与
  `rt-import.rkt`（消费 `rt-interface` 的 raw 导出解析/init 拓扑；不含转换/GC）；
  scheme ABI 编码由 `compiler/abi/scheme.rkt` 提供；`compiler/backend/scheme/`
  已实现完整 scheme 后端。
- `lang/scheme-runtime/`：scheme 低层方言 `scheme-runtime` 的 AST/parser
  （raw u64、显式内存、external label、固定寄存器 intrinsic、raw globals、
  直接 raw 函数；无 GC/分配/safepoint/closure）。
- `backend/scheme/`：scheme 独立后端（`ir.rkt` Core IR、`analysis.rkt`
  assigned/captured/boxed 分析与 box 决策、`lower.rkt` closure/free/box 解析、
  尾位置标记与 init/start 合成、`lir.rkt` scheme LIR（含 raw 指令）、
  `lower-lir.rkt` Core→LIR、`runtime-lower.rkt` scheme-runtime→raw LIR、
  `runtime-program.rkt` 内置 `.sr` 运行时加载、`analyzer.rkt` 统一分析、
  `liveness.rkt`、`regalloc.rkt`、`assign.rkt`（spill/save 槽、safepoint
  site-info）、`optimize.rkt`、`emit.rkt` located LIR emitter/机器入口模板、
  `compile.rkt` facade），语义不依赖 rt；GC 算法由 `lang-lib/scheme-runtime/gc.sr`
  实现并随每次 scheme 编译合并进镜像，详见 `design/scheme-runtime.md`、
  `design/scheme-backend.md` 与 `design/scheme-gc.md`。
- `backend/rt/`：rt-only 后端（单一 LIR 链）：
  - `ir.rkt`：LIR 指令/终结符/operand/asm descriptor；
  - `analyzer.rkt` + `asm-analysis.rkt`：唯一 use/def/effects/clobbers/asm 分析源；
  - `liveness.rkt`：CFG 块级整数 bitset fixpoint + 逐指令 live 边界；
  - `regalloc.rkt`：干涉图、fixed 预着色、spill cost/move hint、Chaitin simplify/select；跨 call 值由 assign caller-save；
  - `assign.rkt`：vreg→preg/slot、spill slot coloring、跨调用复用的 caller-save 槽、帧布局、call-live/call-save map；
  - `optimize.rkt`：局部常量折叠/传播、常量分支、死块/死纯 def 删除；
  - `lower.rkt`：typed rt AST → 基本块 LIR；
  - `emit.rkt`：located LIR → RV64 asm items/metadata；
  - `compile.rkt`：编译 facade。
- `backend/rv64/`：ABI target 常量、寄存器/内存布局、frame/metadata、jump 长跳转、
  asm 容器、image 布局、runtime helper 名；不包含语言 lowering/IR。
- `driver.rkt`：rt source/file → image / `rt-interface` 驱动（`compile-rt-*` 与
  `compile-rt-*/interface`）；scheme source/file → image 驱动（`compile-scheme-*`）。
- `tests/`：测试 runner、ABI 常量测试、rt QEMU 垂直切片测试、rt 接口产物测试、
  rt 后端 liveness/regalloc/optimizer/asm 单元测试、scheme 分析/lowering 与
  LIR 分配/优化/metadata 单元测试、scheme QEMU 垂直切片与精确 GC 小半空间
  压力测试、rt 前端类型/模块测试、宏前端与 scope 测试。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
```

## 当前范围

- 已打通：rt 模块 source/file → reader → 宏展开（含默认语法模块）→ 模块作用域绑定解析 →
  类型检查（无隐式转换、prim 类型标注）→ LIR → optimize → liveness/图着色分配 →
  RV64 image → QEMU 验证。
- scheme 垂直切片已打通：tagged fixnum/布尔/空表、pair/closure、自由变量捕获、
  动态 closure 调用、box 可变捕获（letrec/命名 let/互递归/父子共享 mutation）、
  真尾调用（常数栈尾递归/不同 arity/staging 重叠/尾部 overflow 与 underflow）、
  词法/全局 set!、多模块 init、分段栈递归、S2 scheme LIR 全链（优化/
  liveness/regalloc/spill/caller-save/assign safepoint 表/call 返回点与
  alloc slow-stub gc_info + live-mask）、scheme-runtime 低层方言与自举 GC：
  24B 帧头直接携带 `return_gc_info`、`gc_info`/live_mask/112B frame_layout、
  Cheney 复制、活动栈/跨段/全局/常量/context 扫描、alloc slow path 与 fatal
  出口全部由 `lang-lib/scheme-runtime/gc.sr` 编译生成；小半空间 QEMU 压力
  测试；ABI metadata（code-desc/frame-layout/type-desc/gc_info；continuation/
  FFI 待做）。GC 每帧 O(1) 访问 metadata，已移除 GC 热路径的 code table/
  code-map 查找。
- 保留 rt 标量/控制流/尾调用/分段栈/多模块 init/全局 data-bss 基线；
  ABI 无 callee-saved scratch，跨调用 live 值由 caller-save 槽保存/恢复，
  spill 槽按干涉图复用；inline asm 已进入统一 analyzer/liveness/regalloc
  分析路径（raw emit 当前要求绑定落在寄存器 home）。
- 已打通 rt-interface v1：导出函数/global/模块 init/frame ABI、版本化文件编解码、
  scheme 侧 raw export/init 解析；rt 类型面为基础整数/bool/addr/void/never +
  ptr/array/lambda-ptr/struct 声明，scheme literal form 在 parse 报错。
- 后续按 `design/scheme-compiler.md` 推进：S1.3 字面量/对象扩展（string/symbol/
  vector/bytevector/record）、S4 定界延续与冻结段 GC 协作、S5 标准库/数值、
  S6 rt-interface FFI wrapper；rt 侧按 `design/rt-backend.md` 与
  `design/rt-world.md` 推进 load/store/aggregate/sret、static data 物化、
  asm spilled 绑定 materialization、runtime helper/arena、raw link artifact
  与 rt-interface 布局扩展。
