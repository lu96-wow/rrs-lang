# 0001 · 新增 image-map 编译层

- **状态**：已接受
- **日期**：2026-12-09
- **新增**：`stable/11-image-map.md`
- **修改**：`stable/01-syntax.md`（`module` 的 `lang` 增加 `image-map`；声明参数不递归展开）、`stable/05-objects.md`（钉住定义的 `global-desc`）、`stable/08-pipeline.md`（`mmio` 钉住变量的定值例外）、`stable/09-host.md`（布局必须由 image-map 描述）、`todo/T3-host.md`（§1/§2 部分移出）、`README.md`（文档表、管道、L1–L12）、`rejected.md`（布局层否决方向）

## 动机

系统按功能分解成多个运行期 module 后，需要：

1. 在一个地方描述 `text` / `rodata` / `data` / `bss` 的基址、对齐、顺序与每模块 `data`/`bss` 的归属；
2. 在编译期提供绝对地址常量（MMIO、静态缓冲、区域边界、模块段起点）；
3. 保持 **R2**（无重定位）与 **N1**（一实例一地址空间、共享 code/rodata、私有 data/bss）；
4. 让布局声明可以使用宏，但布局求值本身必须是独立的全局层；
5. 多个 module 可以同名定义，因此需要把**模块内定义**显式钉到**布局符号**；
6. 布局结果要能被后续分支松弛/长跳转 pass 当作纯数据消费。

## 决定

- 表面：`(module <path> image-map <decl> ...)`；`image-map` 是第三种 module profile，只存在于编译期。
- 程序**必须携带恰好一个** image-map module；缺失或多个都是编译错误，不提供隐式默认布局。
- 声明：`region` / `place` / `symbol`；参数是链接脚本数据，不递归展开；宏可在声明位置生成整条声明。
- 静态地址变量：`image-addr` / `image-end` / `image-size` / `image-align` 是库宏，展开为 `#%datum` 的 `image-ref` 标记；image-map link 层把它替换为整数字面量。**不新增 `scheme` core form**，**S9** 不变。
- 模块内符号绑定：`(layout-bind <id> <layout-symbol>)` 把当前 module 的函数/变量钉到 image-map 的显式 `symbol` 地址。**最终形态见 `0002`：它是模块协议形式，使用完整 module-symbol；不再是宏标记。**
- 层位置：`expand` 后 `elaborate`，section 大小与绑定可知后 `link`；不进入 parse，不产生 `core-expr`/BIR。
- 布局符号是独立链接符号表，不参与 scope/`resolve`；**S3** 不变。
- `image-layout` 的规范形式是**纯数据**（symbol/integer/boolean/list），可确定性序列化，供测试、`.map` 文件与后续 branch relaxation 使用。
- link 必须可重入：长跳转展开改变 code 大小后重新 link，直到地址稳定。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S9** | 不变；image-map 的 core form 只属于 `image-map` profile，`scheme` 仍是 13 个 |
| **S10** | 被 **L3** 细化：布局也必须确定 |
| **R2** | 被 **L4** 细化：所有符号在 link 时绝对化，无运行期重定位 |
| **N1** | 被 **L1** 细化：VA 模板共享，data/bss 物理页私有 |
| **M16** | 由 **L7** 的 flags 检查（`rodata` 不可写）辅助保证 |
| 新增 | **L1–L12**（`README.md §5`、`11 §6`） |

## 兼容性

- 现有单 module 程序必须补上 image-map module；没有隐式默认布局。
- `expand-program` 从单 module 扩展为 module 列表；`compile-forms` 要求恰好一个 image-map module、至少一个运行期 module。
- 具体 VA 数值、页表格式仍属实现/`T2`/`T4`，不在本次变更内。

## 未解决

- 跨 module 的值/函数符号解析：已由 `0002` 的模块系统确定；`layout-bind` 只解决“模块内定义 ↔ 布局符号”。
- syscall 接口与启动顺序（`T3 §3`–`§5`）。
- `rodata` 中指向 `data` 模板槽的绝对指针的最终策略（`T3 §1`）。
- 长跳转/分支松弛的具体序列与收敛策略（`11 §4.5` 只固定数据接口）。
