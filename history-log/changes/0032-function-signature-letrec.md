# 0032 · 函数签名 letrec 与 lambda-ptr 的名义签名引用

- **状态**：已实现
- **日期**：2026-12-11
- **关联**：`0031`、`07`、`08`、`12`、`lang/rt/declare`

## 0. 一句话

模块级函数签名按 **letrec** 解析：先预绑定所有函数名和 code label，再解析类型和签名。
`lambda-ptr` 类型只保存目标函数 label，签名按 target 查函数签名环境，避免互递归签名无限展开。

## 1. 问题

`lambda-ptr` 若在类型里直接保存完整签名：

```racket
(lambda-ptr target params result)
```

互递归签名会无限展开：

```scheme
(define-fun f (((lambda-ptr g) cb)) s64 ...)
(define-fun g (((lambda-ptr f) cb)) s64 ...)
```

而且 `(lambda-ptr f)` 在 `f` 的签名解析前无法构造。

## 2. 当前模型

`lambda-ptr` 类型只保存 target label：

```racket
(list 'lambda-ptr target-label)
```

签名保存在 `fun-info`：

```racket
(struct fun-info (key formals ret label) ...)
```

调用时：

```text
lambda-ptr 类型 -> target label
target label -> fun-info -> formals/ret
```

因此：

- 类型是有限、纯数据、可序列化；
- `type-equal?` 只比较目标函数身份；
- 互递归签名合法；
- 调用点仍由静态类型直接确定目标函数。

## 3. declare 阶段

`lang/rt/declare.rkt` 的 `declare-rt-module` 顺序：

1. normalize forms；
2. 预绑定所有模块级函数名、key、code label（只建立 `fun-header`，不解析签名）；
3. 解析 `struct` / `layout-struct`；
4. 按源码顺序解析函数 formals/ret；
5. 按源码顺序处理变量声明和函数声明，生成 `rt-declarations`。

`parse` / `binders` / `typecheck` 只消费已经完成的 `fun-info` 和 `type`，不负责签名 letrec。

## 4. 边界

- 目标函数必须在当前模块可见，或通过 `require` 导入；
- 当前 `lambda-ptr` 目标是名义函数引用，不支持“任意同签名函数”的运行时 dispatch；
- 函数签名解析按源码顺序进行，但目标 label 已预绑定，因此前向引用和互递归不依赖顺序；
- 跨模块类型带 target label；调用时需要 target 的 `fun-info` 在当前函数环境中可见。
