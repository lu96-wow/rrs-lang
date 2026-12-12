> **范围：legacy backend。** 默认 MIR backend 不使用 `instr-homes`；
> MIR 通过 barrier save/restore + spill 改写维护最终位置。本文保留为旧路径记录。

# spill 之后的 home 状态重建

> 实现记录。对应代码：`compiler/regalloc/slot.rkt`、`compiler/asm-region/allocate.rkt`、
> `compiler/backend/emit.rkt`。测试：`compiler/tests/prologue-test.rkt`。

## 1. 现象

`alloc-zero` 第一次调用正常，第二次调用进入 `alloc-slow` 自旋。

用 gdb 看挂起位置：

```text
pc = alloc-slow
x8 = 0x80017ff8   ; s8(arena-end)，不是 n=16
```

`alloc` 的 `lim - ap >= n` 检查失败。

## 2. 根因

`alloc-zero`：

```scheme
(define-fun alloc-zero ((b64 n)) addr
  (let (((addr p) (alloc n)))
    (memset p (truncate b8 0) n)
    (return p)))
```

`n` 活过 `alloc` 调用，clobber spill 在函数最前面插入：

```text
i-spill n
i-call alloc(n)
i-reload n
...
```

`build-instr-homes` 在插入 spill 之前执行，所以插入的 `i-spill` / `i-reload`
没有 `instr-homes` 条目。

旧 backend 这样找入口 home：

```scheme
(define entry-homes
  (or (hash-ref instr-homes (car is) #f)
      ...))
```

第一条指令正好是插入的 `i-spill`，查不到表，`entry-homes = #f`。
参数 prologue 因此被全部跳过：

```text
没有 ld x8, 24(s11)
```

第一次调用时 `x8` 碰巧是 16；第二次调用时 `x8` 是调用者留下的
`s8(arena-end)`，`n` 变成巨大值，`alloc` 进入慢路径。

这不是活跃性分析或图着色的错误；错误在于 **spill 已经写进 BIR，但 home 表仍是
插入前的旧表**。

## 3. Chez 的参照

Chez 的分配器在 IR 上工作：

```text
变量/临时 -> live range -> 寄存器或帧槽
          -> spill 写进 IR
          -> 指令选择产生 unspillable/precolored
          -> 必要时重试
          -> backend 只读最终 IR
```

最终 IR 自己表达“值在寄存器还是内存”，不存在“全局 home 表 + 每指令 home 表”
作为旁路元数据与 IR 脱节的问题。

我们当前不引入 Chez 的 unspillable/重试；只取它最重要的一条：

> **spill/reload 写进 IR 后，home 状态必须从最终 IR 重建。**

## 4. 实现

新增：

```racket
rebuild-instr-homes : bir-code × regs × old-homes -> instr-homes
```

规则：

| 指令 | 输出 map | 之后 state |
|---|---|---|
| 普通指令 | 沿用 `old-homes` 的位置敏感状态 | 同步为 old-home |
| `i-spill s` | spill 前的 state（s 仍有 home） | `s = memory` |
| `i-reload s` | 恢复后的 state（s 为 home） | `s = home` |
| `i-call` / `i-asm` | 调用/asm 前的 state | 所有 home 视为被破坏，直到 reload |
| 每个 block | 第一条非 spill/reload 的 old-home，否则 `regs` | — |

接入点：

```text
assign-code
  -> insert-local-spills
  -> insert-clobber-spills
  -> rebuild-instr-homes
  -> machine-code

asm-region/allocate
  -> insert-local-spills
  -> insert-clobber-spills
  -> rebuild-instr-homes
  -> allocated-code
```

`asm-region/lower` 在替换 `i-asm` 对象时，继续同步最终 `instr-homes`。

backend 的参数 prologue 也做了防御：

```scheme
(or (for/first ([i (in-list instrs)]
                #:unless (or (i-spill? i) (i-reload? i)))
      (hash-ref instr-homes i #f))
    (and term (hash-ref instr-homes term #f))
    (slot-allocation-regs alloc))
```

它不会再因为第一条指令是插入的 spill 而跳过入口 home。

## 5. 不变量

| ID | 不变量 |
|---|---|
| SP1 | 每个最终 BIR 指令（含插入的 `i-spill`/`i-reload`）都在 `instr-homes` 里有条目 |
| SP2 | `i-spill s` 的 map 表示 spill 前状态；`i-reload s` 的 map 表示恢复后状态 |
| SP3 | `i-call`/`i-asm` 之后，被 clobber 的 home 在后续 reload 前不得作为有效 home |
| SP4 | 每个 block 的入口状态来自第一条原始指令的 old-home，或全局 `regs` |
| SP5 | backend 的参数 prologue 不依赖“第一条指令一定是原始指令” |
| SP6 | `asm-region` 与 BIR-only 分配共用同一个 `rebuild-instr-homes` |

## 6. 测试

`compiler/tests/prologue-test.rkt`：

- 编译 `examples/rt/runtime-base.rt`；
- 找到 `alloc-zero`；
- 检查第一条 native 指令是把参数 `n` 从 `s11+24` 装进 home；
- 检查所有插入的 `i-spill`/`i-reload` 都有 `instr-homes` 条目；
- 检查第一条 `i-spill` 的 map 仍能看到 `n` 的 home。

QEMU：

```text
runtime-base: O@1
两次 alloc-zero: ABC@
```

测试总数：26/26。

## 7. 没有做什么

- 没有重跑整条 liveness；
- 没有重做图着色；
- 没有引入 Chez 的 unspillable/precolored 重试；
- 没有改变 BIR 的 spill/reload 形状。

当前只需要“spill 后 home 状态重建”。如果以后出现指令选择强制寄存器、
asm fixed-reg 冲突、scheme safepoint 强制 spill 等情况，再考虑 Chez 式的
`spill -> rewrite -> re-run interval -> recolor` 循环。
