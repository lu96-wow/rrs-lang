# backend/ — BIR → native → 镜像

归 `13`。唯一允许 require `riscv-compiler` 的层。

```
collect-sections   BIR + params        -> sections（无地址）
measure-sections   sections            -> (module, kind) -> 字节数
emit-image         sections + image    -> 段字节 + flat 镜像
```

`measure` 与 `emit` 用**同一份** section 内容，所以尺寸不会漂移；地址常量用固定 16B 的
`li`+`nop` 序列，使 `li` 的长度与地址值无关（`13 §8`、`E2/E8`）。

## section

`b-section` = `(key blocks items labels)`；`key = (module-path kind)`，kind ∈
`text | rodata | data | bss`。text section 的第一个 block 头加一个 section label
（`(app text)`），其它 section 的第一项是 `(label …)`；`labels` 用于 `place`。

## 镜像

段 = `image-layout` 的 region：

| region | segment kind |
|---|---|
| `text`（flags 含 `x`） | `code` |
| `rodata` / `data` | `data` |
| `bss` | `hole`（不产字节，QEMU 里是 RAM） |

section 按 `image-layout` 的 section 顺序紧排，`place` 规则把 section 头/所有 label
放进对应 region 的段。`build->flat-image` 把有字节的段按 `start` 拷进一个 buffer。

## 没做

- `place` 的 `(size)/(at)/(align)` 与"一个 section 一个段"（4d）。
- `asm`/vasm、tailcall、类型描述符表、ELF/`.map`。
- boot glue（`_start`、`d.arena`/`d.heap`、首次建帧）仍在 `emit.rkt`；完全交给
  `runtime/` 需要 vasm 的 `fixed-reg`。
