# 0007 · 模块设计与 boot/prelude 边界澄清

- **状态**：已接受
- **日期**：2026-12-09
- **修改**：`stable/12-modules.md`（修正 §4 重复标题；新增 §1.1 boot/prelude 边界；§2.1 明确 initial-env 先于 `require` 导入）、`stable/01-syntax.md`（§7 增加 initial-env 说明；§8.1 第一遍先确认 initial-env）、`README.md`（MO4 措辞：只约束用户 module）

## 动机

实现 `syntax-rules` / `syntax-case` / `with-syntax` / `syntax` 后，boot-0/boot-1/prelude 与模块系统的关系变得更具体：

- `01 §7` 把 boot/prelude 定义为库层；
- `12 §1` 规定“没有隐式导出”；
- 但两者没有说明 boot/prelude 是否算用户 module、是否需要 `require`、是否参与 module graph / module-symbol / label index。

如果按字面理解 `12 §1`，每个用户 module 都需要 `require` boot/prelude，形成自举鸡生蛋问题；而当前实现把 boot/prelude 放在 `initial-env`，由 **S3** 的 fallback 层提供。

## 决定

- boot-0 / boot-1 / prelude 属于 **initial-env**，不是用户 module。
- 每个用户 module 展开前，core form、P1、boot/prelude 已就绪；用户 module 不需要 `require` 它们。
- 它们不参与 module graph、module-symbol、label index、provide/require；**MO4** 的“没有隐式导出”只约束用户 module。
- 它们是 **S3** 的 fallback 层；用户 module 自己的定义/导入按 scope 子集关系遮蔽它们。
- `require` / `provide` / `layout-bind` 是 module 顶层保留形式，不得被同名宏/定义遮蔽。
- in-language boot-0/boot-1 的加载机制仍是实现/`T1`/`T3` 的待定项，不改变上述边界。
- `12 §2.1` 的模块展开步骤明确为：先确认 initial-env，再安装 `require` 导入，再展开模块体。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **S3** | 不变；boot/prelude 是 initial-env fallback，用户绑定按 scope 子集遮蔽 |
| **S9** | 不变；boot/prelude 仍是库/宿主层，不是编译器内置语法知识 |
| **MO4** | 澄清：只约束用户 module，不约束 initial-env |
| **MO8** | 不变；boot/prelude 仍是编译期擦除 |

## 兼容性

- 用户可见语义不变；只是把当前实现已经采用的 initial-env 行为写成明确条款。
- 未来若把 boot/prelude 改成显式 module，需要新的 change 记录，不得直接依赖当前条款。

## 未解决

- in-language boot-0/boot-1 的加载机制（多 module/`require` 或专门 boot 加载器）。
- 当前前端仍是单 module 的 v1 子集：模块级 key 是 `(path . sym)`，transformer 是 phase 0 的 `binding 'transformer`，没有 module symbol / `space` / provide / require / layout-bind。这是实现差距，不是本次设计变更。
