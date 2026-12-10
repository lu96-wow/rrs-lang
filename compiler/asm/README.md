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


## 与 layout 的关系

asm module 产生的 text section 和 label 是 layout 的正式输入：

- section 进入 `measure-sections`，有真实大小；
- module path 进入 layout 默认 placement 顺序；
- 可以在 layout 里显式 `(place <asm-path> text <region>)`；
- label chain 可以通过 `(entry …)` 成为镜像入口；
- 入口地址在最终 link 表里解析，不是 text 基址。
