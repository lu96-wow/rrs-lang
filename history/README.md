# rebuild

RISC-V 编译器与运行时实现目录。系统按职责分为 rt 基础层、scheme 语言层、
scheme 状态管理层和跨世界连接层；完整契约见 `design/`。

## 关键设计

1. **前端是独立层**：
   - rt 与 scheme 各自拥有完整独立 reader，不共享 reader 核心或语言策略；
   - mixed-reader 只按模块 header/语言标签做选择并把 chunk 分派给对应 reader；
   - 共享宏前端提供 scope/hygiene/phase、`require`/`provide` 宏投影与共享
     module-graph；phase 1 代码由宿主 Racket 解释执行，transformer 是宿主过程；
   - 宏前端只处理 macro/phase 空间，value/type/label 由各语言前端投影。
2. **rt 是底层支持与编译器实现基础**：
   - rt 语言本身是无 GC、raw 内存、显式类型/place/inline asm 的低层实现语言；
   - 共享编译器实现（common/macro/flow/core IR/后端算法/linker/boot/world/
     boundary 协议）与 rt 语言前端都由 rt 层拥有；
   - 不持有 scheme tagged value、closure、prompt/winder/mark/continuation 或
     scheme GC 语义。
3. **scheme 构建在 rt 之上，并以 rt 作为 runtime 实现语言**：
   - scheme 前端把源码降到共享 core IR，并通过 L2 boundary manifest 调用 rt；
   - scheme 对象、数字、hash、符号、GC、控制与状态 helper 均以 `.rt` 源文件实现，
     由 rt 前端/后端编译进 rt world；
   - scheme 不把语言语义反向加入 rt 前端或后端。
4. **复杂语言状态独立管理**：
   - scheme 状态布局、控制/快照 lowering、GC 元数据、边界状态在
     `scheme/state/compiler/`；
   - 对应 runtime 策略在 `scheme/state/runtime/` 的 `.rt` 模块中；
   - 测试与设计入口分别为 `scheme/state/tests/` 与 `design/scheme-state.md`。
5. **跨世界只通过显式契约连接**：
   - L1：raw 符号、section、code/data ABI、world-artifact；
   - L2：scheme boundary manifest（参数/结果转换、`state-param`、`leaf`/`may-gc?`）；
   - L3：image-plan、boot/init-desc/context 与 section 组合。
6. **流水线数据与边界**：
   - 阶段之间只交换可打印 s-exp，pass 是纯函数；
   - 诊断是数据，只在 driver/CLI 边界转异常；
   - 所有布局常量、ABI 宏和状态元数据由单一来源生成并由 golden/manifest 测试锁定。

## 目录

```text
rebuild/
  README.md
  design/
    README.md
    architecture.md      # 总分层、依赖方向、边界与顶层不变量
    frontend-layer.md    # 独立 reader、mixed-reader、宏前端/phase 解释器、模块图
    rt-layer.md          # rt 层职责、目录与禁止项
    scheme-layer.md      # scheme 语言层、runtime 与状态职责边界
    link-layer.md        # L1/L2/L3 跨世界连接契约
    scheme-state.md      # scheme 复杂语言状态管理设计与文件契约
    separation-model.md  # rt/scheme 语言差异、边界状态与隔离规则
    testing.md           # 测试分类、局部验证路由与 QEMU 闸门
  lang-lib/              # rt/scheme 默认语法模块
  rt/
    compiler/            # 共享编译器实现基础（含共享宏前端）与 rt world profile
    frontend/            # 独立 rt reader + rt 语言前端
    runtime/             # rt 低层 runtime 源文件（.rt）
    tests/               # rt compiler/frontend/runtime/syntax 测试
  scheme/
    compiler/            # 独立 scheme reader/mixed-reader/前端/closure/lower/boundary/profile
    runtime/             # scheme 一般 runtime 库（.rt）
    state/               # scheme 复杂状态管理（compiler/runtime/tests）
    tests/               # scheme 前端、语法、后端、driver、QEMU 测试
  tests/
    test-plan.rkt        # 测试分组与修改路径路由的唯一来源
    run.rkt              # 局部/分组测试入口
    support/             # 测试公共辅助
```

## 测试入口

```sh
cd rebuild

racket tests/run.rkt --list
racket tests/run.rkt --for <changed-path>
racket tests/run.rkt syntax
racket tests/run.rkt language-core
racket tests/run.rkt backend
racket tests/run.rkt qemu-syntax
racket tests/run.rkt --all
```

分类、别名、修改区域路由和 QEMU 功能组见 `design/testing.md`。

## 硬约束

- 依赖方向：`scheme/* -> rt/*`；`rt/*` 不得依赖 `scheme/*`。
- 复杂状态（continuation/prompt/winder/mark/snapshot/GC 根与边界状态等）只在
  `scheme/state/` 实现，不散落到表达式 lowering、对象库或 inline asm 中。
- scheme runtime/state helper 以 rt 源文件实现；compiler 只生成布局、元数据、
  调用与必要的登记 leaf core 操作。
- 跨世界调用必须显式声明 ABI、`state-param` 与 `leaf`/`may-gc?` 语义。
- 所有状态布局/ABI 修改必须同步声明源、生成文件与 golden/manifest 测试。
