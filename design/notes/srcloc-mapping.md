# source provenance：从 syntax 到 native

> 当前实现说明。`source` 是普通不可变值，随节点走；输出直接使用
> s-expression，不引入第二套编码。

## 1. 数据

```racket
(struct source (loc origin parent) #:transparent)
```

| origin | loc | parent | 含义 |
|---|---|---|---|
| `direct` | `srcloc` | 可 `#f` | 直接对应一个语法节点 |
| `derived` | `#f` | 非 `#f` | 由某个表达式展开/搬运/合流 |
| `synthetic` | `#f` | 可 `#f` | 编译器生成（prologue/label/spill 等） |

`#f` 是合法的 none。`derived`/`synthetic` 不伪造真实 `srcloc`。

辅助函数：

```racket
(direct-source loc [parent])
(derived-source parent)
(synthetic-source [parent])
(source-resolve-loc s)   ; 沿 parent 找最近的真实 srcloc
(source->datum s)        ; s-expression
(sources->datum sources) ; index table + parent indices
```

## 2. 管道

```text
syntax          stx-srcloc
core-expr       src
flow            src（stmt / term / block）
BIR             src（i-* / block / code）
machine         src（minstr）
emit            src（mark / code-position / native-line）
```

| 层 | 字段/入口 | 规则 |
|---|---|---|
| parse | `asm-expr.src`、`*_src` | `stx-srcloc` → `direct`；无 loc 时从 `current-src` 派生 |
| typecheck | `expr-src` | `struct-copy` 保留；新建节点显式带原节点 source |
| optimize | `expr-src` | 折叠结果继承被折叠表达式 |
| flow | `current-src`、`f-src` | 控制流/合成节点用 `derived` 或 `synthetic` |
| lower | `current-src`、`i-src` | 以 `f-stmt`/`f-term` 为边界；spill/reload 用 `derived` |
| machine | `minstr.src` | 从 BIR 指令复制 |
| emit | mark / `code-position.src` | 每条 BIR 指令及 prologue 的来源 |
| asm | `asm-instr.src`、`native-line.src` | raw 指令逐条来源；native 继承 raw |

## 3. asm

```racket
(struct asm-instr (datum src) #:transparent)
```

- parse 为每条 raw 指令保留 `src`；
- flow / BIR / vasm / asm-region 原样携带；
- 一条 raw 指令展开为多条 native 时，每条 native 继承该 raw 的 `src`；
- emitter 生成的 region 边界 load/store 继承 `i-asm.src`。

## 4. 输出

所有输出都是 s-expression：

```racket
code-map        ; (code-label, bir-instr) -> code-position
code-positions  ; 有序 code-position
positions-by-source
asm-listing     ; native 指令级 listing
source->datum
sources->datum  ; source index table
```

`code-position`：

```racket
(code-position code instr ordinal address section-offset image-offset src)
```

`native-line`：

```racket
(native-line rel datum src)
```

不存在额外的编码层；需要落盘时直接写这些 s-expression。

## 5. 不变量

| ID | 不变量 |
|---|---|
| SRC1 | `src` 是 `#f` 或 `source` |
| SRC2 | source 是普通不可变值，不依赖全局 table |
| SRC3 | `direct` 的 `loc` 来自 syntax；`derived`/`synthetic` 不伪造 loc |
| SRC4 | core-expr / flow / BIR / machine 节点都有 `src` 字段 |
| SRC5 | 一个源表达式可对应多条指令 |
| SRC6 | typecheck / optimize 不丢 direct source |
| SRC7 | prologue / label / spill / reload 有 synthetic/derived 来源或 `#f` |
| SRC8 | 输出顺序只由 section/指令顺序决定，不依赖 hash 遍历 |
| SRC9 | `code-map` 的旧 key 仍是 `(code-label, BIR instr)` |
| SRC10 | asm raw 指令的 src 可独立于 region src |
| SRC11 | 同一 `f-stmt` 内未显式指定来源的 BIR 指令共享该 stmt 的 source |

## 6. 已知缺口

- `code-positions` / `asm-listing` 目前使用 collect section 顺序，未按 layout 地址排序；
- `code-offset-map` 还没有 `(code-label ordinal)` key；
- prologue 的 `native-line` 还没有进入 `asm-listing`；
- 独立 `asm` module 没有 source mapping；
- parse 还没有读取 `stx-property 'origin`；
- flow 的 `fb.src` 未使用，`emit!`/`terminate!` 没有统一盖章；
- lower 没有统一的 `stamp-instrs`；
- `srcloc-test` 仍会跳过 `src = #f` 的 core 节点，且缺少多模块排序测试。
