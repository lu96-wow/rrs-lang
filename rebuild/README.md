# rebuild

下一阶段编译器重构目录。

## 目标

先把整个编译器的职责边界重新钉死，再开始 Chez 风格 continuation/stack 设计：

1. **`rt` 是底层支持与编译器实现基础**：
   - rt 语言/运行时低层原语；
   - 共享的编译器实现基础设施（数据/诊断/宏前端/flow/core IR/后端/linker/boot/边界协议）；
   - rt 语言前端（reader/declare/parse/check/optimize/storage/lower）；
   - 不持有 scheme tagged value、closure、prompt/winder/mark/continuation 语义。
2. **`scheme` 构建在 `rt` 之上，并以 `rt` 作为 runtime 实现语言**：
   - scheme 语言前端/lowering 输出共享 core IR + rt 边界；
   - scheme runtime 库与复杂状态 helper 用 rt 源文件（`.rt`）实现；
   - scheme 不反向进入 rt 前端或 rt 语言语义。
3. **scheme 复杂语言状态管理单独文件化**：
   - 实现：`rebuild/scheme/state/compiler/` + `rebuild/scheme/state/runtime/`
   - 测试：`rebuild/scheme/state/tests/`
   - 设计：`rebuild/design/scheme-state.md`
4. **当前阶段不直接搬入 Chez 整栈 continuation**；先在接口/文件层面把状态管理隔离出来，
   使后续可替换 snapshot 后端或加入 stack reify/多栈段而不污染其它层。

## 目录

```text
rebuild/
  README.md
  design/
    README.md
    architecture.md      # 总分层/依赖方向/边界/不变量
    rt-layer.md          # rt 底层与编译器实现基础
    scheme-layer.md      # scheme 语言层与 rt runtime 实现约定
    scheme-state.md      # scheme 复杂语言状态管理设计与文件规划
    separation-model.md  # rt/scheme 语言差异、边界状态与耦合清理契约
  rt/
    compiler/            # 共享编译器实现基础：common/macro/flow/core/backend/linker/boot
    frontend/            # rt 语言前端
    runtime/             # rt 低层 runtime 源文件（.rt）
    tests/               # rt compiler/frontend/runtime 测试
  scheme/
    compiler/            # scheme reader/declare/parse/closure/lower/boundary
    runtime/             # scheme 一般 runtime 库（rt 源文件）
    state/               # scheme 复杂语言状态管理（独立实现/测试/设计入口）
      compiler/          # 状态布局/降低/元数据生成（编译器侧）
      runtime/           # 状态机/GC/快照/prompt/winder/mark 等 runtime（rt 源文件）
      tests/             # 状态专项测试
    tests/               # scheme 非状态专项测试
```

## 阶段状态

当前已建立：

- `history/` 归档；
- `rebuild/` 分层设计文档与目录骨架；
- **干净 rt 基础垂直片**：rt common/macro/flow/frontend/runtime、profile-driven backend engine、
  rt backend profile、rt-only driver/boot/world-artifact/linker；
- L1 raw 符号连接层（world-artifact exports/imports + link 校验，rt 侧无
  `boundary-export`/GC 语义）；
- L2 scheme boundary manifest 契约与 ABI 校验首片
  （`rebuild/scheme/compiler/boundary/manifest.rkt`，转换类型/state-param/
  leaf/may-gc? 仅留在 scheme 侧）；
- L3 `image-plan` / `compose-image` 首片（`rebuild/rt/compiler/core/image-plan.rkt`）：
  显式 section 顺序、boot/entry/init-desc/context 校验、anchor materialization，
  rt driver 已改为由 image-plan 驱动；
- **scheme 迁移首片**：
  - 独立 scheme reader 已迁入（`rebuild/scheme/compiler/reader*.rkt`），
    `rebuild/lang-lib/scheme-default-syntax.scm` 就位；
  - scheme 前端与 lowering 已迁入（`datum/forms/names/objects/errors/provides/
    declare/parse/prim-wrappers/closure/imports/frontend/lower*.rkt`）：
    reader + 宏展开 -> declare -> parse -> closure -> lower 到 core IR 可运行；
  - scheme backend profile 已建立（`compiler/backend/profile.rkt`）：scheme ops
    schema/barrier、16B header frame layout、profile verify/liveness/frame/emit
    全流程可用；已迁入 call/alloc/state-get/app/app-list/tailcall-app/
    boundary-call/snapshot/resume/abort/trap emit handlers、scheme-runtime-helpers
    与 scheme-data rodata 元数据生成；共享 engine 无 scheme 分支；
    `call-ptr`/`tailcall-ptr` 仅属于 rt，scheme profile 不包含；
    rt/scheme helper label、per-process boundary-state 恢复（ctx.wc-boundary-state）与共享 context 契约见
    `design/separation-model.md`；
  - shared spill slot 保留 vreg kind（raw/value/ptr），scheme frame/GC live-map
    可直接消费；
  - scheme meta/gc-meta 已迁入：`compiler/meta.rkt`（code-desc/live-map/label
    派生）与 `state/compiler/gc-meta.rkt`（slot liveness/live-map/code-desc）；
  - L2 manifest 已接入 scheme import 投影与 lowering：boundary-call 使用
    manifest 的 symbol/args/ret/state-param/flags，显式 `state-param` 进入 core
    instruction；built-in runtime calls 生成同一 raw boundary-call 形状；
  - built-in runtime helper ABI 已收口到 `compiler/boundary/helpers.rkt`
    （116 项、与 L2 manifest 同形状），`emit-runtime-helper-call!` 只消费该表；
  - scheme 布局契约单源化：`state/compiler/layout.rkt` 用声明表派生全部
    define/alist/lookup/registry（`state-layout-constants`），共享 world-context /
    init-desc 槽从 `rt/compiler/core/rt-abi.rkt` 派生；由 `layout-runtime.rkt`
    生成 `scheme/runtime/value-abi.rt`（67 宏）与
    `state/runtime/state-abi.rt`（144 宏）；golden 测试锁定生成文件、rt-abi 边界、
    对齐/范围与登记完整性；runtime `.rt` 与 lowering 的对象字段/偏移/immediate
    已改用 ABI 宏或 layout 常量；
  - 控制/快照状态 lowering 已迁入 `state/compiler/`：
    `control-lower.rkt`、`snapshot-lower.rkt`、`boundary-state.rkt`、
    `lowering-state.rkt`、`meta.rkt`、`api.rkt`；`scheme/compiler/lower/control.rkt`
    仅保留 arity/诊断校验，backend emit 仅保留 alloc/trap/helpers；
    `state/compiler` 无 `scheme/compiler` 反向依赖（由 architecture layer 测试锁定）；
  - scheme runtime/state `.rt` 已迁入：`scheme/runtime/{objects,numbers,hash,trap}.rt`
    与 `state/runtime/{state-abi,context,init,alloc,segment,roots,boundary,control,
    snapshot,gc,world_init}.rt`；旧 `boundary-export` 已删除，`object-alloc`
    显式 per-process `(b64 ctx)`（从 `ctx.wc-boundary-state` 取当前
    boundary-state，GC 搬栈时更新）；通过 rt pipeline 编译 + QEMU
    runtime/GC/stress/continuation 测试，并与 helper manifest 校验实际 exports；
  - 状态 runtime 策略拆分完成：`roots.rt`（global roots 扫描/转发）、
    `boundary.rt`（栈搬移/堆区间发布的 ctx+槽字段同步）、`control.rt`
    （prompt 链查找/winder 深度）、`snapshot.rt`（capture/restore/abort）；
    compiler 侧 `state/compiler/runtime-helpers.rkt` 维护 manifest 与 leaf
    boundary-call emitter，driver 校验 state helper exports；
    `snapshot-lower.rkt` 仅保留 `state-get`/`resume-point`/`resume-jump`
    登记 leaf op；boundary 入口发布 `ctx.wc-scheme-*` 稳定镜像、返回从镜像恢复，
    restore/abort 把目标 sfp 与交付值（`ctx.wc-rt-rv`）通过 ctx 移交；
  - scheme driver / 多 world L3 已打通：`scheme/compiler/{program,driver,api}.rkt`
    多模块分析 + 双 world-artifact（scheme/rt）+ `state/compiler/world-init.rkt`
    boot/init-desc/context + `image-plan`/`compose-image` 组合；scheme world 显式
    import rt exports，helper manifest 在 driver 中对照 rt exports 校验；
  - 混合语言 reader 与跨 world 用户 rt 模块：`scheme/compiler/mixed-reader.rkt`
    + driver `#:rt-manifests` 外部 L2 manifest；`driver/cross-world-test.rkt`
    验证混写 rt.demo + scheme 调用的 QEMU 闭环；
  - `state/compiler/roots-lower.rkt`：control globals / symbol intern table 常量 /
    global-roots 元数据、module `#%module-init` 与 `__scheme-start` 编排均迁出
    compiler lowering（compiler 只注入 constant/global-init lowering 回调和
    symbols-intern-table vector-init 调用）；
  - QEMU/端到端测试已迁入 `scheme/tests/qemu/`（backend/constant/object/record/
    symbol/number-hash/continuation/tco/function-value/module-init/multi-module）
    与 `scheme/tests/driver/`；
  - 语法一致性套件已按最终表面语法重写迁移：`rt/tests/syntax/` 按语法章节
    组织正例全管线编译 + QEMU 输出 + 负例矩阵；`scheme/tests/syntax/` 覆盖
    reader/核心形式/prelude/宏阶段/record/module/quasiquote 与 mixed-reader +
    显式 L2 manifest 的 boundary 语义；归纳与覆盖矩阵见两侧 `syntax/README.md`；
- 测试基线：`tests/test-plan.rkt` 当前为 42 个 fast 测试（rt-common 2 /
  rt-frontend 13 / rt-syntax 1 / rt-backend 13 / scheme-frontend 2 /
  scheme-syntax 1 / scheme-core 4 / state-abi 3 / scheme-backend 3）与 19 个
  QEMU 测试（qemu-basic 10 / qemu-continuation 1 / qemu-syntax 3 /
  qemu-runtime 5）；日常使用 `racket tests/run.rkt --list` / `--for <path>`
  只跑与修改区域对应的局部组（QEMU 分为 `qemu-basic` / `qemu-continuation` /
  `qemu-syntax` / `qemu-runtime` 显式运行），分类与范围见
  `design/testing.md`。

尚未开始：

- Chez 风格 continuation/stack 下一阶段设计。

## 硬约束

- 依赖方向：`scheme/* -> rt/*`；`rt/*` 不得依赖 `scheme/*`。
- 阶段之间只传可打印 s-exp；pass 纯函数、诊断是数据，异常只在 driver 边界。
- 复杂语言状态（continuation/prompt/winder/mark/snapshot/GC 根与边界状态等）只在
  `scheme/state/` 实现，不散落到表达式 lowering、对象库或 inline asm 中。
- scheme runtime 状态 helper 以 rt 源文件实现；编译器只生成布局/调用/校验与
  必要的 leaf core 操作。
- `history/` 仅作参考；新实现以 `rebuild/design/` 为契约。
