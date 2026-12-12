# compiler/

按 `design/stable/14-engineering.md` 组织的 RISC-V 编译器；架构主干见
`design/stable/00-overview.md`，功能域与 `scheme` 接入设计见
`design/stable/15-architecture-map.md`。旧设计文档归档在 `history-log/`。

```text
text -> frontend (reader / expander / modules) -> program-expansion
     -> lang/rt (declare / binders / parse / typecheck / optimize / flow)
     -> lang/rt/lower -> core (BIR / frame)
     -> asm-region/prepare -> asm-region/events -> liveness
     -> asm-region/allocate (统一分配；regalloc 提供通用节点/着色)
     -> asm-region/lower (materialize -> machine-module)
     -> backend (section / measure / link / emit / image / source map)
     -> flat image
```

`layout/` 是支持边界，`driver/` 是组合根。边界外只 require 目标边界的 `api.rkt`。

## 目录

| 目录 | 职责 |
|---|---|
| `common/` | syntax/scope/hname/key/source/module-form、hash、图容器、寄存器分区常量 |
| `frontend/` | reader、phase-0/1 展开、模块 interface/require/provide/protocol、expand-program |
| `types/` | 前端 `type`、`check-core`、`label-chain`、`module-symbol`、IntVar |
| `typecheck/` | 与语言无关的 unify/join/ivar/literal 引擎 |
| `core/` | BIR、machine IR（slot-allocation / machine-code）、frame/slot、BIR CFG、verify |
| `liveness/` | machine view、use/def/clobber、CFG liveness、live interval、region liveness |
| `regalloc/` | 通用 alloc-node、图着色、slot home、local/clobber spill |
| `backend/` | section/measure、emit、image、source-map、effects |
| `lang/rt/` | rt consumer：declare/binders/parse/typecheck/optimize/flow/lower |
| `lang/asm/` | asm module consumer |
| `layout/` | region/section/symbol、mexpr、link、layout datum |
| `asm-region/` | asm region 校验、统一分配编排、spill plan、lower |
| `driver/` | compile-program、analyze-program、compile-image、CLI |
| `tests/` | 统一测试入口与 manifest |

## 跑

```sh
racket compiler/tests/run.rkt -j 4
racket compiler/tests/run.rkt --list
racket compiler/driver/cli.rkt -o /tmp/app.bin \
  examples/rt/app.rt examples/rt/lib.rt examples/rt/uart-map.rt
```

## 规则

1. `common` 不 require 其他边界；`core` 不 require liveness/regalloc/backend。
2. 跨边界只 require 目标边界的 `api.rkt`；`api.rkt` 不 re-export 其他边界的 api。
3. `instr-homes` 以指令对象 `eq?` 为 key；任何替换指令对象的 pass 必须同步复制。
4. 语言 binder 由语言声明阶段建立，不由通用展开器建立。
5. 跨层只传纯数据或“记录 + s-expression 形式”，不传闭包/AST/编译期对象。
6. 前端所有绑定敏感名字使用 `hname`；只有最终链接 label、外部导出名和诊断显示保留 symbol 文本。
