# modules/ — 模块系统（12）

| 文件 | 内容 | 状态 |
|---|---|---|
| `scan.rkt` | module 顶层任意位置的 `require`/`provide`/`layout-bind` 扫描；顶层 `begin` 展平 | ✔ |
| `graph.rkt` | `require` 依赖图、拓扑序（provider 先于 dependent）、环/重复/未知 path 检查 | ✔ |
| `require-spec.rkt` | `rename-in` / `prefix-in` / `only-in` / `except-in` 的解析与解析（别名语义，MO4） | ✔ |
| `signature.rkt` | `module-signature`、`signature->datum` | ✔ |
| `layout-bind.rkt` | `(layout-bind id symbol)` 的模块侧：只认本模块自己定义的变量（12 §6） | ✔ |
| `override.rkt` | `(override <binding-form>)`（MO11） | ✘ rt 协议层未实现 |
| `label-index.rkt` | label chain 的查询层（MO10） | ✘ 需要 type/macro 跨模块时再加 |

`require-spec` 当前只接受 symbol path（不支持 `(require (rt mem))` 这类 list path）；
`provide` 支持 plain id、`value`、`all-defined-out`、`all-from-out`、`rename-out`、`prefix-out`、`except-out`。

导入是**别名**：`(cons 'variable var-binding)` / `(cons 'procedure fun-info)` 里是提供者的原始
key，不复制 code 或全局槽。`install-imports` 只做合并与 MO6 冲突检查。

`layout-bind` 的链接侧（符号是否存在、kind/flags/size/align）在 `imagemap/link.rkt`。
