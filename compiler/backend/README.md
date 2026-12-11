# backend/ — BIR → native → 镜像

归 `13`。唯一允许 require `riscv-compiler` 的层。

```
collect-sections   BIR + params        -> sections（无地址）
measure-sections   sections            -> (module, kind) -> 字节数
build-program      sections + image    -> build（ordered sections / layout-spec / compile）
emit-image         build               -> 段字节 + flat 镜像
```

`emit-image` / `emit-program` 共用 `build-program`。`ordered-sections` 双向校验
`layout` 与 `collect-sections` 的 section 集合：既不允许 image 放了没有内容的
section，也不允许 collected section 没被 image 放置（**E7**）。

`measure` 与 `emit` 用**同一份** section 内容，所以尺寸不会漂移；地址常量用固定 16B 的
`li`+`nop` 序列，使 `li` 的长度与地址值无关（`13 §8`、`E2/E8`）。

## section

`b-section` = `(key blocks items labels marks)`；`key = (module-path kind)`，
kind ∈ `text | rodata | data | bss`。text section 的第一个 block 的 label 列表加一个
section label（`(app text)`），其它 section 的第一项是 `(label …)`；`labels` 用于
`place`，`marks` 用于指令来源和地址映射。

## 镜像

段 = `layout` 的 region：

| region | segment kind |
|---|---|
| `text`（flags 含 `x`） | `code` |
| `rodata` / `data` | `data` |
| `bss` | `hole`（不产字节，QEMU 里是 RAM） |

section 按 `layout` 的 section 顺序紧排，`place` 规则把 section 头/所有 label
放进对应 region 的段。`build->flat-image` 把有字节的段按 `start` 拷进一个 buffer。

## 已实现

- BIR → RV64、固定寄存器、大偏移展开、块切分、code-desc / layout、flat 镜像；
- 调用 / 返回 / `i-tailcall`；
- 帧槽/全局槽按类型真实宽度布局；`slot-load/store` 类型感知（load 扩展、store 截断）；
- BIR 槽 home 寄存器：`slot-load/store` 按当前指令使用 `bir-code.instr-homes`，
  缺失时回退到 `bir-code.regs`；局部 spill 的 interval 走帧槽；
- `i-spill` / `i-reload`：强制帧槽保存/恢复（局部 interval 边界与 call/asm clobber）；
- 参数 prologue 只在 entry 处 home 仍生效时装入；
- data/bss 按 `bir-global.type` 的 align/size 编码，`i-global-get/set` 按类型访问；
- asm：`emit-asm-lines` 发射已分配的 native 指令，in/out/inout 边界 load/store
  在同一 home 寄存器时省略；每条 raw 指令的 srcloc 进入 mark 的逐行 source；
- `effects.rkt`：vasm 表面指令 → native + 寄存器读写集合 + 实际效果标签（`memory`/`csr`/`trap`）；
- `collect-sections` 按 module 一次分组，section 头插入与 data section 构造共用辅助函数；
- `b-section.marks` 记录 `(code-label, bir-instr, ordinal, code-relative-offset, src, lines)`，
  `lines` 是 `native-line(rel, datum, src)` 的逐条 native 来源；
- `code-offset-map` 把 mark 解析为绝对地址 / section offset / flat image offset / 可选 srcloc，并进入 `image-result.code-map`；
- `code-positions` / `asm-listing` 提供 s-expression 形式的位置和 native 行列表；
- `build-program` 统一 `emit-image` / `emit-program` 的编排，ordered sections 只算一次。

## 没做

- `place` 的 `(size)/(at)/(align)` 与“一个 section 一个段”；
- 类型描述符表、ELF / 调试 listing；
- 压缩指令、分支松弛；
- boot 只由 layout entry + `bind-rt-entry` + 静态 data 决定；不再生成 `_start`
  完全交给 `runtime/` 需要 `rt.init` / `__init` / boot 库。
