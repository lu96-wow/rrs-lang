# 编译流管理层（flow）

> 状态：已实现 `compiler-rebuild/flow/`；rt 前端与 core 后端已经由其组织。
> 各 pass 仍是独立纯函数，不感知 flow，也不承担流程数据透传。

## 1. 职责

编译流管理层只负责两件事：

1. **管理流数据**：持有一份可打印的 data alist，按 key 存储各阶段产物；
2. **组织流程**：按固定顺序执行各 stage，校验依赖/产出，遇到诊断短路并记录 trace。

它不实现任何语言或后端语义。pass 的签名与内部算法不变；需要某个数据的 stage
只声明并接收该数据切片，不接收整个 flow/context，也不转发自己不需要的数据。

## 2. stage 模型

```scheme
(flow-stage
  (name declare)
  (requires (macro-module imports))
  (produces (declarations))
  (run step-proc))
```

- `requires`：本 stage 需要的 data key 列表，flow 执行前检查存在；
- `produces`：本 stage 产出的 data key 列表，runner 校验输出 alist 与声明完全一致；
- `run`：`(inputs options -> (values outputs diagnostics))`
  - `inputs` 只含 `requires` 中的 key；
  - `options` 是流程配置 alist，不属于阶段产物；
  - `outputs` 是 `((key . value) ...)`；
  - `diagnostics` 单独返回；非空时短路，不接纳该 stage 的输出。

约束：

- 数据 key 是 symbol，同一个 alist 中不重复，按声明顺序保存；不允许重复产出已有 key；
- `flow-data-ref` / `flow-option-ref` / `flow-result-ref` 分别读取 data、options、result；
  `flow-output` 构造单 key 输出 alist；
- `produces '()` 的 stage 合法（例如 verify 只做校验）；
- 缺输入、缺产出、产出多余 key、产出 key 与声明不符都是流程定义错误；
- 所有阶段顺序和产出顺序确定，不依赖 hash 迭代顺序。

## 3. flow 结果

```scheme
(flow-result
  (name rt-frontend)
  (status ok)                 ; ok | failed
  (data ((key value) ...))
  (trace ((stage declare ok) ...)))
```

`run-flow` 返回 `(values flow-result diagnostics)`；诊断不塞进结果数据，和普通 pass
的 `(values output diagnostics)` 约定一致。失败时 `data` 保留失败前的产物，方便定位。

## 4. 当前 flow 定义

### 4.1 rt 前端（`lang/rt/frontend-flow.rkt`）

```text
macro-module imports entry-module
  -> declare      declarations entry-function
  -> parse        raw-module
  -> check        checked-module
  -> optimize     typed-module（常量折叠）
  -> storage      storage-plan
  -> lower        core-module
```

- reader 产出 `entry-module`；
- `declare` 语言核心在入口模块解析第一个函数声明，产出 `entry-function`；
- `lower` 只接收 `entry-function` 数据切片（以及 typed-module/declarations/storage-plan）；
- `image-init?` 作为 options 传入，不沿 pass 链透传。
`frontend.rkt` 保留 `analyze-rt-module` / `compile-rt-module` 兼容门面。

### 4.2 core 后端（`core/backend-flow.rkt`）

单函数 flow：

```text
core-fun
  -> verify
  -> dce          reduced
  -> cfg          cfg
  -> liveness     live-info
  -> weights      weights
  -> interference ra-problem
  -> allocate     allocation
  -> spill        spill-map
  -> spill-plan   spill-plan
  -> materialize  final
```

每个 stage 只接收自己声明的 key；例如 `liveness` 不接收 `weights`，`allocate` 只接收
`ra-problem`。模块 flow 负责函数遍历和 `final-module` / `frame-map` / `asm` 组合。
`pipeline.rkt` 保留 `run-backend` / `run-module-backend` 兼容结果视图。

入口函数信息沿 flow 传递到 lower，用于生成 `#%image-init` 对入口函数的调用；
后续顶层 image/boot 阶段直接使用 `(entry-function-label entry-function)` 作为
用户入口（而不是按名字查找或写死 `main`）。

## 5. 顶层结合与后续接入

- 顶层 driver 在 `compiler/driver.rkt`（CLI: `compiler/main.rkt`），按函数顺序
  组合 reader / expand / `analyze-rt-program`（多模块 value/type import 投影、
  拓扑顺序与 core 合并）/ backend-module / image；诊断只在 driver 边界转异常。
- 后续可以把 reader / macro-expand 也声明为同一个 flow 的 stage，由 flow 统一管理
  依赖文件、入口模块、入口函数、模块表和后端产物；多模块可用模块集合 key 或
  map-stage 组织，pass 仍然只拿自己需要的切片。
- 不再向 pass 传入 flow context，也不再让中间层承担无用的数据透传。
