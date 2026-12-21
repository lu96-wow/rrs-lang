# scheme 语言层

## 1. 定位

scheme 层是构建在 rt 之上的动态语言 consumer：

- **前端**：独立 scheme reader/loader、mixed-reader 跨语言分派、接入共享宏
  前端（scope/hygiene/phase + module-graph）、declare/parse/closure/lower；
- **runtime 实现语言是 rt**：scheme 对象、数字、hash、符号、GC、控制/状态 helper
  以 `.rt` 源文件实现，随 rt world 编译；
- **状态管理独立**：复杂语言状态（continuation/prompt/winder/mark/snapshot/GC 根/
  boundary state 等）只在 `rebuild/scheme/state/` 实现与测试，见 `scheme-state.md`；
- **不共享 rt 语言语义**：scheme 只共享 rt 的编译器实现基础（宏前端/core IR/
  backend/linker/boot/boundary 协议），不继承 rt 的静态类型规则。

## 2. 依赖方向

```text
scheme/compiler ──> rt/compiler（共享宏前端/模块图/core/backend）
       │
       └──────────> scheme/state/compiler ──> rt/compiler
scheme/runtime (.rt) ──> rt 低层 runtime 原语
scheme/state/runtime (.rt) ──> rt 低层 runtime 原语 + scheme/runtime 对象布局
scheme/state/tests ──> 上述模块 + rt driver/linker
```

约束：

- `rt/**` 不得依赖 `scheme/**`；
- `scheme/state/compiler/**` 不得依赖 `scheme/compiler/**`；
- scheme 状态语义不得散落到 `scheme/runtime/` 或表达式 lowering；
- 编译器不生成 inline asm 承载复杂状态机；必要的登记 leaf core 操作仅限
  `state-get` / `resume-point` / `resume-jump`。

## 3. 目录结构

```text
rebuild/scheme/
  compiler/      独立 scheme reader/loader、mixed-reader（跨语言选择/分派）、
                 共享宏前端接入、forms/imports/provides/declare/parse/
                 closure/lower、boundary manifest、backend profile/emit、driver
  runtime/       一般 scheme runtime 库（rt 源文件）：
                 value-abi.rt（生成）/ objects / numbers / hash / trap
  state/
    compiler/    布局表/生成器/元数据/lowering kit/control 与 snapshot lowering/
                 boundary-state/runtime-helpers/roots-lower/world-init
    runtime/     状态与 GC/快照/控制/根部 helper（rt 源文件）：
                 state-abi.rt（生成）/ context / init / alloc / segment / roots /
                 boundary / control / snapshot / gc / world_init
    tests/       状态/ABI 专项测试
  tests/         非状态专项测试：reader/frontend/boundary/lower/architecture/backend/
                 driver/syntax/qemu
```

## 4. compiler 职责

- reader/loader：独立 scheme reader（quote/quasiquote、默认语法模块、文件依赖）；
- mixed-reader：只在跨语言源/文件中按 header 语言标签分派到独立 reader，
  合并默认语法模块，不做 datum 解析或语言策略；
- 宏展开：复用 `rt/compiler/macro` 共享前端；phase 1 由宿主 Racket 解释执行，
  宏前端只处理 macro/phase 空间，scheme 前端投影 value/type/record；
- declare/parse/closure/lower：模块 value/type 投影、letrec、record type code、
  closure/box 分析、表达式/函数 lowering；
- lowering 只负责：
  - 语言 AST -> core IR（调用/控制流/对象/数字/hash/symbol/基础原语）；
  - 状态相关构造委托 `scheme/state/compiler/` 生成布局、元数据、helper 调用序列；
  - 通过 L2 boundary manifest 生成 `boundary-call`；
- backend profile 定义 scheme 专属 ops、16B 帧头、栈/分配/调用/返回 emit 与
  rodata 元数据；共享 engine 只消费 profile。

## 5. runtime 职责

- 一般值对象：pair/list/vector/string/bytes/symbol/box/record、bignum、hash；
- 每个 boundary helper 保持“raw 参数/结果 + `leaf`/`may-gc?` + GC-safe 协议”；
- helper ABI 集中在 `scheme/compiler/boundary/helpers.rkt`，lowering 只按 manifest
  消费，不携带第二份 ABI 声明；
- 状态、GC、控制、snapshot、module init/global roots、boundary state 位于
  `scheme/state/runtime/`，不进入一般 runtime 库；
- 所有 runtime 模块都是普通 rt 源文件，经 rt reader/前端/后端编译，与用户 rt
  模块共享同一编译路径。

## 6. 模块与边界契约

- 模块顶层定义 letrec 绑定，init 按 provider-first 顺序执行；
- scheme world 与 rt world 分别产出 `world-artifact`，经 L1 校验和 L3
  `compose-image` 组合；
- scheme 调用 rt 只通过 compiler-managed `boundary-call` 与 L2 manifest；
- 跨世界参数/结果只使用 raw scalar/地址，转换规则属于 scheme 侧；
- 所有前端、lowering、backend 输出均为强类型记录 + facet，并通过 view registry 可打印；s-exp 仅作为 view。
