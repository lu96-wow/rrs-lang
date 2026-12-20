# rebuild design

当前实现的架构与契约文档。

| 文件 | 内容 |
|---|---|
| `architecture.md` | 总分层：前端层、rt 基础层、scheme 语言层、状态层与依赖方向 |
| `frontend-layer.md` | 前端层：独立 rt/scheme reader、mixed-reader、共享宏前端、宿主 Racket phase 解释器与模块图 |
| `rt-layer.md` | rt 层职责：低层 runtime、共享编译器实现、rt 语言前端与约束 |
| `scheme-layer.md` | scheme 前端/lowering、rt 源实现的 runtime 与状态层边界 |
| `link-layer.md` | 跨世界连接层：L1 符号连接、L2 boundary manifest、L3 boot/image 组合 |
| `scheme-state.md` | scheme 复杂语言状态管理的范围、布局契约、接口、流程与测试 |
| `separation-model.md` | rt/scheme 语言差异、所有权模型、边界状态协议与隔离不变量 |
| `testing.md` | 测试分组、修改区域局部验证矩阵与 QEMU 功能闸门 |

## 文档约定

- 本目录只描述当前实现的结构、关键设计和契约。
- 新增模块必须能归入 `architecture.md` 的某一层，并保持单向依赖。
- scheme 状态相关变更同步 `scheme-state.md`；跨世界 ABI/边界变更同步
  `link-layer.md` 与 `separation-model.md`；测试分组变更同步 `testing.md`。
- 布局、ABI、状态协议的具体数值以声明源和生成文件为准，文档描述其所有权与约束。
