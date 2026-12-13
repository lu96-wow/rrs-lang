# 模块局部名字：letrec 环境

> 状态：设计约束 + 当前实现说明。
> 目标：module 内名字只跟环境有关，跟源码位置无关。

## 1. 规则

module 内所有定义在展开 body 之前进入同一个环境：

```text
#%define-values
#%define-syntaxes
begin-for-syntax 里的定义
language consumer 提供的 define-var / define-fun / struct / ...
```

因此：

- 变量可以前向引用（RHS 展开时 binding 已存在）；
- 宏可以在定义之前使用；
- 宏 transformer 的 RHS 可以引用后面的宏；
- 多个 `begin-for-syntax` 属于同一个 phase-1 body；
- 名字冲突仍然默认报错，显式 `(replace ...)` 才能替换。

这不等同于“初始化顺序无关”。letrec 只保证名字先存在；RHS 求值时仍然有初始化顺序：

```scheme
(begin-for-syntax
  (define a b)   ; b 的槽已存在，但值还没初始化 -> 报错
  (define b 2))
```

## 2. 环境 pass

当前 `expand-module` 在展开 body 前先做一次环境 pass：

```text
body forms
  -> 收集 require / provide / #%define-values / #%define-syntaxes
     / begin-for-syntax / replace
  -> assign-identities
  -> 安装 value / macro / phase-1 binding
  -> 求值 phase-1 定义
  -> 求值宏 transformer
  -> 再展开 body
```

环境 pass 只处理“定义/导入/导出”形状；普通表达式留给第二遍展开。

## 3. 宏前向引用

宏定义在环境 pass 中先安装为 placeholder transformer：

```text
binding payload = (hname . placeholder-proc)
```

placeholder 第一次被调用时 force 真正的 transformer：

```text
force:
  expand-phase1 RHS
  evaluate-phase1 RHS
  用真正 procedure 替换 placeholder binding
  写入 phase1-store
```

因此：

- body 中先使用后定义的宏可以工作；
- 宏 RHS 里引用后面的宏也会 force 对方；
- 互相依赖的宏形成初始化环时报告错误。

环境 pass 结束时会把所有 prepared macro 都 force 一遍，所以未使用的宏定义错误也会在模块展开期暴露。

## 4. phase-1 body

所有 `begin-for-syntax` 定义被收集成一个 `phase1-items` 列表：

```text
items : (list (id rhs hname))，source order
```

先安装全部 phase-1 binding，再按 source order 求值 RHS，共用一个 `eval-frame`：

```text
for item in items:
  rhs* = expand-phase1 rhs
  v    = evaluate-phase1 rhs*
  frame[hname-id] = v
```

这样跨 `begin-for-syntax` 的前向引用在“调用发生在初始化之后”时成立。

## 5. language consumer 的责任

当前 generic frontend 只认识：

```text
#%define-values
#%define-syntaxes
begin-for-syntax
```

`define-var` / `define-fun` / `struct` 这类语言形式仍是 opaque。  
如果语言 consumer 也要 letrec 语义，它必须在自己的 environment pass 里：

1. 收集所有模块级定义；
2. 生成 `def-req`；
3. 调用 `assign-identities`；
4. 在展开 RHS 前安装 binding；
5. 再进入自己的 parse/typecheck。

这正是 `def-req` / `assign-identities` 作为跨生产者数据存在的原因。

## 6. 测试

已覆盖：

- 宏使用在宏定义之前；
- 宏 RHS 引用后面的宏；
- 跨多个 `begin-for-syntax` 的 phase-1 body；
- 本地冲突报错；
- `(replace ...)` 替换本地定义/import；
- import/export selector 的裸名字组合。

## 7. 不变量

1. 展开 body 前，module 内所有已知定义的 binding 已经存在。
2. 宏 binding 和 transformer 值分离；placeholder 只是初始化顺序机制。
3. 替换必须同时更新 scope 表、definitions、bindings、import-bindings。
4. 冲突默认是错误，不按源码位置静默覆盖。
5. 语言 consumer 不重新实现 identity；继续使用 `def-req` / `assign-identities`。
