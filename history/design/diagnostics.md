# 编译器诊断：统一溯源与输出

> 状态：已实现（`compiler/common/diagnostic.rkt`、`compiler/common/error.rkt`、
> `compiler/lang/rt/errors.rkt`、`compiler/driver.rkt`、`compiler/main.rkt`）。
> 本文规定编译报错的唯一数据形状、异常边界和两种输出级别。

## 1. 目标

所有编译错误都必须回答三件事：

1. **错误类型**（`kind`）：错误属于哪一类稳定类别；
2. **错误来源**（`who`）：具体哪个 pass / checker / stage 报的；
3. **报错位置**（`srcloc`，可选）：用户源码中的位置。

输出分两种级别：

- **默认（default）**：显示错误类型和用户源码位置；
- **增强（debug）**：在默认基础上给出**编译器自身源码中的报错位置**
  （`compiler/.../*.rkt:line:col`），同时附带触发诊断的来源与数据用于调试。

分类和溯源只依赖结构化字段，**不解析异常消息或错误文本**；字符串匹配只用于
测试断言。

## 2. 诊断数据

```scheme
(diagnostic kind who msg srcloc form site)
```

- `kind`：稳定错误类别 symbol；
- `who`：具体来源 symbol（如 `rt-parse`、`rt-check`、`core-verify`、`allocate`）；
- `msg`：给人看的错误细节；
- `srcloc`：`#f` 或 `(srcloc source start end)`（用户源码位置）；
- `form`：可打印 datum（不放 syntax object）；
- `site`：`#f` 或 `(site file line column position span)`（编译器自身源码位置，
  在诊断创建处由宏在展开期通过 `syntax-srcloc` 捕获，不解析任何文本）。

构造器：

```scheme
(make-diagnostic who msg form #:srcloc loc #:kind kind)
```

`make-diagnostic` 是宏：展开时捕获调用点的编译器源码位置写入 `site`；
`kind` 省略时由 `who` 经**显式符号表**映射（`infer-error-kind`），不做字符串
匹配。默认公开视图保留兼容：

```scheme
(diagnostic->datum d)       ; (diagnostic who msg form)
(diagnostic->full-datum d)  ; (diagnostic kind who msg srcloc form site)
```

## 3. 错误类型与来源

当前稳定 `kind`：

| kind | 含义 | 典型 who |
|---|---|---|
| `reader` | 词法 / datum / 文件读取 | `reader` |
| `macro` | 宏展开 / phase 语言 | `expand`、`syntax-rules`、`cond`、`phase` |
| `module` | 模块协议 / require-provide / 依赖图 | `rt-require`、`module-graph`、`provide` |
| `declare` | 声明、类型/函数/导出收集 | `rt-declare` |
| `parse` | AST 解析、名字解析、asm 形状 | `rt-parse` |
| `typecheck` | 类型约束、literal 范围 | `rt-check` |
| `literal` | literal 解码 | `rt-literal` |
| `storage` | storage-plan | `rt-storage` |
| `lower` | typed AST -> core IR | `rt-lower` |
| `verify` | core IR 校验 | `core-verify` |
| `asm` | inline asm 语义/effects 校验 | `asm-verify` |
| `liveness` | 活跃性分析 | `liveness` |
| `alloc` | 寄存器分配 / spill-plan | `allocate`、`spill-plan` |
| `backend` | frame / emit / image / relax | `core`、`emit`、`frame`、`image` |
| `driver` | driver / CLI 流程 | `driver` |
| `internal` | 未分类的内部错误或宿主异常 | `internal` |

一个 pass 内部可以保留多个来源语义，但同一来源的 `kind` 必须稳定。例如类型
检查中操作符名留在 `msg`，`who` 始终是 `rt-check`，因此错误类型始终是
`typecheck`。

## 4. 两种输出

默认：

```text
/app/src/main.rt:30-54: error[typecheck]: expected bool, got integer literal/type variable
```

诊断没有源码位置时，默认输出显式标注：

```text
error[verify]: bad shape [source location: none]
```

增强（`debug`）：保留默认行，并附加编译器自身源码的报错位置
（`compiler-location: <compiler-file>:<line>:<column>`）、来源与触发数据：

```text
/app/src/main.rt:30-54: error[typecheck]: expected bool, got integer literal/type variable
  compiler-location: /repo/compiler/lang/rt/check.rkt:118:5
  compiler-source: rt-check
  compiler-form: (if 1 (return) (return))
```

`compiler-location` 指向编译器 Racket 源码中的诊断创建点；没有结构化来源时
显示 `unavailable`。

接口：

```scheme
(current-diagnostic-detail)          ; 参数：'default | 'debug，默认 'default
(diagnostic->string d [detail])
(diagnostics->string ds [detail])
```

CLI 默认使用 `default`；加 `--debug-errors` 使用 `debug`：

```sh
racket compiler/main.rkt FILE.rt
racket compiler/main.rkt FILE.rt --debug-errors
```

## 5. 异常边界与溯源

纯 pass 继续返回 `(values output (listof diagnostic))`；只有 driver / CLI
边界把非空诊断批次变成异常或打印输出。

异常层级：

```text
exn:fail
  diagnostic-exn            ; 携带 (listof diagnostic)
    syntax-exn              ; 宏 syntax 错误 / 诊断批次边界
    reader-error            ; reader 错误，保留 srcloc
    rt-fail-exn             ; rt pass 错误，携带单个 diagnostic
```

- `raise-syntax-error`：构造单条诊断并抛出 `syntax-exn`；
- `rt-fail`：接受 `(src source start end)` 或 syntax 对象作为来源，构造
  `diagnostic` 并抛出 `rt-fail-exn`；
- `with-rt-diagnostics`：捕获任意 `diagnostic-exn`，取回其诊断列表；
- `with-diagnostic-boundary`：driver 入口统一把捕获到的异常转换为诊断批次再
  抛出 `syntax-exn`；
- `exn->diagnostics`：把任意 `exn:fail` 归一为诊断数据。宿主原始异常直接作为
  `internal` 来源处理，**不解析 `exn-message` 文本恢复来源**。

源码位置主链路：reader srcloc -> syntax -> parse AST `src` -> check/typed AST
`src` -> lower core 指令 `src` -> verify/asm 诊断。诊断构造处负责带上
`#:srcloc`；缺失位置保持 `#f`，不影响默认输出。

## 6. 测试约定

- 数据测试断言 `diagnostic-kind` / `diagnostic-who` / `diagnostic-srcloc` /
  `diagnostic-site`；
- 输出测试可对渲染结果做字符串包含或正则匹配（例如负例 `.error` 子串）；
- 编译器实现本身不得靠解析错误消息字符串完成分类或溯源。
