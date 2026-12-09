# 05 · 未决项

按阻塞程度排列。每条只列"要决定什么"与已知约束，不展开讨论。

---

## A. 阻塞级（不决定就写不出编译器/运行时）

### A1 原语目录与对象类型目录（`scheme` profile）

**要定**：`scheme` 侧完整原语表（名字、签名、是否分配、错误行为）+ 对象 `type` 码目录与每种类型的字布局（`pair` 字段数、`vector` 长度位置、`string` 表示、`symbol` 是否 intern、`flonum` 是否存在…）。

**为什么阻塞**：`02 §4.1` 只冻结了对象头的位域，没有类型码；`04 §6.2` 只有 rt 侧原语。没有这两张表，prelude 与任何程序都写不出来，GC 也无法确定扫描规则。

**已知约束**：两者必须一起定（原语签名是类型布局的消费者）；`val` 不得作为 struct 字段或 array 元素。

### A2 `rt` 的 core AST / 类型检查 / lowering

**要定**：`rt` 的 core-expr 结构；类型检查插在管道哪一段；`define-var` 的"块定义区"如何界定；`while`/`return`/`if` 的 lowering；定值（definite initialization）算法。

**为什么阻塞**：GC、分配器、段管理必须用 `rt` 写，而 `rt` 目前只有 surface + 类型 + 原语表。这也是 GC 算法实现的前置。

**已知约束**：目标后端唯一 —— 与 `scheme` 相同的 ABI（**R1**）。

### A3 GC 算法

**要定**：拷贝 / 分代 / 标记整理；分配慢路径（`ap + n > lim` → `gc-entry`，返回后重载 `ap`）；写屏障（若分代）；大对象与 immobile 区；`owner-tied` 的 raw 块与 owner 的绑定。

**已知约束**：
- 只在 safepoint 运行，此时活值全在槽（**M7**）；
- **不得分配**（**R6**）⇒ 拷贝式必须用 Cheney 的 scan/alloc 指针，不能用 worklist；
- 段与 owner 不移动（**M14**），只需按段类型扫描；
- 根集合封闭（**M12**）。

---

## B. 语言完整性

| ID | 要定 | 已知约束 |
|---|---|---|
| B1 | 多值返回编码、`apply`、变参 | 单值返回在 `a0`（**C9**）；多值约定可预留为 `a0`=count、`a1`–`a7`=值 |
| B2 | 异常模型：`raise` / `guard` / `with-exception-handler`；`trap` 的策略（raise / abort / 退出）；`dynamic-wind` 与延续的交互 | `trap` 的机制已定（**C11**），策略未定 |
| B3 | 动态绑定：`parameterize` 需要 continuation mark，而 `with-continuation-mark` 明确不做。要么 v1 不做 parameter，要么用 prompt 模拟 | prompt 语义已定（`03 §7.4`） |
| B4 | `define-struct`：`scheme` 侧目前没有任何结构体定义形式 | 需要一个"分配同尺寸原始对象"的原语 |

---

## C. 前端收尾

| ID | 要定 | 已知 |
|---|---|---|
| C1 | `let-syntax` / `with-syntax` / 展开期 `let`：boot-1 写模式编译器需要 | 目前只有顶层 `#%define-syntaxes`；至少要在 `01 §1` 显式声明"v1 没有局部宏" |
| C2 | 数值域：reader 允许 `number`，但值表示只有 63 位 fixnum，**没有浮点** | 要么 v1 整数 only（reader 拒绝 `.`/`e`），要么在 A1 里留 `flonum` 类型码 |
| C3 | 字符串/vector 的可变性与原语集 | 字符串在 v1 定为不可变（`01 §9.4`）；vector 未定 |

---

## D. 镜像与启动

| ID | 要定 |
|---|---|
| D1 | `_start` 实现、section 对齐、`la` 的 PC-relative 范围、符号表格式 |
| D2 | 段大小、增长策略、空闲复用；段末保留区大小（**C12**） |
| D3 | `rt → scheme` 的受控入口（回调 / finalizer）；finalizer 期间禁止分配（**R6**） |

---

## E. 优化（不阻塞）

| ID | 内容 | 与已定约束的关系 |
|---|---|---|
| O8 | 帧复用（允许目标帧小于调用者帧并回收空间） | 帧遍历靠帧链，不受影响；`used` 计算需调整 |
| O9 | lazy resume + 帧级 COW | 与 **M10**（禁止原地 resume）互斥，需同时实现 COW |
| O10 | box 是否快照 | 与 **M9**（原地写）互斥；属语义变更 |
| O12 | 外来指针的运行时寿命校验 | 目前是政策，非强制 |
| O13 | 无分配区内是否允许"预分配后再分配" | 目前 **R6** 全禁 |
| O15 | resume 免拷贝（目标段空闲时原地复用） | 与 **M10** 互斥，需别名/一次性分析 |
| O16 | immobile 区碎片治理 | 实现自由度 |
| O17 | 标准 ABI 后端作为 FFI 通道 | v1 不做；`sp` 已预留 |
