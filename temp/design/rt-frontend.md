# rt 前端与绑定/类型架构

> 本文记录 rt 语言后端流水线中前端、模块绑定、静态类型与 LIR 衔接的当前实现约定。
> **完整 rt 世界规范（类型/内存/聚合/asm/helper/路线）见 `design/rt-world.md`。**
> rt raw 机器 ABI 见 `design/rt-abi.md`，接口产物见 `design/rt-interface.md`，
> 后端分层见 `design/backend.md`，语言/模块表面语法见 `design/module-syntax.md`。

## 1. 流水线

```text
rt source / module forms
  -> reader 归一化 + 默认语法模块注入
  -> macro 展开（宏与 phase；require/provide 形式归一化）
  -> rt declare（模块作用域唯一 binding id、provider-first 拓扑、
                require/provide 投影、签名/入口；struct/layout 后续）
  -> rt parse（expression -> raw AST；局部 formal/let 分配 dense local-id）
  -> rt type check（raw AST -> 新的 immutable typed AST，字面量 ivar 收口）
  -> typed rt AST
  （declare/parse/check 均返回 (values output diagnostics)；frontend/driver 边界转异常）
  -> LIR lowering（lir-unop/lir-binop 带 type，显式 param/block terminator）
  -> optimize（常量折叠/传播/常量分支/死块/死纯 def）
  -> liveness（块级 bitset + 逐指令边界）
  -> regalloc（干涉图着色 + assign slot coloring/caller-save）
  -> assign（vreg -> preg/slot + 帧布局 + call-live slot map）
  -> emit（located LIR -> RV64 items；按 type 选择 signed/unsigned 指令）
```

约束：

- 前端只消费模块协议规范形式；宏 phase 绑定由 macro 层处理，rt value/function
  绑定由 rt 解析层按 `phase-runtime` 投影。
- 层间只传数据结构：declared-module/raw AST/typed AST/签名等均为 struct/variant/
  vector/hash；`->datum` / printable 视图只用于打印、诊断、测试，不参与 pass 间传输，
  也不从打印结果反解析语义数据。
- pass 返回 `(values output diagnostics)`；用户错误不中途抛宿主异常。诊断在
  `lang/rt/diagnostic.rkt` 收集，`frontend.rkt` 兼容入口和 driver 边界再统一转异常。
- 后端不重新按名字推导类型或查找绑定；绑定 id 与操作类型在进入 LIR 前确定。
- rt 的模块初始化与代码生成只消费带唯一 id 的 AST，不依赖源文件中的短名字。

## 2. 模块绑定与作用域身份

- 模块路径使用 `common/path.rkt` 的 `path-value`，图排序使用
  `common/topo.rkt` 的 provider-first 拓扑。
- 每个模块的函数/全局在合并前分配唯一 id（`declare.rkt`）：
  - `path__name`（例如 `(a)` 中的 `helper` -> `a__helper`）；
  - 该 id 进入 AST 的函数名、调用目标、全局名，并最终进入
    `rt_fn_<id>` / `rt_global <id>` 标签与数据符号，避免不同模块私有名字冲突。
- 局部绑定（参数/let）在 `parse.rkt` 内按函数分配 dense `local-id`，AST 引用、
  check 环境与 LIR lowering 均以 id 为键；源名只保留用于诊断。
- `provide`/`require` 解析复用 `common/module-spec.rkt` 的 variant struct，
  不再用临时 datum 形状猜测：
  - require 支持路径、`rename-in`、`prefix-in`、`only-in`、`except-in`；
  - provide 支持 `provide` 名字、`all-defined-out`、`rename-out`、
    `prefix-out`、`except-out`、`all-from-out`；
  - 不支持/不存在的 spec 报诊断，不静默忽略。
- 跨模块引用解析为 provider 的 binding id，而非重新按名字绑定；当前作用域内
  私有定义使用自己的 id，因此同名私有函数/全局可安全共存。
- 入口：rt 入口模块（或显式 entry path）的第一个函数；入口函数的 scoped id
  写入 `rt-program-entry`，`%rt-start` 通过它调用。
- 后续扩展：struct/layout/type namespace 与 `replace` 进 declare；rt 导出
  函数/全局/模块 init 的 raw 信息由 `rt-interface` 汇总（同一 binding id 与签名），
  不包含 scheme boundary manifest。

## 3. 静态类型与隐式转换规则

当前 rt 类型表示：
- 标量：`b8/b16/b32/b64`、`s8/s16/s32/s64`、`bool`、`void`、`never`、`addr`；
- 复合类型语法：`(ptr τ)`、`(array τ n)`、`(lambda-ptr (τ ...) τ)`、
  `(struct <name>)`（结构化类型为 `ptr-type`/`array-type`/`lambda-ptr-type`/
  `struct-type`；标量类型名是 interned symbol，不是 tagged list）；
- rt 核心类型面为整数/bool/void/never/addr/ptr/array/lambda-ptr/struct；
  `val/char/string/bytes/vector` 不属于 rt 类型，rt parse 拒绝
  `#%utf8/#%string/#%bytes/#%vector`。

规则：

1. **具体类型之间禁止隐式转换**：不同宽度/符号整数、`addr`/`(ptr τ)`、`bool`
   与整数、聚合/指针之间均不能互相赋值、传参、返回或参与同一运算。
2. **整数操作要求操作数类型对应**：
   - 算术/位运算/比较：两个整数操作数必须是同一具体整数类型；
   - 移位 `shl/shr/sar`：左右同型，结果同型；
   - `bool` 运算只接受 `bool`；
   - `=`/`!=` 只允许相同整数类型；有序比较仅整数。
3. **整数字面量是未定类型常量**：字面量引入 fresh integer ivar，在具体上下文
   （let 标注、return、call 参数、赋值、二元运算的兄弟操作数、if 分支等）中与
   具体整数类型统一；未约束默认 `s64`。收口后按最终整数类型做范围检查
   （如 `s8: -128..127`、`b8: 0..255`、`s64`/`b64` 64-bit 范围）；这是字面量定型
   与范围校验，不是具体类型之间的转换。reader 以 exact integer 读取，再由 check
   按最终类型检查范围。
4. **类型检查器为每个 `rt-prim` 和字面量标注最终类型**：
   - 算术/移位/位运算：操作数与结果的具体整数类型；
   - 比较：操作数的具体类型（结果为 `bool`）；
   - bool 运算：`bool`；
   - typed AST 的 `rt-int` 携带最终具体类型；
   - reader 归一的 scheme literal 形式 `#%utf8`/`#%string`/`#%bytes`/`#%vector`
     在 rt parse 直接拒绝；raw bytes/data 后续由 rt 库/静态数据声明处理；
     复合类型内的 integer ivar 由统一/收口逻辑递归处理。
5. **LIR 携带类型**：`lir-unop` / `lir-binop` 的 `type` 字段来自上述标注；
   emit 按类型选择指令并做窄整数结果规范化：
   - 有符号 `s8/s16/s32/s64`：`div/rem/slt` 及有符号比较；
   - 无符号 `b8/b16/b32/b64`：`divu/remu/sltu` 及无符号比较；
   - 窄整数算术/位/移位/neg/bnot 结果按目标宽度回绕（sign/zero extend），
     移位计数按目标宽度低位掩码；
   - `=`/`!=` 与位运算不区分符号；`shr` 为逻辑右移，`sar` 为算术右移。
6. 类型规则未来扩展（内存/聚合读写、显式 cast）必须保持“显式对应”，不在
   check 或 lowering 中插入隐式 cast；跨类型操作引入显式 primitive；对 scheme
   的 raw 接口由 `rt-interface` 描述，不引入 scheme 转换/GC 规则。

> 后端实现约定见 `design/rt-backend.md`：所有指令（含 asm）由
> `compiler/backend/rt/analyzer.rkt` 统一给出 use/def/effects/clobbers；
> liveness 只追踪 vreg，帧槽/全局/内存仅作为 effect/barrier。

## 4. 初始化与名字可见性

- 模块按 provider-first 拓扑初始化；同一模块内全局初始化按定义顺序执行。
- 名称解析/类型检查先看到同一模块/程序的完整名字环境，因此允许前向引用；
  初始化是顺序的：运行期读尚未初始化的运行期全局会读到当前存储值
  （零初始化全局为 0）。两者互不矛盾，也不做 letrec 重排。
- `check.rkt` 的全局环境注释应保持“名称可前向引用、初始化顺序执行”，避免
  误读为 letrec 语义。

## 5. 后续扩展设计

按 `design/module-syntax.md §7.2` 扩展时建议保持以下分层：

- **类型/表示**：窄整数、`bool`、`addr`/`(ptr τ)`、`lambda-ptr`、
  `struct/array` 是当前 raw 类型面；`val/char/string/bytes/vector` 已从 rt
  核心删除，字符串/字节等由 rt 库以 raw 内存实现；
- **内存指令**：新增 typed load/store（含宽度/符号/对齐）LIR 指令，emit 不
  从表达式形状猜测；静态 data/rodata 物化与聚合内存操作留待 RW-2；
- **间接调用**：`lambda-ptr` 类型 + raw entry/code-desc 校验；
- **inline asm**：表达式级 core instruction，固定寄存器使用受 ABI 约束；
- **runtime helper / rt-interface**：用 rt 子集实现 helper；rt 编译器为导出
  函数/全局/模块 init 生成通用 raw `rt-interface`（签名、参数槽、frame、
  section、依赖，见 `design/rt-interface.md`）；scheme 编译器消费该接口并
  自行生成转换/GC/生命周期 wrapper；
- **GC/continuation**：完全属于 scheme 编译器/运行时设计，rt 帧 raw/no-scan，
  rt 编译器不生成 GC/safepoint/live-map，也不含 boundary manifest。

## 6. 测试约定

- `tests/lang/rt-frontend-test.rkt`：不依赖 QEMU，覆盖类型拒绝/类型标注、
  raw/typed AST 分离、局部 local-id/遮蔽、模块作用域唯一 id、require/provide 投影、
  前向名称解析与重复定义诊断；
- `tests/backend/rt-slice-test.rkt`：QEMU 覆盖算术/控制流/尾调用/分段栈/全局
  初始化，以及 `b64` 无符号运算、模块隔离与投影后的实际运行结果。
