# asm 模块

`asm` 是扁平代码模块，不是 rt 函数：

- 没有 prologue、参数、局部槽、`return`；
- 不产生 code-desc、不定义 data；
- 只产生一个 text section；
- 入口是 label，可以跳到本模块 label 或 `require` 进来的 label。

表面语法：

```scheme
(module boot asm
  (require rt)
  (provide start)

  (label start)
  (la    s7 arena)
  (addi  s11 s7 64)
  (j     boot))
```

第一版指令：

```text
(la   rd label)
(li   rd imm)
(addi rd rs imm)
(add  rd rs rt)
(j    label)
```

label 规则：

- 本地 label 优先；
- 导入 label 次之；
- `(a b c)` 是显式 label chain。


通用入口 `runtime/rt/boot.asm` 由 driver 在出现 `(bind-rt-entry …)` 时自动链接：

```scheme
(module rt.boot asm
  (label start)
  (la s7 (d arena))
  ...
  (j rt-entry))
```

`rt-entry` 是编译器注入的别名，指向全程序唯一的 `bind-rt-entry`。
