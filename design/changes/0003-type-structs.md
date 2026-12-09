# 0003 · 类型改为 struct，label chain 内嵌

- **状态**：已接受
- **日期**：2026-12-09
- **前置**：`0002-modules.md`
- **修改**：`stable/12-modules.md`（type / module-symbol 改为 struct；label chain 语义）、`stable/05-objects.md`（编译期 type 与运行期 type-desc 区分；global-desc 取 type 的 size/align/gc）、`stable/07-rt-lang.md`（τ 内部是 type struct）、`stable/08-pipeline.md`（module-symbol struct、type struct 类型检查）、`stable/11-image-map.md`（bind 序列化 type/module-symbol）、`README.md`（MO1/MO2/L12、术语）

## 动机

`0002` 把类型描述写成 `(value τ)` / `(procedure sig)` / `(type decl)` 这样的列表/标签：

- 只能表达“是哪一类”，不能直接携带 size/align/gc/字段/签名；
- `layout-bind`、跨模块 `rt` 类型检查、`image-layout` 都要二次查表；
- label chain 与类型信息分离，rename/prefix 后身份容易丢。

要求：**类型本身是 struct，带完整信息；结构体和 label chain 嵌在同一个对象里。**

## 决定

### type struct

```racket
(struct type
  (labels kind size align gc info))
```

- `labels`：type label chain。用户类型 `(base Point)`，内置 `(builtin s64)`，array/procedure 为 `()`。
- `kind`：`scalar | ptr | val | value | bool | unit | never | struct | array | procedure | macro`。
- `size` / `align` / `gc`：存储信息；procedure/macro 可为 `#f`。
- `info`：kind-specific（scalar/struct/array/procedure/macro）。
- 类型相等：struct 按 `labels`（nominal），array/procedure 按结构，scalar 按 `labels`。

### module symbol struct

```racket
(struct module-symbol
  (labels space kind type))
```

- `labels`：binding label chain，例如 `(base answer)`。
- `space`：`value | type | macro`。
- `kind`：`variable | procedure | type | macro`；区分存储/代码/类型/宏。
- `type`：type struct；`scheme` procedure 的 `type` 是 `value`（全局槽存 closure），`rt` procedure 的 `type` 是 `procedure`。
- 因此 **binding label chain、type label chain、结构信息**都在同一个对象图里，不再靠外部表拼装。

### label chain

- binding label chain `(path name)`；type label chain `(path Type)` / `(builtin s64)` / `()`。
- `rename-in` / `prefix-in` / `rename-out` / `prefix-out` **只改本地/导出名**，不改 label chain；类型/绑定身份稳定。
- 链接器按 binding label chain 建表；同名 chain 的 type 必须一致。

### 纯数据

- `type->datum` 与 `module-symbol->datum` 是 `image-layout` 的序列化入口。
- `image-layout` 里禁止直接放 struct；必须序列化为 `(type ...)` / `(module-symbol ...)` 纯数据。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **MO1** | 改为 module-symbol struct；labels + type 内嵌 |
| **MO2** | 改为 type struct；不是标签；携带 layout/gc/info |
| **L12** | 补充 type/module-symbol 必须先 `->datum` 序列化 |
| **M17/M18** | 运行期 `type-desc` 不变；编译期 `type` 与它是 lowering 关系，不是同一对象 |

## 兼容性

- `0002` 中的 `(descriptor . (path name))` 表示被本记录取代。
- `provide`/`require` 的语法、rename/prefix 语义不变；只是 module-symbol 的内部表示变了。
- `layout-bind` 的语义不变；link 记录改为序列化 module-symbol。

## 未解决

- type struct 的 hash-consing / 去重策略（实现自由度）。
- 运行期 `type-desc` 与编译期 `type` 的 lowering 表格式。
- `struct-out` / `define-struct` 的导出糖（T1）。
