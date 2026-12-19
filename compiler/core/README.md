# rt 后端主干流（core）

所有阶段之间只传递可打印 s-exp 数据；每个 pass 都是纯函数，没有跨运行的隐藏状态。
主干只有一条流水线：

```text
core fun
  │
  ├─ dce.rkt            eliminate-dead-pure        core fun
  ├─ cfg.rkt            build-cfg                  cfg
  ├─ liveness.rkt       liveness                   live-info
  ├─ weights.rkt        compute-weights            weights
  ├─ interference.rkt   interference               ra-problem
  ├─ allocate.rkt       allocate                   allocation
  ├─ spill.rkt          spill-slots                spill-map
  ├─ spill-plan.rkt     build-spill-plan           spill-plan
  ├─ materialize.rkt    materialize-fun            final core fun
  ├─ frame.rkt          frame-module               frame-map
  ├─ emit.rkt           emit-module                asm
  ├─ relax.rkt          relax-code                 relaxed asm + relax-info
  ├─ asm-upstream.rkt   asm-items->program-items   upstream program items
  └─ image.rkt          make-image                 image
```

## 1. 主干函数与数据

| 阶段 | 文件 | 主函数 | 输入 | 输出 |
|---|---|---|---|---|
| 校验 | `verify.rkt` | `verify-core` | core module | diagnostics |
| DCE | `dce.rkt` | `eliminate-dead-pure` | core fun | core fun |
| CFG | `cfg.rkt` | `build-cfg` | core fun | `cfg` |
| 活跃性 | `liveness.rkt` | `liveness` | core fun + `cfg` | `live-info` |
| 权重 | `weights.rkt` | `compute-weights` | core fun + `cfg` + `live-info` | `weights` |
| 干涉图 | `interference.rkt` | `interference` | core fun + `cfg` + `live-info` + `weights` | `ra-problem` |
| 分配 | `allocate.rkt` | `allocate` | `ra-problem` | `allocation` + diagnostics |
| Spill homes | `spill.rkt` | `spill-slots` | core fun + `cfg` + `allocation` + `live-info` + moves | `spill-map` |
| 寄存器段 | `spill-plan.rkt` | `build-spill-plan` | core fun + `cfg` + `live-info` + `allocation` + `spill-map` + `weights` | `spill-plan` |
| 物化 | `materialize.rkt` | `materialize-fun` | 以上 + `spill-plan` | final core fun |
| 帧布局 | `frame.rkt` | `frame-module` | final core module | `frame-map` |
| 发射 | `emit.rkt` | `emit-module` | final core module + `frame-map` | `asm` |
| 松弛 | `relax.rkt` | `relax-code` | asm items | relaxed asm items + `relax-info` |
| 上游转换 | `asm-upstream.rkt` | `asm-items->program-items` | asm items | upstream program items |
| 镜像 | `image.rkt` | `make-image` | `asm` items + data items | `image` |

`backend-flow.rkt` 用编译流管理层声明各 stage 的数据依赖与产出；`pipeline.rkt`
保留兼容结果视图：

```scheme
(run-backend fun)        -> backend-result
(run-module-backend mod) -> module-backend-result
```

后端 flow 的单函数数据 key：

```text
core-fun -> reduced -> cfg -> live-info -> weights -> ra-problem
         -> allocation -> spill-map -> spill-plan -> final
```

`backend-result` 保留每个阶段的数据：

```scheme
(backend-result
  (final ...) (cfg ...) (live ...) (weights ...)
  (ra-problem ...) (allocation ...) (spill-map ...) (spill-plan ...)
  (diagnostics ...))
```

## 2. 支撑数据模块

| 文件 | 职责 |
|---|---|
| `bitset.rkt` | 可打印 bitset：块级活集、冲突/辅助位集 |
| `types.rkt` | rt 类型 s-exp、size/align、raw scalar（含 opaque `val`）分类 |
| `ir.rkt` | core IR 构造器/访问器、operand、terminator |
| `schema.rkt` | 指令操作数角色表、reads/writes、纯操作分类 |
| `registers.rkt` | ABI 角色名、候选寄存器、spill/emitter scratch |
| `asm.rkt` | asm s-exp（label/insn/sym/raw） |
| `emit/memory.rkt` | address / load / store / lea / value operand / byte copy 发射辅助 |
| `emit/ops.rkt` | 算术 / 比较 / 归一化 / const / mov / global 发射辅助 |
| `emit/call.rkt` | call / tailcall / 栈检查 / overflow / return 发射（rt 3 字 / scheme 2 字分支） |
| `boundary.rkt` | scheme↔rt boundary manifest、`boundary-state`/`world-context`/`init-desc` 偏移、`rt-abi-export` 生成/校验 |
| `emit/boundary.rkt` | compiler-managed scheme→rt direct boundary 发射（含 alloc 慢路径复用） |
| `scheme-layout.rkt` | scheme code-desc/case-desc/app-args/closure 二进制偏移常量 |
| `emit/scheme.rkt` | scheme alloc（`boundary-call` 调 rt GC）/ continuation machine ops / trap helper |
| `emit/scheme-app.rkt` | scheme 动态 `app` 与 `app-list`（`apply`）调用发射 |
| `emit/scheme-data.rkt` | scheme frame-layout/live-map/code-desc/case-desc/app-args/code-map/global-roots rodata |
| `scheme-live-map.rkt` | scheme 槽级 liveness 与 per-safepoint/return-point 精确 live-map |
| `scheme-boot.rkt` | 最小 boot（读 `init-desc` 跳 `__init`）+ boot-owned data sections |
| `world.rkt` | printable section / world-artifact 数据形状、校验与文件读写 |
| `linker.rkt` | 确定性 section 表校验、section-aware relaxation 与多段 image 组合 |
| `world-init.rkt` | 编译器生成 `__init` 与 raw `init-desc` 字表 |
| `asm-upstream.rkt` | asm s-exp -> upstream program item 形状与尺寸的唯一转换点 |
| `relax.rkt` | 长跳转/分支松弛：显式 site/form 状态 + 单调升级定点 |
| `asm-analysis.rkt` | inline asm 的 effects/方向/fixed 校验 |
| `riscv-api.rkt` | refs 下 RISC-V 编译器唯一导入点 |
| `boot.rkt` | 固定 boot 段/假调用帧/UART 退出 |
| `api.rkt` | 后端门面，按阶段重导出全部纯数据与函数 |

## 3. 主干数据形状

```scheme
(live-info
  (nvregs n)
  (live-in (bits ...)) (live-out (bits ...))
  (call-live (v ...))
  (barrier-sites ((pos kind (v ...)) ...))  ; kind = call | tailcall | asm
  (dead-pure (pos ...)))

(weights
  (ref   ((v weight) ...))
  (save  ((v weight) ...))
  (moves ((v1 v2 weight) ...)))

(ra-problem
  (nvregs n) (k k) (candidates (...))
  (adj (...)) (fixed (...)) (forbidden (...))
  (forced (...)) (spillable (...)) (unspillable (...))
  (cost (...))
  (moves ((v1 v2 weight) ...)))             ; 唯一 move 表示，显式权重

(allocation
  (colors ((v preg) ...)) (spilled (...)) (forced (...)) (stats ...))

(spill-map
  (slots ((slot id type kind name) ...))
  (homes ((vreg slot-id) ...))
  (remat ((vreg const-operand) ...)))

(spill-plan
  (segments ((v ((start end preg load? store?) ...)) ...))
  (stats ((segments n) (cached-vregs m))))
```

## 4. 主干契约

- **无隐式状态**：阶段之间只通过返回值/alist 传递数据；没有可变全局缓存。
- **显式输入**：`make-live-info`、`make-ra-problem`、`interference`、`spill-slots`、
  `build-spill-plan`、`materialize-fun` 的必需参数都必须显式给出；不存在旧的
  未加权 move/缺省权重兼容路径。
- **单一起点**：主流程只从 `pipeline.rkt` 进入；测试可以直接调用单独 pass
  验证 golden。
- **可打印**：所有中间结果都是 s-exp，可直接 `equal?` golden 或写入调试输出。
- **scratch 分离**：`spill-scratch-registers`、`emitter-scratch-registers` 与
  `allocation-registers` 互不相交。
- **ABI 角色**：`abi-zero/rv/ctx/seg/slim/seg-lim/seg-ap/sfp` 在 `registers.rkt` 集中定义。rt 帧没有 GC `layout`，`SFP[1]` 是 no-scan/reserved 标记（写 0）。
- **runtime helper**：`emit-module` 统一输出 `underflow_entry` / `stack-fault`；
  scheme 模块只额外输出 trap（`scheme-trap`）；alloc slow path 与显式 may-gc
  边界调用均由 rt `scheme.gc/gc-collect-boundary` 经 `boundary-call` 完成
  （`alloc` 携带函数级 raw `alloc-boundary-state` 槽，per-call boundary-state
  保存 live-map/ctx/saved scheme 状态）；
  scheme boot 初始化独立段 arena、双 semispace、192B `world-context` 与 64B
  `scheme-runtime-state`，并装入固定角色 `x22 ctx`。
- **长跳转/分支松弛**：`relax.rkt` 在 image 之前按当前布局距离单调升级：
  `j` -> `jump-auipc-jalr`，`b-type` -> `branch-jal` -> `branch-auipc-jalr`；
  显式长形式的目标与 scratch 作为可打印 asm 数据传给 `asm-upstream.rkt`。
  `relax-code-sections` 按独立 code section 的 align/start 计算跨 section 距离，
  包含 section 间对齐填充。
