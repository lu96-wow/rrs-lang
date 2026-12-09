# 0004 · label chain 的嵌套 hash 查询索引

- **状态**：已接受
- **日期**：2026-12-09
- **前置**：`0003-type-structs.md`
- **修改**：`stable/12-modules.md`（§3.1 label-chain / label-index；MO10）、`README.md`（MO10、术语）

## 动机

`(path a b ...)` 这种 label chain 需要频繁查询：

- 类型检查解析 `(struct (base Point))`；
- `require`/`provide` 查跨模块类型；
- link 校验 module-symbol；
- 将来嵌套 module 的深层路径。

只保存一个列表，每次 `assoc`/`member` 或线性比较不方便。要求：label 链构成 hash/嵌套 hash，hash 存类型信息。

## 决定

### 规范身份

```racket
(struct label-chain (labels id))
```

- `labels`：root → leaf 的 label 列表，用于遍历/序列化/诊断。
- `id`：驻留 id，用于 O(1) 相等与 hash key。
- `type.labels` / `module-symbol.labels` 保存 `label-chain` struct。
- rename/prefix 不改 label chain；只改本地/导出名。

### 查询索引

```racket
(struct label-node
  (children   ; hash: label -> label-node
   bindings   ; hash: space -> module-symbol
   type))     ; type struct | #f

(struct label-index (root by-id))
```

- `root` 是按 label 分层的嵌套 hash/trie，`(path a b ...)` 对应 `root[path][a][b]...`。
- `by-id` 是 `label-chain-id -> label-node` 的 hash，完整 chain O(1) 查询。
- 一个节点可以同时是叶子（有 bindings/type）和前缀（有 children）。
- 叶子存类型信息与各空间的 module-symbol；`type` 字段只表示该 chain 作为类型名时的 type，值绑定的类型在 module-symbol 里。查询 API：
  - `label-index-lookup-binding`（by-id）
  - `label-index-lookup-type`（by-id）
  - `label-index-lookup-path`（trie 前缀/路径查询）
  - `label-index-insert-binding!`
  - `label-index-insert-type!`
- 插入只在模块展开期；provider 先写，dependent 后查；link 后可冻结。

### 约束

- **hash 只是索引**：规范身份仍是 `label-chain`；`type`/`module-symbol` 不存 hash；`image-layout` 不序列化 hash。
- **不得遍历 hash 生成输出**：顺序一律来自声明顺序、module 拓扑序或显式排序（**S10/L3**）。
- `label-index` 可从声明重建，不进入纯数据契约。
- 新增 **MO10**。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **MO1** | `labels` 类型改为 `label-chain` struct；语义不变 |
| **MO2** | type.labels 是 `label-chain`；类型信息仍由 type struct 携带 |
| **MO10** | 新增：嵌套 hash 是查询加速器，不参与身份/序列化/输出顺序 |

## 未解决

- 是否在 link 后把 `label-index` 物化成只读 trie（实现自由度）。
- 嵌套 module 落地时 label chain 的深度与插入路径（当前 v1 为 `(path name)`）。
