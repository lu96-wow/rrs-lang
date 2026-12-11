# 0030 · rt profile 边界：不是 scheme 的简化前端

- **状态**：已实现（第一批清理）
- **日期**：2026-12-11
- **关联**：`07`、`08`、`03`、`04`、`0011`、`0016`

## 0. 一句话

`rt` 是**强类型底层语言**，不是 `scheme` 的简化前端。`rt` 的 ABI 是 `scheme` ABI
删去闭包/延续/高阶值实现后的共同底座；编译器不为 `rt` 插入 GC、safepoint、根映射或
语言级 `trap`。`rt` 的用途是写分配器、GC、段/栈管理和 syscall stub。

## 1. rt 的确定边界

| 项 | rt |
|---|---|
| 类型 | 强类型；`val` 是 tagged word，但编译器不解释其 GC 语义 |
| 内存 | 栈、`addr`/`ptr`、标量、layout struct；无隐式分配 |
| 高阶 | 无闭包、无捕获、无延续、无 prompt |
| 控制 | `if`/`when`/`while`/`return`；函数可返回 `never` |
| trap | **没有语言级 trap 特殊形式**；需要时调用 runtime 库函数/`asm` |
| GC | **编译器不参与**：不生成 safepoint、不生成 root map、不扫描帧 |
| ABI | 与 scheme 共享：帧头、`layout` 描述符、`code-desc`、caller 建帧、栈传参、`SFP` 返回、分段栈、`lambda-ptr`（纯代码） |

`val` 槽仍按 `layout` 的 value 区描述；这是为了**运行时库自己实现的 GC** 能读取
scheme 帧。`rt` 编译器本身不读取 `SFP[1]` 去扫描任何东西。

## 2. 本次代码清理

- 删除 `trap-expr` / `f-trap` / `i-trap`：`rt` 源码没有 `(trap ...)` 特殊形式；
  `never` 函数尾位置落空时，lower 生成一个不可达自旋块，保持 CFG 完整，而不是
  调用 `rt.trap`。
- 删除 `i-alloc`：rt lower 从不生成它；分配器是 `runtime/alloc/` 的 `asm` 代码
  （由 `0011` 已决定）。
- 删除重复的 `value-type`；只保留 `val-type`。
- `never` 仍是类型；它表示“不返回”，由用户写 `while #t` 或调用 runtime 的
  `exit`/`underflow` 等函数实现，不要求编译器提供 trap 指令。
- `asm` 的 `:trap` effect 保留：它描述 `ecall`/`ebreak` 的机器效果，不是语言 trap。

## 3. 同时修正的底层 bug

- `layout-ref` 的 `addr/end/size/align` kind 在 lower 中丢失；现在编码为
  `(layout symbol kind)`，backend 按 kind 取值。`layout-end` 进入 parse。
- `layout` 常量发射使用固定 40B 宽度，measure 与 encode 的 code size 不再随地址值变化。
- 模块级 `define-var` 的 init 支持 `layout-ref`（地址/大小/对齐/结束）。
- struct type label 带真实模块路径，例如 `(lib Point)`，避免不同模块同名 struct 合并。

## 4. 不变量

**R17** `rt` 编译器不生成 GC/safepoint/root map，也不生成语言级 trap；`rt` 只共享
scheme 的帧/调用 ABI。`rt` 运行时库可以自行实现 GC，并通过 `layout` 描述符读取
scheme 帧。

## 5. 后续

- `08` 的 BIR 表、`03` 的 safepoint 章节仍描述 scheme 侧；后续应标注
  “scheme only / rt runtime library only”，不进入 rt compiler 路径。
- `rt` 的模块级非字面量 init 仍只支持常量/layout-ref/`lambda-ptr`；
  完整 `rt.__init` 需要 boot 调用协议，留给后续。
