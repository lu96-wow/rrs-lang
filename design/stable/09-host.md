# 09 · 宿主、链接、镜像与 boot

> 回答“程序如何进入运行时”：镜像区域、静态 boot 数据、`bind-rt-entry`、首帧、arena/heap。
> 布局语法与地址计算见 `11`；多实例模型见 `10`；未定项见 `T3`。

---

## 1. 镜像

```
[text]    code 块
[rodata]  code-desc、layout 描述符、常量池、只读表
[data]    有初值的模块全局槽、静态 boot 数据（arena/heap/首帧）
[bss]     零初始化的模块全局槽、静态缓冲
```

- 每个运行期 module 独立拥有 `text`/`rodata`/`data`/`bss` section；这些 section 由 layout 的 `place` 落到 region（`11`）。
- 所有地址在 link 时确定；没有运行期重定位（**R2**、**E5**）。
- 段不在镜像里静态分配；启动时由静态 boot 数据给出首个段。后续段由 `04 §6` 的段分配路径产生。

---

## 2. 入口

入口由两部分共同确定：

1. **layout 声明镜像入口**：

   ```scheme
   (entry (rt.boot start))
   ```

   它是 label chain，指出第一条要执行的指令。

2. **运行期 module 声明 rt 入口**：

   ```scheme
   (bind-rt-entry boot)
   ```

   - 是编译期标记，不是运行期代码；可以由宏生成（可被 `begin`/`override` 展开到顶层），全程序恰好一个，重复即错误。driver 在展开完成后据此链接本文件。
   - 目标必须是当前 module 的零参数 `define-fun`；
   - 为 boot asm 提供程序级别名 `rt-entry`。

`runtime/rt/boot.asm` 是 runtime 固定源文件列表的一员，始终参与编译；`bind-rt-entry` 只提供程序级别名 `rt-entry`。boot asm 只建立固定寄存器，不做帧分配：

```scheme
(module rt.boot asm
  (label start)
  (la   s7  (layout-label arena))
  (addi s11 s7 64)
  (la   s8  (layout-label arena-end))
  (la   s10 (layout-label heap))
  (la   s9  (layout-label heap-end))
  (j rt-entry))
```

- `(layout-label <name>)` 是 asm 对编译器生成的 boot data 标签的引用；内部
  label chain（`d.*`）只在编译器里定义，不出现在 asm 源码中。
- `s7 = seg = d arena`
- `s11 = sfp = d arena + 64`（首帧）
- `s8 = slim = d arena-end`
- `s10 = ap = d heap`
- `s9 = lim = d heap-end`
- 最后跳到 `bind-rt-entry` 指定的函数。

启动路径只有 boot asm 与 rt entry；运行时库函数（如 `exit`、`underflow`）是普通 rt 函数，不是 boot 阶段。

---

## 3. 静态 boot 数据

boot data 是 `(d boot)` 的 `data` section，由后端生成（`d.*` 是编译器内部
标签；asm 源码只通过 `(layout-label <name>)` 引用，不直接写 `d`）：

```text
(d arena)
  seg+0   link          = 0
  seg+8   owner         = 0
  seg+16  limit         = arena-size
  seg+24  used          = entry-frame-size
  seg+32  flags         = 1（bit0 = bottom）
  seg+40  ur.ret-addr   = 0
  seg+48  ur.parent-sfp = 0
  seg+56  reserved      = 0

(d arena + 64)          第一个帧
  SFP[0] = rt.underflow
  SFP[1] = <bind-rt-entry 的 layout>
  SFP[2] = 0
  ...                   entry 函数的槽位，零填充

(d arena + 64 + entry-frame-size)
  ...                   arena 剩余空间，零填充
(d arena-end)

(d heap)
  ...                   heap-size 字节，零填充
(d heap-end)
```

- `d arena` 必须容纳 `64 + entry-frame-size`，否则编译错误。
- 首帧属于 `bind-rt-entry` 函数；因为入口必须零参数，首帧没有实参。
- 首帧的 `SFP[0] = rt.underflow` 表示最老帧返回时进入段下溢路径（`04 §6.4`）；`SFP[2] = 0` 是段内最老帧哨兵（**C7**）。
- `d arena` / `d heap` 的容量由镜像参数决定；当前实现使用静态容量，段/堆增长策略见 `T2`。

---

## 4. 运行时状态

| 符号 | 内容 |
|---|---|
| `d arena` | 首个段的基址 |
| `d arena-end` | 首个段上限 |
| `d heap` | 堆起始 |
| `d heap-end` | 堆上限 |
| `d prompt-stack` | scheme prompt 链根（目标设计，见 `04 §7.4`） |

模块全局槽不集中在一个 `d.globals` 数组里：每个 module 拥有自己的 `data`/`bss` section，槽的键是 module symbol（`12 §3`）。`d.*` / `rt.*` 是运行时内部固定符号，不属于用户模块命名空间。

---

## 5. 初始化顺序

启动路径只包含：

```text
rt.boot.start
  -> 设置 s7/s8/s9/s10/s11
  -> j rt-entry
```

- 模块级 `define-var` 的初值若是字面量或 `lambda-ptr`，直接进入该 module 的 `data` section，不需要运行期初始化代码。
- 非字面量模块初值、模块 `__init` 的拓扑序、`rt.exit` 的退出路径属于未定项，见 `T1 §3` / `T3 §3`。
- `provide` / `require` / `layout-bind` 没有运行期初始化。
