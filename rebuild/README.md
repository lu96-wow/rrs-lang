# rebuild — 新编译器架构

本目录是下一代编译器实现。设计目标是：

- 编译器是一组**翻译层（translator）**，每层把一组信息翻译成下一层需要的信息；
- 层间不以 s-exp 作为基本契约，而是以**带类型的实体（Entity）和按需信息（Facet）**作为数据模型；
- 编译过程的所有可观察结果都存入一次编译的 `compile-store`，按实体/类别查询；
- **`srcloc` 是全项目统一的报错与溯源信息**：从 reader 到 image 的所有诊断、翻译产物和合成节点都尽可能携带源位置或可追踪的来源；
- **卫生作用域身份（scope/hname）是名称、绑定和声明身份判断的唯一标准**：显示名只用于展示、导出和诊断，不参与身份相等；
- **每层可打印**是独立能力：打印由 facet schema 的 view 注册表提供，是派生视图，不是内部存储格式，也不是层间契约；
- `rt` 层是共享编译器实现与 rt world 的基础；`scheme` 层未来构建在 rt 之上，rt 不依赖 scheme。

## 文档入口

- [design/README.md](design/README.md)：设计文档索引与约定
- [design/architecture.md](design/architecture.md)：总体架构、翻译流、依赖方向与不变量
- [design/info-model.md](design/info-model.md)：Entity/Facet/CompileStore、srcloc、卫生身份、诊断与溯源
- [design/frontend-reader.md](design/frontend-reader.md)：源输入、复合读取器、rt reader、模块语法与依赖
- [design/frontend-macro.md](design/frontend-macro.md)：共享宏前端、作用域、phase、module graph
- [design/rt-language-core.md](design/rt-language-core.md)：rt 声明、类型、AST、存储计划与 core lowering
- [design/compile-core.md](design/compile-core.md)：共享 core IR、后端分析、寄存器分配、帧与汇编
- [design/world-image.md](design/world-image.md)：world artifact、L1/L2/L3 连接、image plan 与镜像
- [design/printing.md](design/printing.md)：每层可打印视图的注册、查询与输出约定
- [design/migration-history.md](design/migration-history.md)：与 `history/` 旧数据形状的对照与迁移原则

## 当前状态

rt 垂直切片已实现（Layer 1–4）：

- **基础/信息模型**：`core/info/`（Entity ID、srcloc/origin、diagnostic、
  CompileStore、facet schema、view registry）以及 typed core/artifact 记录；
- **Layer 1 frontend**：`frontend/reader/rt.rkt`（rt reader facets）与
  `frontend/macro/shared.rkt`（共享宏展开 facets）；
- **Layer 2 rt frontend**：`rt/frontend/program-layer.rkt` 编排
  declare/parse/check/optimize/storage/lower，输出语言语义与 core facets；
- **Layer 3 backend**：`backend/engine.rkt` 运行共享后端并输出
  final/frame/asm/data/metadata facets；
- **Layer 4 world/link/image + driver**：
  - `link/world-image.rkt`：`register-world-image-facets!` /
    `build-rt-world-image!`，写入 world sections/exports/imports/abi-layout/
    artifact 与 image plan/image facets；
  - `driver/driver.rkt`：`analyze-rt-source`/`analyze-rt-file` 返回
    `(values session diagnostics)`，`compile-rt-source`/`compile-rt-file`
    在边界将错误诊断转异常；
  - `driver/print.rkt`：基于 view registry 的实体/facet、分层和 store 模式打印；
  - `driver/api.rkt`：session/store 兼容查询 helper；
  - `driver/main.rkt`：rt 编译器 CLI：
    `racket rebuild/driver/main.rkt FILE.rt [-o OUT.bin] [--base N]
    [--no-image-init] [--print-layer L] [--print <kind>:<id>[:facet][@view]]
    [--print-store <pattern>] [--core | --asm]`。

scheme 垂直切片（Layer S1–S4）已实现：

- **S1 reader/macro**：`scheme/reader.rkt`、`scheme/mixed-reader.rkt`、
  `scheme/frontend/macro-layer.rkt`（mixed rt/scheme reader、默认语法与共享宏
  facets/views）；
- **S2 scheme frontend**：`scheme/records.rkt`、`scheme/frontend/**`
  （declare/parse/closure/lower/program 与 typed core facets、views）；
- **S3 scheme state/boundary/layout**：`scheme/state/{records,api,views}.rkt`、
  `scheme/state/runtime/**`（L2 boundary manifest/helper 校验、布局/ABI、
  boot/init-desc、scheme GC/state 元数据转换与 lowering 包装）；
- **S4 scheme backend + world/image + driver**：
  - `scheme/backend/{bridge-core,engine,views}.rkt`：运行 scheme backend
    profile/flow，写入 final/frame/asm/data/metadata 与
    `(function, scheme/live-map|scheme/code-desc)`、
    `(module, scheme/global-roots)` facets；
  - `link/scheme-world-image.rkt`：编译 rt runtime（及 mixed 用户 rt 模块）为
    rt world，校验 boundary manifest，构建 scheme world，按 `(scheme rt)`
    L3 image plan 组合 image 并写入 rt/scheme world 与 image facets；
  - `driver/scheme.rkt`：`analyze-scheme-source/file`、
    `compile-scheme-source/file`（边界 raise）、`write-scheme-image!`、
    `scheme-compilation-*` 查询 helper；
  - `driver/scheme-main.rkt`：scheme CLI：
    `racket rebuild/driver/scheme-main.rkt FILE.scm [-o OUT.bin] [--base N]
    [--expected N] [--print-layer L] [--print <kind>:<id>[:facet][@view]]
    [--print-store <pattern>] [--core | --asm]`。

## 测试

```text
racket rebuild/tests/run.rkt
racket rebuild/tests/run.rkt info frontend rt backend driver syntax scheme
racket rebuild/tests/run.rkt --list
```

默认运行 `info`、`frontend`、`rt`、`backend`、`driver`、`syntax`、`scheme`
分类；scheme 测试位于 `tests/scheme/`，也可单独运行：

```text
racket rebuild/tests/run.rkt scheme
```

每个测试文件在独立 Racket 进程中执行，要求退出码 0 且输出包含 `: ok`。
`qemu` 为可选分类（当前环境未安装 qemu-riscv64，默认不运行）。
