# scheme 精简后端与参考项目取舍

> 状态：第一版垂直切片已落地（`compiler/backend/scheme/`）。
> scheme 语义 ABI 见 `design/scheme-abi.md`，编译器定位见 `design/scheme-world.md`。

## 0. 从参考项目吸收什么

| 参考 | 吸收 | 不搬 |
|---|---|---|
| Chez | 精确 GC/栈扫描与完整定界延续的语义目标；清晰调用约定；编译期/运行期分层 | nanopass 大规模 pass 框架、庞大运行时、具体实现 |
| Loko | 小 pass 链：resolve/closure conversion → Core IR → 机器产物；显式 closure/freevar；裸机小型 runtime；每层数据都是确定性的 struct | Chez 宿主依赖、整套库与宏实现 |
| chibi-scheme | 小巧核心原语 + 上层库分层；对象模型简单直接；易裁剪扩展 | 字节码 VM（我们已有原生 RV64 后端与分段栈 ABI） |

结论：采用 **原生的 scheme Core IR + 结构化精简 emitter**，语义独立于 rt；
机器层只复用 `backend/rv64/` 的布局、编码、metadata、image 与分段栈协议。
先保证对象/tagged 值/closure/调用/栈协议正确，再接精确 GC 与 continuation。

## 1. 当前流水线（已实现）

```text
scheme source/file
  -> reader/frontend selector + macro/expand-program
  -> lang/scheme (sc AST: binding-resolved, lifted lambdas)
  -> backend/scheme/lower.rkt (scheme Core IR: local slot / free index / global)
  -> backend/scheme/emit.rkt  (RV64 asm items + code-desc/frame-layout/type-desc)
  -> backend/rv64/image.rkt   (flat RV64 image)
```

- `ir.rkt`：`sc-core-program/function/global/module` + 表达式变体；
  `local slot 0` 固定为 hidden closure-self；`free index i` 读取
  closure `+16+8*i`；所有变量引用在 lowering 后不再按源名字查找。
- `lower.rkt`：lexical → local/free 解析、closure 捕获值按目标函数
  `free-ids` 顺序求值、合成模块 `sc_init_<i>` 与 `sc_start`。
- `emit.rkt`：值驻留 frame slot（result + 按表达式峰值分配的临时槽），
  emitter scratch `t0..t4` 展开模板；不暴露 vreg/分配器细节给前端。

## 2. closure / 调用约定（实现选择）

- 所有函数都编译成 closure 代码：调用链统一按动态 closure 协议；
  `code-desc` 在 `closure+8`，free 值从 `+16` 开始。
- 每个函数增加 **hidden self 参数（slot 0）**，用户参数从 slot 1 起；
  `code-desc.nparam = 1 + user-arity`，动态调用检查 `nparam == argc + 1`，
  从 `code-desc+8` 读 callee frame-size，从 `code-desc+0` 读 entry。
- `code-desc+16` 的 nparam、`+8` 的 frame-size 直接驱动动态调用建帧，
  不引入额外 call-descriptor；后续可在此扩展多值与泛型调用缓存。
- 调用者建帧、返回/尾调用/分段栈 overflow/underflow 严格遵循
  `design/scheme-abi.md` 的帧头、段头与 `seg/slim/sfp` 固定寄存器角色。

## 3. 值与对象基线

- fixnum/char/immediate/foreign-pointer 编码来自 `abi/scheme.rkt`；
  `#f` 是唯一假值（`if` 只比较 `#f` immediate）。
- closure/pair 对象按 `abi-make-object-header` 写头：
  closure size `16+8*nfree`、type 7；pair size 24、type 1。
- 分配走 `ap/lim` bump 快路径（`rv64-scheme-heap-start..end`）；
  耗尽/类型/元数/算术溢出分别进入明确 fatal 出口（当前无 GC 慢路径）。
- 模块 global 位于 data segment，初始值为 `undefined` immediate；
  provider-first 拓扑顺序由前端的模块图决定，`sc_start` 依次调用 init 后进入 `main`。
- 已发射 ABI metadata：每函数 `code-desc`、`frame-layout`、`param_slots`、
  `type-desc`/`type_desc_table`；`code-map` 结构已接入，当前为空（GC 前）。

## 4. 原语（当前最小可用集）

`+ - * = < <= > >= eq? not null? pair? cons car cdr`，
以及 `if/begin/lambda/define/set!`（经默认语法宏支持 `let/let*/cond/when/unless/and/or/list` 等可展开部分）。
算术做 fixnum tag 检查与 61-bit 溢出检查；`car/cdr` 做 pair 类型检查；
`pair?` 检查堆指针 tag 与对象头 type。

后续完整设计见 `design/scheme-compiler.md` 与 `design/scheme-gc.md`。
下面仅记录 S0 当前实现边界。

## 5. 已知边界与下一阶段

1. **精确 GC**：semispace Cheney + 精确 roots；在调用点/分配点/捕获点生成
   `code-map` 的精确 live value/ptr 槽位，扫描帧/全局/冻结段/prompt 链；
   当前 bump 分配耗尽即 fatal，临时槽也未做初始化约定。
2. **可写捕获变量**：目前 `set!` 只支持参数/local，捕获变量拒绝；需要
   box cell 或 closure free 槽写回，随后打通 `letrec`/递归 `let`。
3. **真尾调用**：当前所有调用都是普通调用；按 ABI §8.3 实现复用当前帧的
   尾调用与参数重叠安全复制。
4. **优化与分配**：在 Core IR 之上加小型 scheme LIR + 复用机器层
   liveness/regalloc/常量折叠，保持 Core IR/ABI 不变。
5. **标准库与 continuation**：R7RS 子集/数值塔/字符串/向量/端口；
   prompt/abort/capture/resume/marks/winders。
6. **FFI**：消费 `rt-interface`，生成 scheme→rt 参数转换/frame/栈切换 wrapper
   与 init 依赖调用。
