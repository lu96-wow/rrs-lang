# 0008 · 前端对齐 module-symbol 与 space

- **状态**：已接受
- **日期**：2026-12-09
- **修改**：仅 `frontend/`（无 `stable/` 语义变更）
- **新增**：`frontend/module-symbol.rkt`
- **相关**：`stable/12-modules.md` §3–§4、`stable/01-syntax.md` §3.2–§3.4、§9.2

## 动机

前端此前的模块级 key 是 `(path . sym)`，绑定表是 `phase -> sym -> key`，与 `12 §3`/`§4` 已经确定的 module-symbol 和 `value`/`type`/`macro` 三个空间不一致。先对齐身份层和绑定层，后续才能实现 provide/require、label-index 和 layout-bind。

## 决定

- 新增 `module-symbol.rkt`：
  - `label-chain`（按 labels 驻留，id 仅用于 O(1) 相等）；
  - `type`（labels/kind/size/align/gc/info）；
  - `module-symbol`（labels/space/kind/type）；
  - `builtin-type` / `value-type` / `s64-type` / `macro-type`；
  - `module-symbol->datum` / `datum->module-symbol` 往返。
- 绑定表改为 `phase -> space -> sym -> {scope-set -> binding}`；`add-binding!` / `resolve` 增加 `space` 参数。
- head 位置先查 `macro`，再查 `value`；值位置查 `value`；`type` space 预留。
- 模块级 `#%define-values` 产生 `module-symbol (labels `(path name)`)`：
  - RHS 是 `lambda` → `kind = 'procedure`；否则 `kind = 'variable`；
  - `space = 'value`，`type = value-type`。
- 模块级 `#%define-syntaxes` 产生 `macro` space 的 `module-symbol`，binding payload 为 `(macro-symbol . procedure)`；`apply-transformer` 和 `syntax-local-value` 解包。
- `parse` 的模块级 key、`global-expr`、`global-set-expr` 都改用 module-symbol；`global-entry` 仍保留文本名用于诊断/静态环境的友好访问。
- `static.rkt` 的 `StaticEnv` 以 module-symbol 为 key。
- `free-identifier=?` 增加 `space` 参数；`'all` 在 value/type/macro 三个空间中比较绑定身份。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S3** | 细化：绑定表按 `phase × space × sym`；`resolve` 必须带 space |
| **MO1** | 部分实现：module-symbol 是 struct，带 labels/space/kind/type，可序列化；label chain 已驻留 |
| **MO3** | 部分实现：value/type/macro 空间分开；`type` space 暂空 |
| **MO4** | 未实现 provide/require；当前模块级定义没有隐式导出对象 |
| **MO7** | 未实现 layout-bind |

## 兼容性

- `core-expr` 的模块级 key 从 `(path . sym)` 变为 module-symbol；`global-expr` / `global-set-expr` 的字段现在保存 module-symbol。
- `static-env` 的 key 从 symbol 变为 module-symbol；诊断仍可用 `module-symbol-name`。
- 现有测试已更新；`racket cli.rkt` 的 core-expr 打印会显示 `#<module-symbol:...>`。
- 单 module 行为不变；宏/value 同名现在可以共存，head 位置优先宏。

## 未解决

- module graph、`provide` / `require`、module-signature、label-index。
- `layout-bind`、image-map link。
- 宏绑定目前仍在 phase 0；`12` 的“宏在 phase 1”是后续细化（需要 `resolve` 的 phase 语义与导入宏的 phase-1 安装）。
- `type` space 尚未产生任何绑定（`rt` / `struct` 未实现）。
- module-symbol 的 `type` 目前只区分 `value-type`/`macro-type`；`type.info` 暂用 symbol，`rt` 的 τ 类型、过程签名与 kind-specific info struct 待 08/12。
