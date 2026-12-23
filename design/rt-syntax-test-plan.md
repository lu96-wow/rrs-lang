# rt 语法测试设计（单独语法 / 语法组合）

> 对照 `design/rt-syntax.md`（v1 冻结语法）与当前实现（reader -> macro -> declare ->
> parse -> check -> optimize -> storage -> lower -> backend）。
>
> 结论：rt 表面语法已经覆盖冻结草案的所有核心产生式，可以开始系统的语法测试。测试分两层：
> 1. **单独语法**：一次只验证一个产生式的正/负例、形状、类型/诊断边界；
> 2. **语法组合**：验证多个产生式组合时的绑定/作用域/求值顺序/降级/后端约束。

## 0. 语法完善度审计结论

已确认实现覆盖：

- reader：括号三种形式、行/块（嵌套）/datum 注释、转义符号、整数基数、布尔、
  quote/浮点/有理数拒绝、`#%*`/字符串/字符/bytes/vector 高层 literal 拒绝、`rt` 简写；
- 模块协议：`require`（path / rename-in / prefix-in / only-in / except-in /
  for-phase / for-syntax）、`provide`（裸名 / space 名 / all-defined-out /
  all-from-out / rename-out / prefix-out / except-out / struct-out / for-phase）、
  `replace`、顶层 `begin`、重复定义/冲突/未知模块/未导出名字诊断；
- 类型：全部标量、`void/never`、`(ptr τ)`、`(array τ n)`、`(lambda-ptr ...)`、
  nominal struct、自然布局、可选显式 `align` 与无名 `(τ)` padding、空 struct、by-value 递归拒绝；
- 声明/绑定：函数、global、block define-var(letrec)、顺序 let、lambda-ptr 声明糖/调用、
  前向引用、遮蔽、重复名；
- 表达式/控制：字面量 ivar 定型与范围检查、直接/间接调用、block/begin、if join、
  when/while（含 `while #t` 为 never）、return、never 路径；
- place/聚合：field-ref/index-ref/deref/deref raw/addr-of/set!、make/make-zero/
  array-of、by-value 复制；
- 转换/指针/内存/查询：truncate/zext/sext/bitcast 正负例、ptr-*、load/store、
  sizeof/alignof/offsetof/array-bytes；
- 原语：算术/位/比较/布尔可变参数与严格类型；
- inline asm：表面语法解析 + check/storage/backend asm-analysis 的绑定方向、fixed-reg、
  effects 覆盖、物理寄存器/控制流/la 拒绝、spill；
- 默认语法模块：`cond` 全部 clause 形态、`unless`、§7.3 便利宏（`ptr-field`/`ptr-index`/`addr-field`/`addr-index`/`set-field!`/`set-index!`/`null-ptr`/`ptr->addr`/`addr->ptr`/`and`/`or`/`dotimes`/`for-range`/`letrec`）、hygiene、无默认注入时拒绝。

测试过程中发现并修复的两个实现缺口：

1. **绝对模块路径 + 默认语法注入**：`(module (/ a b) rt ...)` 时，宏前端再次归一化
   已被 reader 注入的 `#%rt-default-syntax` require，会把它按 source-dir 解析成绝对
   路径，导致“unknown module”。已在 `compiler/common/module-spec.rkt` 保留该保留路径
   不参与相对解析。
2. **同绑定重复导出误报冲突**：`provide` 冲突检查把 `module-export-binding`（绑定对象）
   与 `binding-id` 直接比较，导致同一绑定身份导出两次（如 `struct-out` + `all-defined-out`
   或 re-export `all-from-out`）被误判为冲突。已在 `compiler/lang/rt/declare.rkt` 改为
   比较双方的 `rt-binding-id`。

本轮已冻结的决策（已回写 `design/rt-syntax.md` 并补测试）：

1. 模块写法同时支持完整 `(module <path> rt ...)` 与裸 `rt` 文件头标记；`(rt ...)` 不是
   简写。
2. `(ptr void)` 合法（不透明指针）；本质限制是 `void` 无值，因此 `void` place 的
   读取/存储/解引用（如 `(deref p)` where `p : (ptr void)`、`load/store void`）非法。
3. `when` 的 `never` 传播与实现一致：test 为 `never`，或 test 为字面 `#t` 且 body 为
   `never` 时，`when` 整体为 `never`。
4. phase 语义：runtime declare 只消费 runtime phase；syntax/meta-syntax 的
   require/provide 由宏前端消费并负责 phase 诊断。
5. `bitcast` 允许等宽 `(ptr A) <-> (ptr B)`（以及既有 64-bit 整数/addr/ptr/lambda-ptr
   互转），仍禁止聚合 bitcast。
6. `entry` 形状与唯一性在所有模块校验，不再只校验入口模块。
7. inline asm 结构化 `load/store` 由 analyzer 校验 width 与绑定类型字节宽度一致。
8. `cond` 的 `else` / `=>` 是保留关键字，不允许用作 rt 值绑定名。
9. 模块禁止隐式遮蔽：同名不同绑定身份冲突报诊断；同一 provider 绑定身份重复导入/
   导出幂等；显式遮蔽只用 `(replace ...)`。
10. require/provide 支持完整 Racket 风格嵌套组合：
    - require：`rename-in` / `only-in` / `except-in` 接受任意内层 require-spec，新增
      `combine-in`；
    - provide：嵌套 `rename-out` / `prefix-out` / `except-out`，新增 `combine-out`；
    - macro 导出也走同一套嵌套投影（`(macro id)` 与嵌套 prefix/rename/combine 已测试）。
11. 默认语法模块新增纯语法糖便利宏：pointer/place/address 宏、`null-ptr`/`ptr->addr`/
    `addr->ptr`、`and`/`or`、`dotimes`/`for-range` 和 `letrec`。指针宏保持单步解引用，
    多级指针通过显式 `deref` 组合；`set-field!`/`set-index!` 严格继承 `set!` 求值顺序；
    `and`/`or` 为短路 bool 宏（`land`/`lor` 仍保留严格不短路语义）；`dotimes`/`for-range`
    要求显式整数循环变量类型和同型边界，起点/上界各求值一次，结果 void；这些宏均在
    parse/check 前展开消失。

## 1. 单独语法测试矩阵

文件：`compiler/tests/lang/rt-syntax-individual-test.rkt`

| 区域 | 正例 | 负例 |
|---|---|---|
| reader | 括号/注释/datum 注释/转义符号/基数整数/布尔/简写 | quote、浮点/有理数、括号不匹配、未闭合注释、string/char/bytes/vector、`#%*` literal |
| 模块协议 | 相对/绝对路径、嵌套 require 投影（rename-in/only-in/except-in 包裹 prefix-in 等）、`combine-in`、全部 provide 选择器、嵌套 rename-out/prefix-out/except-out、`combine-out`、`all-from-out`、space 分离、同身份重复导入幂等、macro 嵌套投影、`begin` 容器、`replace` 定义/导入/导出 | 未知模块、未导出名字、label 空间、不同身份冲突导入/导出（无隐式遮蔽）、未定义 provide、重复定义、非法 replace、所有模块畸形/重复 entry |
| 类型语法 | 全部标量、复合类型、`(ptr void)` 不透明指针、空 struct、自然布局、可选显式 `align`、无名 `(τ)` padding（含 array/ptr）、前向 struct 引用、ptr 递归 | 未知/高层类型名、void/never 存储（含无名 padding）、`(ptr void)` 的 deref/addr-of void place、array 长度非法、`(struct S)` 作类型、非法 align（非 2 次幂/小于字段对齐）、畸形结构项、重复字段、by-value 递归 |
| 声明/绑定 | 零参/多参函数、global 无初值/常量/依赖、顺序 let、block letrec、遮蔽、lambda-ptr 前向/调用 | 重复参数/绑定/字段、空 body、返回类型不匹配、void 全局、let 前向引用、block 内函数、lambda-ptr 目标/实参错误、函数一等值误用 |
| 表达式/控制 | 字面量 ivar 收口/默认 s64/边界、if 同型与 never join、when/while/unless（含 `when #t + never`）、return、never 传播、set! 各 place | 缺 if 分支、非 bool test、void 与值 join、while #f 当值、return 与函数返回类型不符、非 place set!、类型不符 set! |
| place/聚合 | 跨 struct 同名字段、嵌套 field/array、deref raw、addr-of 各 place、make/make-zero/array-of、聚合整体赋值 | 指针上 field-ref、未知字段、index 非 b64、addr 上普通 deref、rvalue 取地址、缺/重/未知 make 字段、字段类型错、非聚合 make-zero、空 array-of、nominal 类型错配 |
| 转换/指针/内存/查询 | 全部 cast 合法组合、bool→b8、bitcast 指针/地址/64 位整数、ptr-add/sub/diff/null?、load/store 标量与指针、四项查询 | cast 宽度/符号/组合错误、b8→bool、非等宽 bitcast、聚合 bitcast、ptr 非指针、ptr-diff 混型、load/store 聚合或 pointee 不匹配、offset b64 错、offsetof 非 struct/未知字段、array-bytes 非数组 |
| 原语 | 全部算术/位/移位/比较/布尔原语与可变参数 | 元数不足、混合整数类型、bool 比较、非 bool 逻辑、常量除零（lower 诊断） |
| inline asm | in/out/inout/temp、全部 effects、fixed-reg 别名、结构化 load/store、全局绑定 | 畸形 bind/temp/fixed/effects、重复名、x0、物理寄存器入 raw 指令、控制流/la 拒绝、effects 未声明、绑定方向/读写序错误、slot/聚合/取地址变量绑定 |
| 默认宏 | cond 空/普通/test-only/`=>`/else、unless、默认注入；便利宏 `ptr-field`/`ptr-index`/`addr-field`/`addr-index`/`set-field!`/`set-index!`/`null-ptr`/`ptr->addr`/`addr->ptr`/`and`/`or`/`dotimes`/`for-range`/`letrec` 正例、多级指针组合、`and`/`or` 短路与 0/1 元、`dotimes`/`for-range` 空体/嵌套/遮蔽、hygiene | cond 负例；便利宏非 place/非指针/非数组/错误类型/bitcast 宽度不符、非 bool `and`/`or` 操作数、`dotimes`/`for-range` 非整数变量/边界类型错误/畸形绑定、`letrec` 空体/重复绑定/畸形绑定、关闭默认语法注入时不可用 |

## 2. 语法组合测试矩阵

文件：`compiler/tests/lang/rt-syntax-combination-test.rkt`

| 组合 | 覆盖点 |
|---|---|
| 协议 + replace + struct + 调用 | 多模块 `all-defined-out`/`except-in`/`struct-out`/`all-from-out`/`rename-out`/`only-in`/`rename-in`，`replace` 把 global 替换为函数，跨模块 struct 构造与字段读写 |
| 协议嵌套错误 | 跨模块 rename-out 同名导出冲突诊断；macro 不同身份冲突；runtime/macro `replace` 显式遮蔽 |
| 布局查询 golden | 嵌套 struct + 显式 `(align N)` + array，optimize 后 `sizeof/alignof/offsetof/array-bytes` 求和折成常量 202 |
| 聚合值语义组合 | 嵌套 struct/array 字段、by-value 参数、sret 返回、`make`/`make-zero`/`array-of`、整体赋值复制、`addr-of` 嵌套字段、`load/store` 改字段；负例：嵌套 nominal 错配、调用实参 nominal 错配 |
| 控制流 + never + tail + cond | `while #t` never、直接递归 tailcall、lambda-ptr tailcall-ptr、`cond =>` 在尾位置降级、全常量 `cond` 无 branch、`cond` 宏 hygiene 与同名局部/全局/字段名共存 |
| asm + 全局 + 控制流 | asm 绑定全局 inout、local in/out、temp+fixed、ecall trap effects，嵌在 let/cond 主流程；负例：嵌套 if 中的非法控制流 asm 在 backend 被拒、结构化 load/store width 与绑定类型宽度不匹配被拒 |
| 模块初始化组合 | 多模块 global 常量/依赖/运行期初始化 + 运行期 set! 计数器 |
| 便利宏 + 多级指针/聚合 | `ptr-field`/`ptr-index`/`addr-field`/`addr-index`/`set-field!`/`set-index!`/`letrec` 与双层指针、struct、array、`load/store` 组合；QEMU slice 验证运行期结果 |
| 短路布尔 + 计数循环 + hygiene | `and`/`or` 惰性短路与副作用计数、0/1 元结果、`dotimes`/`for-range` 边界/空体/嵌套/同名遮蔽；QEMU slice 验证 counter/acc 最终值 |
| 嵌套负例 | `unless` 非 bool 嵌套 cond、非法 struct 字段名、对 array place 做 field-ref、嵌套 array 读取类型不匹配 |

## 3. 运行方式

```text
racket compiler/tests/run.rkt -c lang
racket compiler/tests/run.rkt --list
racket compiler/tests/lang/rt-syntax-individual-test.rkt
racket compiler/tests/lang/rt-syntax-combination-test.rkt
```
