# scheme layer（构建在 rt 上的语言层）

## 1. 定位

scheme 层是建立在 rt 之上的动态语言 consumer：

- **语言前端**：scheme reader/loader、declare/parse/closure/lower；
- **runtime 实现语言是 rt**：scheme 对象、数字、hash、符号、GC、控制/状态 helper
  以 `.rt` 源文件实现，随 rt world 编译；
- **状态管理独立**：复杂语言状态（continuation/prompt/winder/mark/snapshot/GC 根/
  boundary state 等）只在 `rebuild/scheme/state/` 实现与测试，见 `scheme-state.md`；
- **不共享 rt 语言语义**：scheme 只共享 rt 的编译器实现基础（宏前端/core/backend/
  linker/boot/boundary 协议），不继承 rt 的静态类型规则。

## 2. 依赖方向

```text
scheme/compiler ──> rt/compiler
       │
       └──────────> scheme/state/compiler ──> rt/compiler
scheme/runtime (.rt) ──> rt 低层 runtime 原语
scheme/state/runtime (.rt) ──> rt 低层 runtime 原语 + scheme/runtime 对象布局
scheme/state/tests ──> 全部上述 + rt driver/linker
```

禁止：

- `rt/**` 依赖 `scheme/**`；
- scheme 状态语义散落到 `scheme/runtime/` 或 `scheme/compiler/` 表达式 lowering；
- 用编译器生成的 inline asm 承载复杂状态机（必要的 leaf core 操作除外，且须在
  `scheme-state.md` 登记）。

## 3. 目录规划

```text
rebuild/scheme/
  compiler/      reader/loader + forms/imports/provides/declare/parse/closure/
                 lower（表达式/函数/常量/边界 stub；状态调用走 state/compiler）
  runtime/       一般 scheme runtime 库（rt 源文件 .rt）：
                 objects / numbers / hash / symbol / string / bytes / vector 等
  state/         **复杂语言状态管理（独立入口）**
    README.md
    compiler/    布局常量/状态元数据/控制与快照 lowering/根与元数据
    runtime/     control / snapshot / gc / init / roots / state-abi（rt 源）
    tests/       状态专项测试（golden/qemu/stress/negative）
  tests/         scheme 非状态专项测试（reader/宏/前端/lowering/对象/数字/hash）
```

## 4. scheme compiler 职责

- reader/loader：独立 scheme reader（quote/quasiquote、默认语法模块、文件依赖）；
- 宏展开：复用 rt/compiler/macro 的通用宏前端；
- declare/parse/closure/lower：模块 value/type 投影、letrec、record type code、
  closure/box 分析、表达式/函数 lowering；
- lowering 只做：
  - 语言 AST -> core IR（调用/控制流/对象构造/状态调用）；
  - 状态相关构造委托给 `scheme/state/compiler/` 生成可打印布局/元数据/调用序列；
  - 通过 boundary manifest 生成 `boundary-call`；
- 不生成复杂状态机 asm。

## 5. scheme runtime 职责（rt 源实现）

- 对象/值原语：pair/list/vector/string/bytes/symbol/box/record、bignum、hash 等；
- 每个 boundary helper 保持“raw 参数/结果 + may-gc?/leaf 标注 + GC-safe 协议”；
- 复杂语言状态（GC 根/栈/snapshot、continuation/prompt/winder/mark、模块 init/global
  roots、boundary state）**不在**这里，放在 `scheme/state/runtime/`；
- 所有 runtime 模块是普通 rt 源文件，经 rt reader/前端/后端编译，与用户 rt 依赖一致。

## 6. 与 history 的对应

| history 位置 | rebuild 目标 |
|---|---|
| `history/compiler/lang/scheme/`（reader/declare/parse/closure/lower） | `rebuild/scheme/compiler/`（`lower/control.rkt` 等状态相关部分迁往 `state/compiler/`） |
| `history/runtime/scheme/{objects,numbers,hash,symbol}.rt` | `rebuild/scheme/runtime/` |
| `history/runtime/scheme/{abi,meta,trap,gc,init,world_init,context,segment}.rt` | 按职责拆分：raw ABI/trap 进 `rt/runtime/` 或 `scheme/state/runtime/` |
| `history/compiler/core/{scheme-live-map,scheme-layout,scheme-boot,...}` | 布局/元数据/状态接口相关部分迁往 `scheme/state/compiler/`，通用 backend 留在 `rt/compiler/core/` |
| `history/design/scheme-*.md` | 历史参考；rebuild 契约以 `rebuild/design/` 为准 |
