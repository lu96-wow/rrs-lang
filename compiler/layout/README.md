# layout/ — 映像布局（11）

| 文件 | 内容 |
|---|---|
| `plan.rkt` | region / section / layout-symbol / layout / layout-binding、datum 往返 |
| `mexpr.rkt` | 链接脚本整数表达式 |
| `elaborate.rkt` | region/symbol/place -> layout；默认 placement；开放 region |
| `link.rkt` | `layout-bind` 链接侧 |

`layout` 是纯数据边界，不生成运行期 code/data。`backend` 的 measure 结果作为
size provider；`ordered-sections` 双向校验 layout 与 sections（E7）。
