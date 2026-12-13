# notes/

当前实现说明与本次文档重建的记录。规范仍以 `stable/`、`todo/`、`rejected.md` 为准。

| 文件 | 内容 |
|---|---|
| `compile-flow.md` | 当前工作树的完整编译流图：主干、driver 顺序、各层局部逻辑与错误门 |
| `srcloc-mapping.md` | source provenance：从 syntax 到 native listing 的当前实现与缺口 |
| `rebuild-review.md` | 新 `design/` 相对归档 `history-log/` 的结构变化、修正、检查与未对齐项 |
| `racket-chez-scheme-prep.md` | Racket CS / Chez 的调用约定、GC 信息、闭包/装箱对照；当前 ABI 下 scheme 接入的 decision 与准备清单 |
| `scheme-moving-gc.md` | scheme 从第一天按 moving semispace 设计：堆/栈/常量/roots/编译约束 |
| `regalloc-spill-home.md` | legacy slot spill-home 记录（已删除路径） |
| `mir.md` | MIR 设计/实现记录：select、liveness、barrier、ABI、RA/spill、finalize、emit |
| `regalloc-redesign.md` | 分配重构：IR 契约、explain/select、spill 物化、逐段常驻、帧压缩、规模 |
| `optimize.md` | 优化层：常量折叠与立即数落地的形式清单、分层、srcloc 契约、不变量 |
