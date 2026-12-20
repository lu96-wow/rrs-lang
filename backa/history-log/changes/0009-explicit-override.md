# 0009 · 显式覆盖（override）

- **状态**：已接受
- **日期**：2026-12-09
- **修改**：`stable/12-modules.md`（§2 模块协议表/规则；新增 §5.6；MO6 细化、新增 MO11；错误表）、`stable/01-syntax.md`（§3.3 `add-binding!`；§8/§8.1/§9.1 模块协议）、`README.md`（MO6/MO11）、`rejected.md`（隐式 last-wins）
- **实现**：`frontend/` 的 `define/override`、`define-syntax/override`、`(override ...)` 定义形式

## 动机

模块级定义/导入/导出冲突当前只有“报错”与“改名字”两种处理。实际工程里有时确实需要让一个定义替换同名的导入或早先定义，但**静默 last-wins** 会让依赖、导出和初始化顺序依赖声明位置，难以审计。

需要一种显式、局部、可检查的覆盖操作：只有写出来才允许替换；没写就是错误。

## 决定

- 新增模块协议形式：

  ```scheme
  (override <binding-form>)
  ```

  `<binding-form>` 可以是 `#%define-values`、`#%define-syntaxes`、`require`、`provide`、`layout-bind`。
- `override` 必须是 module 顶层字面形式，不是表达式 core form；`scheme` 的 13 个 core form 不变（**S9**）。
- 语义：处理内层形式时，若其安装的绑定/导入/导出/layout-binding 与已有项在**同一 phase、同一 space、同一本地名、同一 scope set** 上冲突，则替换旧项；否则等价于直接写内层形式。
- 没有 `override` 的冲突仍然是错误；不得静默 last-wins（**MO6**）。
- `override` 只影响内层形式提到的名字，不改变词法遮蔽（**S3**），也不跨 space（value/macro/type 可同名共存，不需要 override）。
- 糖：
  - `(define/override id rhs ...)`
  - `(define/override (f args) body ...)`
  - `(define-syntax/override name transformer)`
  - `require/override` / `provide/override` 可后续补充；v1 先要求字面 `(override (require ...))`。
- `add-binding!` 增加 `override?` 标志；只有模块协议 `override` 会设置它。错误信息提示“use override to replace it”。
- `require` / `provide` / `layout-bind` / `override` 作为模块顶层保留名，不允许被同名定义/宏遮蔽。
- 模块扫描在 override 定义时移除旧的 `define` / `syntaxes` 项，保证最终模块体只有一份定义。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S3** | 不变；词法遮蔽仍按 scope 子集，override 不改变它 |
| **S9** | 不变；`override` 是模块协议形式，不是 core form |
| **MO6** | 细化：冲突默认错误；只有 `override` 可显式替换 |
| **MO11** | 新增：显式覆盖只替换同 phase/space/local name/scope set 的冲突项；不得隐式 last-wins |

## 兼容性

- 现有重复定义行为从“错误”保持不变；新增 `define/override` 等糖。
- `add-binding!` 的旧调用不变（`override?` 默认 `#f`）。

## 未解决

- `require/override` / `provide/override` 糖。
- `override` 包住 `begin` 或多个定义时的展开规则（当前只接受一个 binding form）。
- `layout-bind` 的一对一覆盖细节（替换哪一侧、是否允许改变 kind/flags）。
- 当前前端仍是单 module；导入/导出冲突的 override 尚未有消费者。
- `override` 目前只实现 `#%define-values` / `#%define-syntaxes`；`require` / `provide` / `layout-bind` 的 override 在模块系统落地时实现。
