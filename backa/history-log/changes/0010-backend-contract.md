# 0010 · 后端契约与 v1 脚手架

- **状态**：已接受（v1 脚手架，非最终设计）
- **日期**：2026-12-09
- **新增**：`stable/13-backend.md`（E1–E9）
- **修改**：`stable/11-layout.md §4.3`（size provider 的时机措辞）、`README.md`（§2 文档表、§4 管道、§5 E 系列）
- **登记**：`todo/T5-backend.md` 收敛去向

## 动机

`08` 把两个 profile 收敛到 BIR，但 BIR 之后没有任何文档：`08 §6` 明确把指令选择、寄存器分配、`sp`/`sfp` 编码排除在外。同时本机已有 `riscv-compiler`（汇编/编码/布局度量/label 绑定/数据项）与 `riscv-compiler/tools/instruction-effects`（指令读写集），`07 §5.4` 已经把这些 API 当作既定设施。

因此缺的不是"机器层能力"，而是三方之间的**契约**：谁算布局、谁在什么时候度量、地址在哪一步定下来、哪些决定只是脚手架。本文只把这些写成可检查的条款，不重复编码表。

## 决定

### 1. 分工与契约（→ `13 §1–§7`）

- 前端自己布局：帧槽偏移、`frame-size`、块顺序、`falls`、控制转移形式、段归属；`riscv-compiler` 的 `layout` 只度量、`check` 只校验，不改尺寸。
- 固定寄存器角色表是唯一来源（`sfp=s11, ap=s10, lim=s9, slim=s8, seg=s7`）；选择器不碰它们，`asm` 的 `fixed-reg` 按表校验。
- 帧访问只经 `sfp` + `la-frame`（大偏移自动展开），不经 `sp`。
- 绝对地址只有三种形态：`li`、`la-pcrel`、数据项 `(value 8 …)`；无运行期重定位。
- 需要代码内位置的地址一律给 label（调用返回点、capture/resume 点），用 `la-pcrel` 取。
- `capture` 是**内联序列**，不能做成 `call`：它要复制发出 capture 的那一帧本身，再改 `seg`/`slim`/`sfp`；被调帧若在旧段上，返回就回到冻结段了。
- 流水线顺序固定为：**度量 → link → bind-labels → encode**；`bind-labels` 之后尺寸冻结。
- `layout` 是段与地址的唯一真值来源，`layout-spec` 只是投影。

### 2. v1 脚手架（P1–P9）

`13 §8` 的 P1–P9 是**临时取舍**，不是最终设计。每条都有退出条件：

| # | 取舍 | 退出条件 |
|---|---|---|
| P1 | 全用远跳转/分支，不做松弛 | 代码尺寸成为约束，改按 `fits-*` 分级 + `11 §4.5` 可重入 link |
| P2 | 不发射压缩指令 | 与 P1 一起做 |
| P3 | 每个调用点/capture 点一个 label | 若改用"段内偏移 + code-desc"表示返回点（动 **C6**） |
| P4 | flat 镜像，不做 ELF | 需要加载器/GDB/多段权限 |
| P5 | 除零/`INT_MIN/-1` 显式检查 + `rt.trap` | **`rt` 侧已被 `0016` 取代**：改为机器语义、用户自行检查 |
| P6 | 移位量不检查，用机器 6 位掩码 | 语言层要求 `trap` 时 |
| P7 | 帧内标量统一 8 字节读写 | 大帧/小标量成为瓶颈 |
| P8 | scratch 在指令选择内部固定轮转 | 引入 vreg 层或跨块分配 |
| P9 | `alloc` 内联 bump + `rt.alloc` 慢路径 | `T2` 的 GC/分配模型落地后重做 |
| P10 | `call` 结果按 C9 留在 `a0`，紧跟 `mv dst a0` | 给 `call` 加显式结果槽（改 `08 §5`） |

### 3. v1 编码（provisional）

> 字段语义在 `03 §1.3` / `04 §2.2` / `05 §1.2` 已定；下面是**字节编码**，属 v1 临时决定。
> 正式化后应升格进 `03`/`05` 的"编码"小节，并删除本条。

**立即数（tag 低 3 位，`02 §1`）**

| 值 | 编码 | 说明 |
|---|---|---|
| fixnum | `(n << 3) \| 1` | 61 位有符号 |
| char | `(code << 3) \| 2` | |
| `#f` | `3` | |
| `#t` | `11` | |
| `'()` | `19` | |
| `eof` | `27` | |
| `undefined` | `35` | value 区 prologue 填充值（**M5**） |
| `unspecified` | `43` | |
| 外来指针 | `addr \| 4` | 8 字节对齐、非 0（**M13**） |

`000` 留给堆指针；`101–111` 仍是非法。

**描述符（`13 §6.3`）**

- `code-desc` = 48 B：`entry, frame-size, layout-ptr, n-param, flags, name`。
- `layout` = `80 + 8·n-param`：`size, align, ptr-base, ptr-n, raw-base, raw-n, val-base, val-n, n-param, flags`，随后 `param-slot[i]`。
  - 所有 `*-base` 都是相对 `sfp` 的字节偏移；`align = 8`；`param-slot[i]` 是相对 `sfp` 的字节偏移（含 24 字节帧头）。
  - `flags`：bit0 `has-box`、bit1 `all-value-init`（`03 §1.3`）。
- `type-desc` = 32 B：`kind, ptr-off, n-ptr, name`。
  - `kind` = 内置类型码 `1–12`；用户 record 记 `12`（语义同 record）。表按类型码排序，基址是符号 `d.types`（**M18**）。

**trap code**

| code | 含义 |
|---|---|
| 0 | 整数除零 / `rem` 零（`rt` 不再由编译器产生；`scheme` 保留） |
| 1 | 整数溢出（scheme fixnum） |
| 2 | 非法 tag / 堆损坏 |
| 3 | arity 不匹配 |
| 4 | 类型错误（非 pair / 越界等） |
| 5 | 段/栈错误 |
| 6 | OOM |
| 7 | 显式 `(trap n)` 的用户码（n ≥ 7 原样透传） |

`rt.trap(code : s64) → never`：普通调用（`04 §3`/**C8**），`code` 经参数槽传递；截断到最近 prompt（**C11**）；是否转成 `raise` 属 `T1 B2`，v1 策略 = 无 prompt 则 `rt.exit`。

**常量池驻留顺序**

同一 datum 只驻留一次，地址 = 首次出现处。出现序 = 模块拓扑序 × 源码序 × 表达式内左到右。目的是让 **S10/L3** 可满足。

## 受影响的不变量

| ID | 影响 |
|---|---|
| **E1–E9** | 新增（`13 §9`、`README §5`） |
| **R2** | 变得可检查：`la-pcrel` 覆盖段内引用，`(at …)` 区外只用 `li` |
| **C10** | `resume-addr` 由点 label 承担，与 `code-desc.entry + offset` 等价 |
| **M5/M6/M17** | 不变；描述符编码只是把它们落到字节 |
| **S10/L3** | 由 §3 的驻留顺序与 `13 E2` 保证 |
| **11 §4.3** | 措辞修正：`text` 大小在"指令选择之后、编码之前"可知 |

## 未解决（本记录不改，另行处理）

- **`04 §7.2` 与 C7 冲突**：capture 复制帧后只把 `SFP[2]` 置 0，未把 `SFP[0]` 改成 `underflow_entry`。`13 §5` 按 **C7** 实现（否则从该帧返回会跳回旧段而 `seg`/`slim` 未恢复），`04 §7.2` 待补一句。
- **R16 与 `07 §2.1` 范围冲突**：溢出 trap 只应约束 scheme fixnum，`rt` 标量是回绕。
- **`asm` 的 `(b64 x)`** 与 `07 §3.1`"表达式位置的 `(τ x)` 是普通调用"冲突，需要显式例外。
- **尾调用"目标 ≤ 源"** 只是断言，没有槽分配规则保证；否则升序 `memmove` 会破坏源槽。
