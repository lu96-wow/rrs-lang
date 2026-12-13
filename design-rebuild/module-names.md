# 模块名字：space 内部化、显式 replace、冲突即错误

> 状态：设计约束，贯穿 `compiler-rebuild/`。
> 适用于 value / type / macro / label 所有空间，不只宏。

## 1. 用户只写名字，不写 space

模块内的名字在**用户视图**里是一套名字：

```scheme
(provide inc base)
(require lib)
(require (only-in lib inc))
(require (rename-in lib [inc plus]))
```

用户**不需要**写：

```scheme
(provide (macro inc) (value base))
(require (only-in lib (macro inc)))
```

`value` / `type` / `macro` / `label` 是编译器内部数据：

- `def-req` / `binding-event` / `export-event` 有 `space` 字段；
- `resolve-imports` / `resolve-provides` 按 space 分表处理；
- 一个裸名字可以同时命中多个 space，各 space 分别导出/导入；
- 下游按使用位置决定查哪个 space。

显式 `(macro x)` / `(value x)` 只可能作为内部 spec 页的数据写法，不应出现在
用户语言的 surface 上。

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

- `add-binding!` 的 `replace?` 参数更新 scope 表；
- `require-result.effective-defs` 回传被替换后的定义；
- `expand-module` 同步删除 definitions / bindings / import-bindings 数据；
- `resolve-provides` 只看 effective defs/imports。

## 6. 测试要求

每个 space 的冲突都要有：

1. 默认冲突 ⇒ 报错；
2. `(replace ...)` ⇒ 成功，且旧数据消失；
3. import/export 的 rename 不改变 space；
4. 裸名字的 require/provide selector 全组合；
5. 跨模块 re-export 保留 hname。
