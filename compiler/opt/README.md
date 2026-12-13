# opt/ — MIR 级优化

设计见 `design/notes/optimize.md`。位置：`select` 之后、`barrier` 之前
（`driver/compile-image.rkt`）。

| 文件 | 内容 |
|---|---|
| `mir-fold.rkt` | `fold-mir-code`：常量折叠 + 立即数落地 + 常量分支 + 死 def |
| `mir-copy.rkt` | `copy-prop-mir-code`：`mov d,s` 的读者改成 `s`（v1 单 def + 同块） |
| `mir-dce.rkt` | `dce-mir-code`：死 def（纯指令）+ 不可达块 |
| `mir-opt.rkt` | pipeline：fold → copy-prop → fold → dce |

不做的事（见文档 §9）：跨块拷贝传播、`cmp` 立即数、常量池、调度、分支松弛。
`cli.rkt --no-opt` 可以整体关掉这一层（用于对照）。

约定：

- 折叠必须**语义保持**、**幂等**、**确定**；
- 立即数只落在 emit 支持的槽位（`binop`/`cmp` 的源、`load`/`store`/`lea` 的 off）；
- `src`：操作数落地不改；改写用 `derived-source` + 原 `origin`（OPT7）。
