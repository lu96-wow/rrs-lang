# lang — phase layout

当前仓库按阶段目录管理：

- `history/` — 上一阶段（当前 scheme v1 + 运行/文档/P1 修复后的状态）的冻结归档。
  入口见 `history/README.md`。保留原始目录相对结构，代码/测试/设计均可在其中查看。
- `rebuild/` — 当前阶段：编译器与运行时重构。目标是把职责明确拆为
  - `rt` 底层支持与编译器实现基础；
  - `scheme` 构建在 `rt` 之上，并以 `rt` 作为 runtime 实现语言；
  - scheme 复杂语言状态管理单独成文件（实现 / 测试 / 设计）。
  入口见 `rebuild/README.md`。
- `refs/` — 本机参考资料（不入库；Chez / Racket / chibi 等）。两个阶段共享。

阶段约定：

1. `history/` 只作归档和对照，不再作为新实现直接修改目标；
2. `rebuild/` 从架构与目录骨架开始，后续按 `rebuild/design/` 的分层与不变量迁入/重构；
3. Chez 风格整栈/continuation 设计属于下一阶段，不阻塞当前 rebuild 的职责拆分。
