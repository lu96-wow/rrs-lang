# rebuild/scheme/state/runtime

scheme 状态管理的 runtime 侧实现（rt 源文件 `.rt`，由 rt 前端/后端编译）。

## 模块

- `state-abi.rt`：由 `../compiler/layout.rkt` 生成的 rt ABI 模块
  （`scheme.state.abi`，144 个零参宏：world-context/init-desc/boundary-state/
  runtime-state/segment/snapshot/GC metadata/control 对象布局），由生成器维护；
- `roots.rt`：global roots 表扫描 `roots-scan` 与值转发 `gc-relocate`；
- `boundary.rt`：`boundary-publish-stack` / `boundary-publish-heap`：栈搬移与
  semispace 翻转后同步 per-process ctx 与活动 boundary-state 字段；
- `control.rt`：prompt 链 tag/tag+off 查找与 winder 链深度（leaf raw helper）；
- `snapshot.rt`：`snapshot-capture`（free-list/arena 分配 + 切片复制）、
  `restore-continuation`、`abort-to-prompt`（栈/控制全局恢复与 resume 目标/值发布）；
- `context.rt`：`save-rt-context` 固定角色寄存器 → world-context；
- `init.rt`：`scheme-init-from-desc` 是 boot 权威初始化
  （A/B 双 stack block + semispace + snapshot arena + context/runtime-state），
  `scheme-init` 是 standalone runtime 测试使用的显式指针单 stack 入口；
  两者清零 `world-context.wc-boundary-state`；
- `alloc.rt`：`scheme-alloc` / `bump-alloc` raw 分配辅助；
- `segment.rt`：`segment-alloc` / `segment-init` / `segment-copy-prefix`；
- `gc.rt`：semispace GC、对象/栈/全局根/冻结 segment/有界 snapshot 扫描与边界回收；
- `world_init.rt`：`rt-world-init` 与委托给 `scheme-init-from-desc` 的
  `scheme-world-init`。

## 契约

- 运行时模块清单由 `scheme/compiler/runtime-sources.rkt` 唯一维护，driver 与
  `scheme/state/tests` 共用该列表；
- compiler lowering 通过 `../compiler/runtime-helpers.rkt` 的 manifest/emitter
  调用 control/snapshot helper，driver 与 `runtime-abi-manifest-test.rkt` 对照实际
  rt exports 校验；
- GC 内部扫描复用 roots/boundary helper；`snapshot-lower.rkt` 只保留
  `state-get` / `resume-point` / `resume-jump` 三个登记 leaf op；
- 所有模块用 rt 源语言实现，遵守 `leaf`/`may-gc?` 与 home-slot GC-safe 协议；
- `state-abi.rt` 由 `layout.rkt` 生成，字段偏移使用 ABI 宏。

## 当前实现边界

- module init/`__scheme-start` 编排由 `../compiler/roots-lower.rkt` 生成；
- scheme fast alloc 使用 compiler 内联 bump 路径；context/alloc/segment raw
  helper 供 runtime/helper 接口与测试使用；
- snapshot 后端隔离在 `snapshot.rt` 与 `../compiler/snapshot-lower.rkt` 后方，
  可替换为其它栈/快照后端而不影响 control/roots/boundary 契约。
