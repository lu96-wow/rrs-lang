# imagemap/ — 映像布局（11）

| 文件 | 内容 |
|---|---|
| `layout.rkt` | `region` / `section` / `layout-symbol` / `layout-binding` / `image-layout`；自动符号名 helper；`image-layout->datum` / `datum->image-layout` / `image-layout=?`（L12，含 bind，往返无损） |
| `mexpr.rkt` | 链接脚本整数表达式（11 §3.4）：符号地址/end/size/align 查询、四则、对齐；env 值是 `mexpr-value`，无前向引用 |
| `elaborate.rkt` | region/symbol/place → 地址；自动符号；默认 placement；开放 region；size provider；容量/越界检查 |
| `link.rkt` | `layout-bind` 链接侧（11 §3.7、L11）：显式符号、kind/flags/size/align、一对一 |

## 已实现

- `region (base e) | (after r)`；`(size e)` 可省略（开放 region，`end = cursor`）；`(align)`/`(flags)`。
- `symbol`：`(at e)`、`(region r)(offset e)`、`(region r)(size e)`（cursor 分配）。
- `place <module> <kind> <region>`：显式选择 region，先于默认放置；
  未显式 place 的 `(module, kind)` 按 `#:module-order` 进同名 region（11 §3.2）。
- `#:sizes`：`(module-path kind) -> 字节数`，由 `backend/measure-sections` 提供。
- `#:pre-place`：driver 用来先分配 boot 段（`(d boot)` text/bss）。
- 自动符号：`r/r-end/r-size/r-align`、`m/s…`、`x/x-end/x-size/x-align`（11 §3.5）。
- 显式符号与 section 的区间重叠检查；region 不重叠；开放 region 与固定 region 混合检查。
- `elaborate` 内部顺序显式：`region → pre-place → place/symbol → 默认 placement → 开放 region 收尾 → 区间检查 → section 自动符号 → 规范 symbol 顺序`；`sections`/`explicit-order` 反序累加后定稿。
- 开放 region 的 `-end/-size` 自动符号在收尾时不会静默覆盖显式符号。

## 没做（4d）

- `place` 的 `(size …)` / `(at …)` / `(align …)`：需要"一个 section 一个段"才能让汇编器
  把 section 放到任意地址。现在 section 在 region 内**紧排**，因此 `image-layout` 的
  section base 与实际链接符号一致（`program-test` 断言了这一点）。
