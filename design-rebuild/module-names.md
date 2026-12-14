# 模块名字：space 内部化、显式 replace、冲突即错误

> 状态：设计约束，贯穿 `compiler-rebuild/`。
> 适用于 value / type / macro / label 所有空间，不只宏。
> 当前落地：宏投影的冲突检测/`replace` 已实现；rt declare 已实现裸名字
> require/provide 投影与冲突报错，value/type/label 的 `replace` 覆盖语义
> 仍待补齐。

## 1. 用户只写名字，不写 space

模块内的名字在**用户视图**里是一套名字：

```scheme
(provide inc base)
(require lib)
(require (only-in lib inc))
(require (rename-in lib [inc plus]))
```

用户的主要写法是裸名字，**不需要**写：

```scheme
(provide (macro inc) (value base))
(require (only-in lib (macro inc)))
```

显式 space selector（`(value x)` / `(type x)` / `(macro x)` / `(label x)`）
可以作为精确消歧的备选写法存在（`common/module-spec.rkt` 会解析它，各 consumer
只投影自己的 space）；即使不写 selector，一个裸名字也可以同时命中多个 space，
由各 consumer 分别投影。

`value` / `type` / `macro` / `label` 是编译器内部数据：

- binding/import/export 数据都有 `space` 字段（当前宏前端用
  `macro-binding`/`macro-import`/`macro-export`，rt 用 `rt-binding`/declarations；
  旧 spec 页中的 `def-req`/`binding-event`/`export-event` 只是历史数据页）；
- require/provide 解析按 space 分表处理；
- 一个裸名字可以同时命中多个 space，各 space 分别导出/导入；
- 下游按使用位置决定查哪个 space。

显式 selector 是可选/精确投影写法，不是使用 value/type 语义的前提；裸名字仍是
主要 surface 写法。

## 2. 同名由 rename-in / rename-out 明确区分

如果用户需要不同的本地名，使用普通的 rename：

```scheme
(require (rename-in lib [x y]))
(provide (rename-out [x y]))
```

space 仍然在内部保持分离；rename 改变的是名字，不是 space。

## 3. 不静默遮蔽

**默认规则：冲突就是错误。**

- 两个定义同名同 space ⇒ 报错；
- import 与本地定义同名同 space ⇒ 报错；
- 两个 import 同名同 space 但 hname 不同 ⇒ 报错；
- 两个 export 同名同 space 但 hname 不同 ⇒ 报错。

不允许“后一个悄悄覆盖前一个”，也不允许靠遍历顺序决定谁赢。

## 4. 显式 `(replace ...)`

需要遮蔽时写：

```scheme
(replace (define-syntax a ...))
(replace (require lib))
(replace (provide a))
```

语义：

- `replace` 只对它包住的那个 form 生效；
- 允许替换同 phase / space / local-name 的旧绑定或导出；
- 替换后，旧的 definition / binding / import / export 数据必须从模块可打印数据中移除；
- scope 表和纯数据 pass 必须看到同一个 effective 结果。

`replace` 不是普通表达式，只在 module 顶层合法。

## 5. 数据与状态一致性

一次 `replace` 必须同时更新：

```text
scope binding table
definitions  (def-req)
bindings     (binding-event)
import-bindings
export resolution
```

当前实现通过：

- 宏前端：`add-binding!` 的 `replace?` 参数更新 scope 表；
- 宏前端：`macro-require-result.effective-defs` 回传被替换后的宏定义；
- 宏前端：`module-expand` 同步删除 definitions / bindings / import-bindings 数据；
- 宏前端：`resolve-provides` 只看 effective macro defs/imports；
- rt declare：按 space 建立独立 binding；冲突默认报错；`replace` wrapper 目前
  只是规范化时剥离，完整覆盖语义尚未实现（列在待办中）。

## 6. 测试要求

每个 space 的冲突都要有：

1. 默认冲突 ⇒ 报错；
2. `(replace ...)` ⇒ 成功，且旧数据消失；
3. import/export 的 rename 不改变 space；
4. 裸名字的 require/provide selector 全组合；
5. 跨模块 re-export 保留 hname。
