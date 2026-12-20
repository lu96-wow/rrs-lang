# rebuild design

当前阶段的架构与契约文档。旧实现资料统一在 `../../history/design/`。

| 文件 | 内容 |
|---|---|
| `architecture.md` | 总分层：rt 底层/编译器实现基础，scheme 语言层，边界与依赖方向 |
| `rt-layer.md` | rt 层职责：低层 runtime、共享编译器实现、rt 语言前端、禁止项 |
| `link-layer.md` | 跨世界连接层：L1 符号连接、L2 scheme boundary manifest、L3 boot/image 组合 |
| `scheme-layer.md` | scheme 层职责：语言前端/lowering、rt 源实现的 runtime、边界 |
| `scheme-state.md` | **scheme 复杂语言状态管理独立设计**：状态清单、所有权、文件布局、实现/测试计划、迁移映射 |
| `separation-model.md` | rt/scheme 语言差异、已修复的耦合点、边界状态/共享上下文契约与剩余过渡项 |
| `testing.md` | 测试分类（rt/scheme 前端/语言核心/后端/qemu 功能组）与修改区域局部验证矩阵 |

## 与 history 的关系

- `history/design/*` 是上一阶段实现的设计与状态记录，仍可作为细节参考；
- 本目录只写 rebuild 的目标结构与契约，不把 history 中的历史实现细节自动视为约束；
- 尚未实现的内容明确标注 “planned”，实现落地后再更新状态。

## 文档更新规则

- 先定职责边界，再落实现：新增模块必须能放进 `architecture.md` 的某一层；
- scheme 状态相关改动必须同步 `scheme-state.md`，并落到 `scheme/state/` 的文件/测试；
- 不在文档里把 planned 描述写成已实现。
