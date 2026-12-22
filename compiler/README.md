# compiler

Racket 宿主 RV64 裸机交叉编译器。内部实现使用 struct / vector / hash，s-exp
只通过 `common/printable.rkt` 作为显式打印/导出能力出现在边界。

## 架构

```text
design/ + compiler/abi/           ABI 与语言/模块规范
        ↓
compiler/common/                  可打印能力、syntax/scope、路径、模块图、诊断
        ↓
compiler/reader/ + frontend/      共享策略 datum reader、rt/scheme 入口、混合 selector
        ↓
compiler/macro/                   scope/hygiene、phase 求值、宏展开、模块协议/图
        ↓
compiler/lang/rt/ + lang/scheme/  rt/scheme frontend（resolved core AST）
        ↓
compiler/backend/rv64/mir.rkt + liveness.rkt  slot MIR / 活跃性 / 分配
        ↓
compiler/backend/rv64/codegen.rkt / scheme-codegen.rkt  RV64 flat image
        ↓
compiler/driver.rkt               rt/scheme source/file → image 驱动
```

完整 rt 世界设计见 `design/rt-world.md`；当前 rt 实现为其中 RW-0 基线。

### 分层说明

- `abi/`
  - `riscv64.rkt`：ISA profile、寄存器表、固定 ABI 角色；
  - `layout.rkt`：tag/对象头/类型/字段/帧/段布局常量。
- `common/`
  - `printable.rkt`：`prop:printable` 能力，`printable->datum` / `printable->string`；
  - `scope-set.rkt`、`syntax.rkt`、`scope.rkt`：struct syntax、scope-set、scope-world、
    binding/hname 与卫生解析；
  - `path.rkt`：`path-value` 模块路径与文件路径边界转换；
  - `module-spec.rkt`：require/provide spec 的 variant struct；
  - `module-graph.rkt`、`topo.rkt`：hash 索引模块图与确定性拓扑排序；
  - `compiler-site.rkt`、`diagnostic.rkt`、`error.rkt`：结构化诊断与异常边界。
- `reader/`
  - `policy.rkt`：显式 rt/scheme reader policy；
  - `datum.rkt`、`syntax.rkt`：共享词法/数据解析，直接构造 struct syntax；
  - `module.rkt`、`loader.rkt`：module 归一化、默认语法模块注入、文件依赖遍历与环检测；
    协议表单路径归一化统一在 `common/module-spec.rkt`；
  - `rt.rkt`、`scheme.rkt`：按语言入口。
- `frontend/reader.rkt`：混合顶层文件/程序 selector。
- `macro/`
  - `model.rkt`、`phase-store.rkt`、`initial-env.rkt`、`context.rkt`；
  - `bindings` / `interface` / `protocol-projection` / `module-expand`；
  - `syntax-plan` / `syntax-rules` / `syntax-case` / `quasiquote` / `phase-eval` / `phase-expand`；
  - `expand-program` / `expand-basic` / `expand` / `graph` / `host-module`。
- `lang/rt/`：`declare.rkt`（模块/绑定 id、require/provide 投影、签名与入口）、
  `raw-ast.rkt`（raw AST）、`parse.rkt`（expression → raw AST，函数内 dense local-id）、
  `types.rkt`（类型与整数字面量 ivar 统一）、`check.rkt`（raw → immutable typed AST）、
  `frontend.rkt`（facade）。
- `lang/scheme/`：scheme minimal core（macro-module → binding-resolved `sc-program`，
  lambda 提升、自由变量传播、多模块 require/provide 合并）。
- `backend/rv64/mir.rkt`、`liveness.rkt`：rt AST → 显式虚拟 slot MIR，CFG 活跃性
  fixpoint、slot class 与复用分配、call safepoint live slots。
- `backend/rv64/codegen.rkt`：rt MIR + 分配结果 → RV64 flat image。
- `backend/rv64/scheme-lower.rkt`、`scheme-codegen.rkt`：scheme core → MIR →
  value-slot closure/global bump-allocation 镜像（无 GC 基线）。
- `driver.rkt`：rt/scheme 垂直切片驱动（`compile-rt-*` / `compile-scheme-*`）。
- `tests/`：测试 runner、ABI 常量测试、rt/scheme QEMU 垂直切片测试、rt 前端类型/模块测试、宏前端与 scope 测试。

## 测试

```sh
racket compiler/tests/run.rkt
racket compiler/tests/run.rkt --list
```

## 当前范围

- 已打通：rt 模块 source/file → reader → 宏展开（含默认语法模块）→ 模块作用域绑定解析 →
  类型检查（无隐式转换、prim 类型标注）→ typed MIR/slot 分配 → RV64 image → QEMU 验证。
- scheme 已打通最小核心纵向切片：宏展开 → resolved core → MIR →
  fixnum/immediate/if/lambda/closure/pair/global/多模块 → bump 分配 → QEMU 验证；
  常量池/其余核心值/GC/continuation 仍待推进。
- 后续按 `design/abi.md` 推进：TCO、分段栈溢出、GC、完整定界延续、scheme↔rt
  边界与多模块链接。
