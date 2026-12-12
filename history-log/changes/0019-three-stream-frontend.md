# 0019 · 三流前端：通用宏展开、模块接口与链接协议

- **状态**：提议，待审
- **日期**：2026-12-11
- **修改**：`syntax/`（通用展开器）、`modules/`（接口/协议）、`driver/`（展开编排）、
  `scheme/`、`rt/`、`asm/`、`layout/`（下游消费者）
- **关联**：`01`、`08`、`11`、`12`、`14`、`0017`、`0018`
- **取代**：本文取代“用 profile 文件把语言 core form / parse / typecheck 注入展开器”的方案。

## 0. 一句话

宏展开器只做 **syntax → syntax + 模块协议**，不调用任何语言专用函数；展开后向下游输出
**syntax / interface / protocol 三路数据**。`scheme`、`rt`、`asm`、`layout` 都是这三路数据的
消费者，而不是展开器的 profile。

---

## 1. 问题

当前实现和“所有 module 都是 s-exp、都支持宏、`require`/`provide` 可由宏生成”的目标冲突：

1. **宏展开和语言语义耦合**
   - `syntax/expand.rkt` 只接受 `scheme`，并拒绝 `rt`；
   - `expand-module` 自带 scheme core form、binder、prelude；
   - 如果继续把 `rt` / `asm` / `layout` 的 core form 塞进展开器，就会形成
     “宏层依赖语言层、语言层又依赖宏层”的双向耦合。

2. **模块图在展开之前静态建立**
   - `modules/graph.rkt` 扫原始 datum 的 `require`；
   - 宏生成的 `require` 不在图里；
   - 若先展开再建图，又需要 imports 才能展开，形成环。

3. **语言 parser 直接吃 datum**
   - `rt/parse.rkt`、`asm/parse.rkt`、`layout/elaborate.rkt` 消费原始 datum；
   - 宏展开后如果 `stx->datum`，scope 丢失，卫生性被破坏。

因此不能靠“给展开器加 profile”解决；必须把**展开、模块协议、语言语义**分成三个明确的层。

---

## 2. 决定

1. **展开器是语言无关的。**
   - 只知道：syntax、scope、macro、phase-1、模块协议形式。
   - 不知道：`define-var` / `define-fun` / `struct` / `let` / `region` / `label` / `asm`。

2. **展开后输出三路数据。**
   - `syntax-stream`：完全宏展开后的语言形式；
   - `interface-stream`：模块接口（value / type / macro / label space）；
   - `protocol-stream`：链接/布局指令（layout 声明、entry、layout-bind、bind-rt-entry）。

3. **语言 binder 的 scope 由语言声明阶段建立。**
   - 展开器只建立 macro scope 和模块级 macro 绑定；
   - 局部 value/type binder 的 scope 由各语言声明/解析阶段用 `common/scope.rkt` 建立；
   - 展开器不再实现 `lambda` / `let` / `define` 的 binder 规则。

4. **两张依赖图分开。**
   - macro dependency graph：决定展开顺序；
   - runtime value/type graph：决定声明、类型检查、初始化顺序；
   - 同一张图内必须无环；跨 phase 的环允许分别成立。

5. **展开后不再展开宏。**
   - profile parser 只消费 `syntax-stream`；
   - 不允许 parse 阶段回头调用 expander。

---

## 3. 流图

```text
read-all (syntax)
  │
  ▼
common expander
  │  输入：raw module syntax + macro imports
  │  处理：define-syntax / begin-for-syntax / macro application /
  │        require / provide / override / begin
  │
  ├── syntax-stream     : (listof syntax)       ; 宏已展开，语言形式保留
  ├── interface-stream  : module-interface      ; value / type / macro / label
  └── protocol-stream   : link-protocol         ; layout / entry / bind
  │
  ├── scheme  consumer  : declare/binder → parse/static
  ├── rt      consumer  : declare/binder → parse/typecheck → flow
  ├── asm     consumer  : labels/instr → asm-module
  └── layout  consumer  : declarations → elaborate（measure 之后）
  │
  ▼
lower / RA / vasm
  │
  ▼
collect → measure → layout elaborate → layout link → encode
```

---

## 4. 三路数据

### 4.1 `syntax-stream`

```text
syntax-stream := (listof syntax)
```

内容：

- 所有宏调用已消失；
- `require` / `provide` / `override` / `layout-bind` / `bind-rt-entry` /
  `define-syntax` / `#%define-syntaxes` / `begin-for-syntax` 已从模块 body 中移除；
- 模块顶层 `begin` 已拼接；
- 语言形式原样保留，例如：
  - scheme：`#%define-values`、`lambda`、`if`、`#%app`；
  - rt：`define-var`、`define-fun`、`struct`、`let`、`asm`；
  - asm：`label`、`addi`、`j`；
  - layout：`region`、`place`、`symbol`、`entry`。

约束：

- **不得**在 `syntax-stream` 上再次展开宏；
- 语言 parser 只能消费它，不能修改 module 协议；
- quote / quote-syntax / `#%datum` 内部数据保持不透明。

### 4.2 `interface-stream`

```text
interface-stream := module-interface

module-interface
  path
  lang                     ; 只用于诊断和下游选择消费者
  requires                 ; (listof require-entry)
  provides                 ; (listof provide-entry)
  spaces                   ; value / type / macro / label
  macro-bindings           ; phase-1 transformer 表（内存对象）
```

`require-entry`：

```text
(require-entry source-path spec resolved-spaces)
```

`provide-entry`：

```text
(provide-entry local-name export-name space)
```

规则：

- `interface-stream` 内部按 space 分开；`macro` 在展开阶段完成，
  `value` / `type` / `label` 由语言声明阶段补签名；
- `macro` transformer 是内存闭包，不是纯数据；跨进程编译需要 boot-0/boot-1
  后才能序列化，本变更不解决；
- 一个名称可以跨 space 共存（`12 §4`）；
- `interface-stream` 是 provider 和 dependent 之间的唯一接口；
  语言 consumer **不得**回头读 provider 的原始 syntax。

### 4.3 `protocol-stream`

```text
protocol-stream := link-protocol

link-protocol
  layout-declarations      ; layout module 的 expanded syntax
  entry                    ; (entry <label-chain>)
  layout-binds             ; (module-symbol <layout-symbol>)
  rt-entries               ; bind-rt-entry
```

规则：

- `protocol-stream` 只放**不属于任何语言语义**的跨模块链接指令；
- `layout` 的 `region` / `place` / `symbol` 仍在 `syntax-stream` 里，
  由 layout consumer 消费；`entry` 的 label chain 进入 `protocol-stream`；
- `layout-bind` / `bind-rt-entry` 可以出现在宏展开结果里；
- `protocol-stream` 在展开后定型，link 时消费；
- `layout elaborate` 仍必须等 `measure` 之后。

---

## 5. 通用 expander

### 5.1 它知道什么

只注册以下语言无关形式：

```text
module
begin
require
provide
override
#%define-syntaxes / define-syntax 糖
begin-for-syntax
quote
quote-syntax
#%datum
```

`define-syntax` / `syntax-rules` / `syntax-case` / `begin-for-syntax` 的 phase-1
求值机制保持现状；这是宏语言本身，不是后端语言。

它**不知道**：

```text
define-var / define-fun / struct / let / if / lambda / set!
region / place / symbol / entry
label / addi / j / asm
```

这些形式一律原样留在 `syntax-stream`，由下游 consumer 解释。

### 5.2 展开规则

```text
expand(node):
  if node 在 quote / quote-syntax / #%datum 下:
      原样返回，不递归

  if node 是 list:
      head = node[0]
      if head 是 macro 绑定:
          node = apply-transformer(node)
          return expand(node)
      else:
          return 原 head + 递归 expand(其余元素)

  if node 是模块顶层 begin:
      拼接到当前顶层序列

  if node 是模块协议形式:
      处理协议，不进入 syntax-stream

  else:
      原样返回
```

关键点：

- 通用递归只依赖“列表”和“macro 绑定”，不依赖语言 core form；
- `quote` / `quote-syntax` / `#%datum` 是唯一的数据屏障；
- 语言形式内部的子表达式也会被递归展开，因为宏可以在任意 s-exp 位置出现。

### 5.3 binder 归属

展开器只做两件事：

1. 新建 macro scope / macro 绑定；
2. 对宏输入/输出做 scope flip 和 origin 记录。

它**不**为以下 binder 建立局部 scope：

- `lambda` / `let` / `define` / `define-var` / `define-fun`；
- `struct` 字段；
- `asm` bind / `label`。

这些由语言声明阶段建立：

```text
rt 声明阶段:
  (let (((s64 x) e)) body)
    -> 给 x 和 body 加 local scope
    -> 用 common/scope.rkt 解析 x
```

只要下游使用同一套 `common/scope.rkt`，宏引入的 binder 仍然能和用户同名 binder 区分开。

### 5.4 模块状态机

```text
unstarted -> expanding -> expanded
```

`expanded` 后：

- `syntax-stream` 定型；
- `interface-stream` 的 macro 部分定型；
- `protocol-stream` 定型；
- 不再修改该模块的宏导出。

循环检测：

- 任何 `expanding` 模块被再次展开 ⇒ 报 macro require cycle；
- 错误信息必须带完整 path 栈。

---

## 6. 模块协议语义

### 6.1 `require`

`require` 可以由宏生成。处理规则：

1. 在展开顶层 forms 时遇到 `require`；
2. 展开 spec（spec 本身是数据，可由宏生成）；
3. 记录到 `interface-stream`；
4. 如果该 spec 可能导入 macro：
   - 递归展开 provider；
   - 取 provider 的 macro exports；
   - 安装到当前 module 的 macro 环境；
5. 如果该 spec 只导入 value/type：
   - 只记录接口，不要求 provider 先做语言分析。

“是否可能导入 macro”的判定：

- `(macro id)`、`(only-in p (macro id))`：是；
- 无 space 选择器的通用 spec：是（因为 provider 可能导出宏）；
- `(only-in p (value id) (type id))`：否；
- `(except-in ...)` / `rename-in` / `prefix-in`：按内层 spec 判定。

字面 `require` 允许出现在模块顶层任意位置，展开前预扫描并先安装；
宏生成的 `require` 从它在源码中出现的位置起生效。  
如果要求宏生成的 `require` 也“位置无关”，需要 header 定点迭代，不在本变更范围。

### 6.2 `provide`

- 收集展开后出现的所有 `provide`；
- `macro` space 立即在展开阶段定型；
- `value` / `type` / `label` space 只记录名字和导出名；
- provider 完成语言声明阶段后，interface 的 value/type/label 部分补齐；
- dependent 必须等 provider 的 interface 定型后才能做语言声明/分析。

`provide` 可以由宏生成，不需要定点迭代。

### 6.3 `override`

- 包住一个定义 / require / provide / layout-bind；
- macro 绑定由展开器处理；
- value/type/label 绑定和导入的 override 记录到 `interface-stream`，
  由语言声明阶段执行；
- override 不改变词法遮蔽，只替换同 phase/space/local name 的冲突项。

### 6.4 `begin` / `begin-for-syntax`

- 模块顶层 `begin` 在展开时拼接；
- `begin-for-syntax` 在 phase 1 求值，不进入 `syntax-stream`；
- 表达式位置的 `begin` 由语言 consumer 处理。

### 6.5 `layout-bind` / `bind-rt-entry`

- 由展开器识别并移出 body，进入 `protocol-stream`；
- 可以宏生成；
- 目标定义的检查在语言声明/类型检查之后：
  - `layout-bind`：目标必须是当前 module 自己定义的 value/procedure；
  - `bind-rt-entry`：目标必须是当前 module 的零参数 `define-fun`；
- kind/flags/size/align 和地址检查仍在 layout link。

---

## 7. 依赖图与环

### 7.1 macro dependency graph

```text
edge A -> B : A 的 require 可能导入 B 的 macro
```

用途：

- 决定展开顺序；
- 保证 provider 的 macro exports 在 dependent 展开前可用；
- 这张图必须无环。

### 7.2 runtime value/type graph

```text
edge A -> B : A 的 require 实际导入 B 的 value/type/label
```

用途：

- 决定语言声明、类型检查、初始化顺序；
- 决定 lower / layout 的 module 顺序；
- 这张图必须无环。

注意：runtime graph 由 `interface-stream` 解析后的实际 space 导入决定，
不是直接由 `require` 字面形式决定。  
这样 macro-only 的跨 profile require 不会产生运行期 init 边。

### 7.3 跨 phase 环

允许：

```text
A --macro--> B
B --value--> A
```

展开顺序：先 B 后 A。  
运行期顺序：先 A 后 B。  
两张图各自无环即可。

不允许：

- macro 图内部成环；
- runtime 图内部成环。

---

## 8. 阶段位置

| 形式 / 数据 | 处理阶段 | 说明 |
|---|---|---|
| 字面 `require` | 展开前预扫描 + 展开时安装 | 保持顶层任意位置可用 |
| 宏生成 `require` | 展开时，遇到即处理 | 从出现位置起生效 |
| `provide` | body 展开完成后 | 可由宏生成；macro 立即定型，value/type 后补 |
| `define-syntax` / `begin-for-syntax` | 展开时，源码序 | phase-1 |
| `override` | 展开时 | 定义/导入/导出/layout-bind |
| `layout-bind` / `bind-rt-entry` | 展开后、语言检查前 | 可宏生成；目标检查在语言声明后 |
| 语言 binder / scope | 语言声明阶段 | `lambda` / `let` / `define-var` / `label` |
| 语言 parse / typecheck | 展开后，runtime 拓扑序 | 消费 syntax + interface |
| `region` / `place` / `symbol` | 展开时保留，measure 后 elaborate | 参数不透明 |
| `entry` | 展开后进入 protocol | link 时解析地址 |
| layout link | measure 之后 | 顺序不变 |
| encode | link 之后 | 顺序不变 |

---

## 9. 各语言消费者

### 9.1 `scheme`

- 消费 `syntax-stream` + `interface-stream`；
- 在 scheme 声明阶段建立 module/local binder scope；
- 再做 parse / static；
- scheme 的宏使用与其他 profile 相同，不再有单独 expander。

### 9.2 `rt`

- 消费 `syntax-stream` + `interface-stream`；
- 声明阶段：
  - 建立类型环境；
  - 登记 `define-var` / `define-fun` / `struct` / `layout-struct`；
  - 建立 `let` / 块顶层 binder scope；
  - 解析类型；
  - 生成 value/type signature，补进 interface；
- parse / typecheck 阶段：
  - 消费已声明的 syntax；
  - 不再回头做宏展开；
  - 检查 layout-bind / bind-rt-entry 目标。

### 9.3 `asm`

- 消费 `syntax-stream` + `interface-stream`；
- `label` / 指令作为普通语言形式；
- 指令参数由 asm 自己解释，展开器不拆；
- label 是 `label` space；宏生成的 label 需要唯一名字时使用
  `generate-temporaries` 或显式命名；
- `provide` / `require` 支持 label 与 macro。

### 9.4 `layout`

- 消费 `syntax-stream` + `protocol-stream`；
- `region` / `place` / `symbol` / `entry` 是 layout 语言形式；
- 参数是链接脚本数据，展开器不递归解释其语义；
- `define-syntax` / `begin-for-syntax` 允许；
- `#%define-values` 等运行期定义禁止；
- `require` / `provide` 只允许 macro / 编译期 type；
- `elaborate` 仍必须在 `measure` 之后。

---

## 10. 不变量

| ID | 不变量 |
|---|---|
| **F1** | 展开器不 require / 调用任何语言层代码；`syntax/` 不依赖 `scheme` / `rt` / `asm` / `layout` |
| **F2** | `syntax-stream` 中不再出现宏调用和模块协议形式 |
| **F3** | 展开后不再展开宏；语言 consumer 只消费三路数据 |
| **F4** | macro dependency graph 无环；runtime value/type graph 无环 |
| **F5** | provider 的 interface 定型后，dependent 才能做语言声明/分析 |
| **F6** | macro-only require 不产生 runtime init 边 |
| **F7** | `layout elaborate` 在 measure 后；`layout link` 在 elaborate 后；encode 在 link 后 |
| **F8** | `require` / `provide` / `layout-bind` / `bind-rt-entry` 都可以由宏生成 |
| **F9** | 模块展开顺序确定：源码序 + macro dependency DFS 后序 |
| **F10** | 跨 profile 只允许 macro（和 layout 的编译期 type）导入；value/type 仍同 profile |

---

## 11. 错误

- macro require cycle：展开时，带完整 path 栈；
- runtime value/type cycle：语言声明/分析阶段；
- `require` 未知 module path；
- `provide` 未定义名字 / 导出名冲突；
- `override` 目标非法或跨 phase/space；
- `layout-bind` 目标不是当前 module 定义 / 不是显式 layout symbol / 重复绑定；
- `bind-rt-entry` 不是零参数 `define-fun` / 全程序不唯一；
- layout 声明重名、越界、重叠、size 不足；
- 宏生成协议形式但不在模块顶层；
- `syntax-stream` 残留协议形式或宏调用（内部错误）。

---

## 12. 当前架构影响

| 组件 | 处理 |
|---|---|
| `syntax/expand.rkt` | 改成通用宏 + 模块协议展开器；scheme core form/binder 移出 |
| `syntax/env.rkt` | 分成通用宏环境 + 语言 prelude 数据；不注入语言回调 |
| `modules/graph.rkt` | 静态建图删除；改成展开驱动发现 + 确定性排序 |
| `modules/scan.rkt` | 降为字面协议预扫描 / 展开后协议收集 helper |
| `modules/signature.rkt` | 改成 `interface-stream` 的 value/type/macro/label space |
| `rt/scope.rkt` + `rt/parse.rkt` | 拆成 declare（声明/签名）和 analyze（parse/typecheck）；消费 syntax |
| `scheme/parse.rkt` | 接管 scheme binder scope；消费 syntax |
| `asm/parse.rkt` | 消费 syntax + interface；label 检查 |
| `layout/elaborate.rkt` | 消费展开后的 layout declarations；仍在 measure 后 |
| `driver/program.rkt` | 新增 `expand-program` 阶段；再进入语言分析和 assemble |
| `bir/vasm/backend` | 不变 |

`14 §1 P4` 的依赖方向需要调整：

```text
common ← syntax
common ← modules ← driver
common ← scheme / rt / asm / layout ← driver
```

`syntax/` 不得依赖任何 profile；`modules/` 只消费三路数据，不调用语言 parser。

---

## 13. 迁移顺序

1. 写入本文并确认三路数据契约；
2. 把 `syntax/expand.rkt` 收缩成通用宏展开器；
3. scheme 前端迁移到“消费 syntax-stream + 自己建 binder scope”；
4. 新增 `expand-program`：展开驱动建图、macro 图、三个 stream；
5. rt 拆 declare / analyze，消费 syntax-stream；
6. asm / layout 消费 syntax-stream；
7. `require` / `provide` 宏生成用例；
8. 跨 profile macro 导入；
9. 循环检测、确定性和回归测试。

---

## 14. 待审问题

1. **局部 value/type binder 的 `free-identifier=?`**
   - 通用展开器不建立局部 value/type binder；
   - 因此宏 transformer 在 phase 1 对局部 value 标识符做 `free-identifier=?`
     时，绑定身份不完整；
   - v1 是否接受“只保证 macro space 的绑定身份”？
   - 若不能接受，需要新增一个语言无关的 binder 标注协议，而不是回到 profile 回调。

2. **通用递归与不透明数据**
   - 目前只有 `quote` / `quote-syntax` / `#%datum` 是数据屏障；
   - layout 的 `region` 参数、asm 的指令参数如果包含同名宏，是否允许被展开？
   - 建议：需要纯数据时显式 `quote`；否则宏可以出现在任意 s-exp 位置。

3. **宏生成 `require` 的位置语义**
   - 本文采用“出现位置之后生效”；
   - 是否需要在 header 阶段做定点迭代，使宏生成 `require` 与字面 `require`
     一样位置无关？

4. **`layout` 的 `require` / `provide`**
   - 本文只允许 macro / 编译期 type；
   - 如果 layout 需要引用运行期 value，应显式禁止，而不是让 layout 变成运行期 module。

5. **interface 的序列化**
   - macro transformer 是闭包，当前只能进程内传递；
   - 跨进程/分段编译需要 boot-0/boot-1 和宏序列化，本文不定义。
