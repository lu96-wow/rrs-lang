# 0002 · 模块系统：module symbol、provide/require、命名空间

- **状态**：已接受（表示层已被 `0003` 修订）
- **日期**：2026-12-09
- **新增**：`stable/12-modules.md`
- **修改**：`stable/01-syntax.md`（binding/resolve 增加 space；module symbol；模块协议形式）、`stable/05-objects.md`（global-desc 键改为 module-symbol）、`stable/07-rt-lang.md`（`rt` 是模块 profile，有 provide/require）、`stable/08-pipeline.md`（module symbol key、BIR、初始化顺序）、`stable/09-host.md`（模块拓扑序初始化）、`stable/10-multi-runtime.md`（多模块链接已定）、`stable/11-image-map.md`（`layout-bind` 改为模块协议形式，`bind` 使用完整 module-symbol）、`todo/T3-host.md`（§1/§2 已定）、`README.md`（文档表、管道、MO1–MO9）、`rejected.md`（模块层否决方向）、`frontend/README.md`（未实现说明）
- **前置**：`0001-image-map.md`

## 动机

原设计里模块级 key 只是 `(module-path . sym)`：

- 不带类型信息，无法做跨模块 `rt` 类型检查与 `layout-bind` 的 kind/size/align 检查；
- 多个 module 同名时只能靠裸符号/路径区分，容易碰撞；
- 没有 `provide`/`require`，模块间依赖不显式；
- 宏、类型、值共用一个绑定空间，`provide`/`require` 无法分别选择；
- `layout-bind` 之前是宏标记，不能表达“当前模块的名字对象”。

## 决定

1. **module symbol** = `(descriptor . (module-path name))`，纯数据。
   - `descriptor = (value τ) | (procedure sig) | (type decl) | (macro 1)`。
   - `name-object = (module-path name)` 是链接器/全局槽的全局唯一名字。
2. **三个命名空间**：`value` / `type` / `macro`。
   - 同一名字可跨空间共存；value 与 procedure 互斥。
   - `resolve` 增加 `space`；宏在 phase 1，类型在 phase 0。
3. **provide/require**：
   - 无隐式导出；只有 `provide` 的名字可 `require`。
   - 导入是原始 module symbol 的别名；rename/prefix/only/except 只改名字。
   - 支持 `rename-out` / `prefix-out` / `except-out` / `all-defined-out` / `all-from-out` 与 `rename-in` / `prefix-in` / `only-in` / `except-in`。
   - 依赖图无环；provider 先展开、先初始化。
4. **layout-bind 是模块协议形式**（不是 provide/require，也不是表达式）：
   - 只接受当前 module 自己定义的 value/procedure；
   - 用完整 module symbol 记录到 image-map link；
   - procedure 类型钉 code，value 类型钉存储；
   - 一对一；kind/flags/size/align 检查。
5. **image-layout 的 bind 项使用完整 module-symbol**，不再用 `(module-path id)`。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S3** | 细化：绑定表按 `phase × space × sym`；`resolve` 必须带 space |
| **S9** | 不变：`provide`/`require`/`layout-bind` 是模块协议形式，不是表达式 core form |
| **R2** | 不变：provide/require 是编译期别名，无运行期模块表/重定位 |
| **R3/R9** | 细化：跨模块类型使用 module symbol 的 type，不按文本名匹配（表示层后由 `0003` 改为 type struct） |
| **L11** | 细化：binds 使用完整 module-symbol |
| 新增 | **MO1–MO9**（`README.md §5`、`12 §9`） |

## 兼容性

- `(module-path . sym)` 形式的旧 key 全部替换为 module symbol；`global-desc`、BIR、linker 表同步。
- 没有 `provide` 的定义不再自动对外可见；跨模块使用必须显式 `provide`/`require`。
- `layout-bind` 不再是宏标记；由模块展开器在顶层处理。
- image-map 仍恰好一个；其 `bind` 项改为完整 module-symbol。

## 未解决

- `define-struct` 的 `struct-out` 导出糖（T1）；
- syscall 接口与多实例启动顺序（T3 §3–§5）；
- `.map`/链接器符号表文件格式；
- 长跳转/分支松弛（`11 §4.5`）。
