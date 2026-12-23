# rt raw ABI（RV64）

> 状态：与 `compiler/abi/raw.rkt`、`compiler/backend/rt/` 当前实现一致的 rt 侧机器 ABI。
> rt 语言/运行时规范见 `design/rt-world.md`；rt 编译器对 scheme 的接口产物见
> `design/rt-interface.md`；scheme 自己的值/GC/continuation ABI 见
> `design/scheme-abi.md`。

## 0. 定位

rt 是独立 raw 语言。本 ABI 只定义：

- raw 寄存器/帧/分段栈/调用返回骨架；
- raw 参数槽、返回值、后续 sret；
- rt 导出符号和 raw 链接所需机器级约定；
- rt runtime/arena/trap 的底层约定。

不包含：

- scheme tagged value、对象头、GC、live-map、continuation；
- scheme `world-context` / `boundary-state` / `boundary-manifest`；
- scheme 专用寄存器 `ctx` 语义。

scheme 调用 rt 时由 scheme 侧 wrapper 按 `rt-interface` 与本文 ABI 生成调用序列。

## 1. 平台 profile

- 目标：RV64GC + Zicsr/Zifencei，裸机单 hart，QEMU `virt`；
- XLEN=64，little-endian，机器字 8 字节；
- 自然对齐；帧/段起始 16 字节对齐；
- 机器 `sp/ra` 不属于 rt 语言调用 ABI，只在 boot/trap/adapter 中使用。

QEMU `virt` 固定内存图（与当前 `backend/rv64/target.rkt` 一致）：

| 区域 | 起始 | 大小/上限 | 用途 |
|---|---:|---:|---|
| code | `0x80000000` | `0x10000` | rt 代码 |
| rodata | `0x80010000` | `0x10000` | 常量/描述符/元数据 |
| data | `0x80020000` | `0x10000` | 静态初始化全局 |
| bss | `0x80030000` | `0x10000` | 零初始化全局 |
| initial stack | `0x80100000` | `0x10000` | 初始栈段 |
| segment arena | `0x80200000` | `0x80600000` | 分段栈新段 bump arena |

后续 rt arena/平台扩展由 profile 统一登记；codegen 不硬编码新地址。

## 2. 寄存器角色

| 物理寄存器 | 名 | rt 语义 |
|---|---|---|
| `x0` | `zero` | 恒 0 |
| `x10` | `rv` | 单值 raw 返回值 |
| `x23` | `seg` | 当前栈段基址 |
| `x24` | `slim` | 当前段上限 `seg + limit` |
| `x25` | `lim` | rt 分配上限（段/arena） |
| `x26` | `ap` | rt 分配指针（段/arena） |
| `x27` | `sfp` | 当前帧基址 |

- 其余 GPR 为 caller-clobbered scratch；rt 没有 callee-saved scratch；
- 跨调用仍存活的 raw 值由调用者按 liveness 放入自己的 raw 帧槽；
- `x22` 当前不承载 rt 语言语义；rt 函数不依赖它保存世界状态（当前 boot 会将其清零为平台保留值）；
- 需要新固定角色必须修订本文和 `compiler/abi/` 单一来源。

## 3. 帧与调用

### 3.1 帧布局

```text
SFP[0]    返回地址（raw，caller 调用点 PC）
SFP[1]    父帧段内偏移（raw，0 = 本段最老帧）
SFP[2..]  raw 参数槽/局部/spill/caller-save 槽
```

- 帧头 16 字节，帧大小按 16 字节对齐；
- slot `i` 字节偏移 `16 + i*8`；
- rt 帧所有槽都是 raw class；不产生 GC root map；
- 标量参数槽固定为 `0..n-param-1`，槽宽 8 字节；类型语义宽度/对齐由
  `rt-interface` 记录，caller 当前按 8 字节写入参数槽；
- 聚合返回在目标设计中追加 hidden `sret` raw 指针参数；当前 v1 后端只实现
  void/raw 标量返回，接口预留扩展点。

### 3.2 调用与返回

caller 建帧：

```text
1. 按源码顺序求值实参到 caller 临时槽
2. 直接调用取目标 frame-size（间接调用从 raw call descriptor/接口取）
3. 栈检查：sfp + current-frame-size + callee-frame-size <= slim
4. new = sfp + current-frame-size
   new[0] = 返回地址；new[1] = sfp - seg
   参数复制到 new 的参数槽
5. sfp = new；跳到 callee entry
```

返回：

```text
r = mem[sfp+0]；p = mem[sfp+1]
sfp = seg + p
if p == 0 and segment not bottom -> underflow
jr r
```

- 标量/void 返回在 `rv`；
- 无 callee-saved scratch；跨调用 live 值由 caller-save 槽保存/恢复；
- 直接/间接尾调用复用当前帧，参数重叠按安全方向/staging 复制；动态调用
  descriptor 未实现前可 fallback 普通调用。

### 3.3 分段栈

段头 64 字节：

```text
+0 link, +8 owner, +16 limit, +24 used, +32 flags,
+40 ur.ret-addr, +48 ur.parent-sfp, +56 reserved, +64 first frame
```

- 溢出：调用 runtime `rt_stack_overflow` 从 segment arena 分配新段、写 underflow
  记录、在新段首帧建帧；
- 段底返回：跳到 `rt_stack_underflow`，恢复父段 seg/slim/sfp 和返回地址；
- rt 栈段不参与 scheme GC；scheme 若使用 rt 需由 scheme wrapper 管理 rt 栈/
  arena 切换，rt 不感知 scheme context。

## 4. 导出符号与链接

- 函数入口标签：`rt_fn_<binding-id>`；
- 全局标签：`(rt_global <binding-id>)`；
- 模块 init 标签：`rt_fn_<rt_module_init_name>`；
- `%rt-start` 由 rt 启动包装按 provider-first 调用各模块 init 后进入程序 entry；
- 导出函数/全局的 raw ABI、frame-size、参数槽、section 与 init 依赖由
  `rt-interface` 输出；rt 编译器不在 rt 语言里实现 scheme boundary manifest。

## 5. 运行时失败

- 核心算术/内存/索引不自动 trap；
- 显式 fatal：`rt_trap`/boot halt 出口；
- 保留 fatal 码：1 通用显式 trap、5 rt arena 耗尽、6 segment arena 耗尽、
  7 interface/boot 校验错误、8 未实现路径、255 通用 fatal；
- QEMU 测试通过 halt/trap 出口低 8 位观察结果。

## 6. ABI 常量单一来源

- rt raw frame/segment 常量：`compiler/abi/raw.rkt`；
- 机器 profile/寄存器：`compiler/abi/riscv64.rkt`；
- 聚合 facade：`compiler/abi/layout.rkt`（聚合 `abi/raw.rkt` + `abi/scheme.rkt`；
  新代码直接使用 `abi/raw.rkt` 或 `abi/scheme.rkt`）。
