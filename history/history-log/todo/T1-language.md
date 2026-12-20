# T1 · 待定：语言能力

> **待定，先记录。** 这些是语言层还没定、只能等实现或使用场景逼出形状的项。
> 已定内容见 `stable/`。不阻塞编译器主体工作。

---

## 1. 语言完整性

| ID | 要定 | 已知约束 |
|---|---|---|
| B1 | 多值返回编码、`apply`、变参 | 单值返回在 `a0`（**C9**）；多值约定可预留为 `a0`=count、`a1`–`a7`=值。连带：v1 无变参 ⇒ 无 `map`/`for-each`/`apply`（`06 §1.3`） |
| B2 | 异常模型：`raise` / `guard` / `with-exception-handler`；`trap` 的策略（raise / abort / 退出）；`dynamic-wind` 与延续的交互 | `trap` 的**机制**已定（**C11**），策略未定 |
| B3 | 动态绑定：`parameterize` 需要 continuation mark，而 `with-continuation-mark` 明确不做。要么 v1 不做 parameter，要么用 prompt 模拟 | prompt 语义已定（`04 §7.4`） |
| B4 | `define-struct`：`scheme` 侧目前没有任何结构体定义形式 | record 的类型码与布局已定（`05 §1.2`），缺一个"分配同尺寸 record"的原语 |

## 2. 前端收尾

| ID | 要定 | 已知 |
|---|---|---|
| C1 | `let-syntax` / `with-syntax` / 展开期 `let`：boot-1 写模式编译器需要 | 目前只有顶层 `#%define-syntaxes`；至少要在 `01 §1` 显式声明"v1 没有局部宏" |

## 3. 启动细节

| ID | 要定 |
|---|---|
| D1 | `_start` 实现、section 对齐、`la` 的 PC-relative 范围、符号表格式（`09 §1`） |
| D2 | `rt → scheme` 的受控入口（回调 / finalizer）；finalizer 期间禁止分配（**R6**） |

> 段大小/增长归 `T2`；多模块链接与映像组织归 `T3`。

## 4. 其他语言缺口

| 项 | 状态 |
|---|---|
| 数值域 | 已定：只有 fixnum，溢出/除零 `trap`（**R16**） |
| 字符串 | 已定：`utf-string` / `utf-string-zero`（**M19**） |
| 延续一次性优化 | 见 `T2 §7` |
