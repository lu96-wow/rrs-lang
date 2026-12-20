# 0018 · 自然宽度帧布局

- **状态**：已实现（自然宽度存储 + 所有 raw 标量进入 RA）
- **日期**：2026-12-10
- **修改**：`common/frame.rkt`、`common/type.rkt`（语义确认）、`bir/slot-regs.rkt`、
  `backend/emit.rkt`、`bir/lower-rt.rkt`（`truncate`）

## 决定

`bir-code` 增加 `ret` 字段，BIR verifier 可以检查 `i-ret` / `i-call` 的结果类型；BIR 的
slot/call/global/ret 都有类型来源。

帧槽不再把所有 raw 标量固定成 8 字节，而是**按类型的真实 size/align 布局**：

```text
raw 区   = scalar/ptr/lambda-ptr/bool/aggregate，各自按 type-align/size 依次放置
value 区 = 8 字节 tagged word（val），在 raw 区之后
frame-size 按 16 对齐
```

BIR 层的值仍然是 64 位规范值。边界由 backend 的两个入口负责：

```text
slot-load  = 按 slot.type 从存储加载，并扩展到 64 位
slot-store = 按 slot.type 截断到存储宽度；home 寄存器保持 canonical
```

因此 slot 必须携带 `type`，不能只靠 `size` 猜宽度/符号性。

## 分层

| 层 | 责任 |
|---|---|
| `common/type.rkt` | 类型的 `size`/`align`/`kind`/signedness；存储宽度的唯一真相 |
| `common/frame.rkt` | slot 携带 type；按自然宽度布局；frame-align/frame-size |
| `bir/lower-rt.rkt` | 创建 slot；不再用 8B 假设推 `truncate` |
| `bir/verify.rkt` | lower 后校验 BIR 的类型/宽度自洽 |
| `bir/slot-regs.rkt` | 所有 raw 标量进 RA；home 保存 canonical 值 |
| `backend/emit.rkt` | 类型感知 load/store、调用参数、global、asm、data/bss |
| `vasm/` | 只负责 asm 直线块；边界 load/store 走 backend helper |

## 类型/宽度

| 类型 | storage | load | store |
|---|---:|---|---|
| `b8`/`s8` | 1 | `lbu`/`lb` | `sb` |
| `b16`/`s16` | 2 | `lhu`/`lh` | `sh` |
| `b32`/`s32` | 4 | `lwu`/`lw` | `sw` |
| `b64`/`s64`/`ptr`/`lambda-ptr`/`val` | 8 | `ld` | `sd` |
| `bool` | 1 | `lbu` + `andi 1` | `sb` |
| `struct`/`array` | 自然 size | 不允许整体 load | 不允许整体 store |

`i-norm` 仍保留，但不再承担“8B 槽截断”的职责；它用于显式宽度规范化/转换。
`truncate` 直接按目标宽度 `i-norm`，不能先 `shl` 再写入窄槽。

## 调用与全局

- 静态调用：callee `bir-code-params` 的 slot 类型决定目标参数宽度。
- 间接调用/间接尾调用：target slot 的 `lambda-ptr` 签名决定参数宽度；目标 layout 只提供 `param-slot[i]` 偏移。
- 全局 data/bss 按 `bir-global.type` 的 align/size 放置；`(value w init)` 的 `w` 来自类型宽度。
- `i-global-get/set` 由 backend 的 `label -> type` 表驱动，按类型 load/store。
- `layout-bind` pinned 全局继续走 `i-load/i-store`，宽度由类型给出。

## RA

所有 raw 标量/ptr/lambda-ptr/bool 槽都进入 BIR 槽 RA。
home 寄存器保存该类型的 64 位 canonical 值：

- `slot-load` 从 home 读：直接使用；
- `slot-store` 到 home：按类型截断/规范化；
- `i-spill`/`i-reload`：按 slot 类型访问内存；
- asm 只有 `out`/`inout` 可以和 home coalesce；`in` 只读，必须单独占寄存器，避免 asm 写坏 home。

聚合和 `val` 不参与 raw 槽 RA。

## BIR 校验

`bir/verify.rkt` 在 lower 之后、RA 之前运行，检查：

- `slot` / `global` / `call` / `call-ptr` / `ret` 的类型；
- `i-mov` 的存储宽度；
- `i-binop` 的算术/指针/位运算/移位宽度组合；
- `i-cmp` 操作数类型和 bool 结果；
- `i-load/i-store` 的目标类型、地址 ptr、偏移 b64；
- asm bind 的 rt 变量类型。

它不重新推断类型：所有信息都来自 `slot.type`、`bir-code.ret`、`bir-global.type` 和
`lambda-ptr` 签名。

## 确定性

- `slot-regs` 的着色顺序按 `slot-off:name` 排序，不依赖 hash 遍历；
- call spill/reload 列表也按 slot 顺序排序；
- 同一源码重复编译必须产生相同镜像。

## 退出条件

- 如果后续引入 SSA/vreg，可把 `slot-load/store` 的宽度信息移到 vreg 类型，但存储布局仍按本文件的自然宽度；
- `val` 若要进入寄存器，需要先实现 safepoint 的栈映射（当前 `val` 留在 value 区）。
