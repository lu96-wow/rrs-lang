# rt 编译器接口产物（`rt-interface`）

> 状态：v1 最小实现已落地（`compiler/lang/rt/interface.rkt`）。
> rt 语言/运行时规范见 `design/rt-world.md`；rt raw ABI 见 `design/rt-abi.md`；
> scheme 编译器设计见 `design/scheme-world.md`。

## 0. 定位

rt 与 scheme 是两个独立语言/编译器。rt 可以独立编译、启动和测试；当 scheme
需要调用 rt 函数时，两个编译器通过显式的 **raw 接口产物** 协作：

```text
rt source --(rt compiler)--> rt-artifact + rt-interface
                                          |
                                          v
scheme source --(scheme compiler)--> scheme-artifact + wrapper
                                          |
                                          v
                                  generic raw linker/image
```

`rt-interface` 只描述 rt 导出符号的**机器级 raw 调用契约**。它不包含 scheme
值转换、GC、continuation 或边界状态协议。

明确不属于 `rt-interface`：

- `fixnum / boolean / void` 等 scheme conversion type；
- `state-param / leaf / may-gc?`；
- scheme 对象布局、tagged value、GC live-map；
- scheme AST/typed IR/模块语义；
- `world-context / boundary-state / init-desc`。

## 1. 当前数据结构

实现位置：`compiler/lang/rt/interface.rkt`。

```text
rt-interface
  format-version        ; rt-interface-v1
  abi-version           ; rv64-raw-abi-v1
  target-profile        ; platform profile + 字长/帧头/对齐/参数字宽
  entry                 ; 程序入口 binding-id
  modules               ; vector<rt-interface-module>
  functions             ; vector<rt-interface-function>
  globals               ; vector<rt-interface-global>
```

### 1.1 module

```text
rt-interface-module
  path                  ; 规范 path-value
  init-label            ; 该模块 init 函数的最终链接标签
  dependencies          ; vector<path-value>，provider 依赖
  exports               ; vector<rt-interface-export>
```

`rt-interface-export` 记录对外名字到稳定绑定身份的映射：

```text
(name binding-id kind)  ; kind = function | global
```

导出名可以是 provider 名字经 `rename-out`/`prefix-out` 等投影后的本地导出名；
真正链接/查找使用 `binding-id`，不按显示名字重新解析。

### 1.2 function

```text
rt-interface-function
  binding-id            ; 稳定绑定身份（当前为 scoped id 符号）
  link-label            ; 例如 rt_fn_<binding-id>
  params                ; vector<rt-interface-param>
  ret                   ; rt-interface-return
  frame-size            ; 已按 ABI 对齐的 callee frame 大小
  frame-align           ; ABI frame alignment
```

参数：

```text
rt-interface-param
  index                 ; 0-based source param index
  name                  ; 源参数名（仅诊断/调试）
  type                  ; raw 前端类型（rt-type）
  width                 ; 类型语义宽度（bit）
  align                 ; 类型语义对齐（byte）
  slot-offset           ; callee frame 内参数槽字节偏移
  slot-width            ; 参数槽存储宽度（当前 ABI = 8B）
```

返回值：

```text
rt-interface-return
  class                 ; void | raw（后续增加 sret 等分类）
  type                  ; raw 返回类型
  width / align
```

当前实现中 `void` 对应 `class=void, type=void, width=0`；非 void 标量返回在
`rv` 中返回 8B 机器值，`width` 给出语义类型宽度。聚合/sret 尚未在后端实现，
接口先保留分类扩展点，不用 scheme 语义编码返回值。

### 1.3 global

```text
rt-interface-global
  binding-id
  link-label            ; (rt_global <binding-id>)
  type                  ; raw 类型
  size / align          ; 当前后端全局槽存储大小/对齐（8B）
  section               ; data | bss
  mutable?              ; 当前所有 rt global 可被 set!
```

`data` 对应静态非零字面量初始化，`bss` 对应零/运行期初始化。

### 1.4 platform

```text
rt-interface-platform
  profile               ; rv64gc-raw
  word-bytes
  frame-header-bytes
  frame-alignment
  param-slot-bytes
```

平台常量来自 `compiler/abi/` 单一来源，不在接口里手写第二份魔数。

## 2. 构建流程

`compile-rt-program/interface`（`backend/rt/compile.rkt`）在完成 lowering、
优化、活跃性、寄存器分配、assign 后同时得到：

- `located-program` 中每个函数的 `frame-size`；
- `located-program` 中每个 global 的静态字面量/初始化类别；
- typed `rt-program` 中的模块导出、依赖、函数签名和全局类型。

随后调用 `build-rt-interface` 生成接口。driver 提供：

```text
compile-rt-forms/interface  -> (values image interface)
compile-rt-source/interface -> (values image interface)
compile-rt-file/interface   -> (values image interface)
```

原有 `compile-rt-*` 保持只返回 image 的兼容行为。

## 3. 确定性、版本与可序列化边界

- 接口内容完全由 typed program + located frame/section 信息决定；
- modules 采用 provider-first 拓扑顺序；exports 按导出名排序；functions/globals
  按源码/声明顺序；
- 相同输入重复编译必须得到 `equal?` 的 `rt-interface->datum`；
- 跨进程/分离编译的序列化格式必须带 `format-version`/`abi-version`，读取方
  校验版本并拒绝未知字段组合；
- `rt-interface->datum` 是确定性打印/导出视图；核心 pass 只消费结构体；ABI 版本常量来自 `compiler/abi/raw.rkt`，不在接口模块重复定义；
- 版本化文件编解码已实现于 `compiler/lang/rt/interface-io.rkt`
  （`rt-interface->bytes`/`bytes->rt-interface`/`write-rt-interface`/
  `read-rt-interface`），读取时校验版本、重复 identity、导出引用完整性和
  模块依赖图需要的字段。

## 4. scheme 编译器如何使用

scheme 编译器消费 `rt-interface` 来：

1. 按模块路径 + 导出名解析到稳定 `binding-id`；
2. 校验 scheme 侧 FFI 声明与 raw 参数/返回/帧 ABI 相容；
3. 生成调用序列：参数槽布局、栈检查所需 `frame-size`、返回值处理；
4. 生成模块 init 调用顺序（依据 `dependencies`/`init-label`）；
5. 读取导出 global 的 section/大小/类型用于链接声明。

scheme 侧仍完全拥有：

- scheme 值到 raw 参数的转换规则；
- 返回值转换；
- 对象 pin/copy/arena 与生命周期；
- 栈/arena 切换与 GC 根保存；
- runtime 失败策略。

## 5. 当前 v1 范围与后续

已实现：

- 模块路径/依赖/init 标签/导出投影；
- 函数 raw 参数、返回值分类、frame-size/link-label；
- global 类型、section、链接标签/可变性；
- platform/ABI 版本信息、确定性 datum 视图与版本化文件编解码；
- scheme 侧消费视图 `compiler/lang/scheme/rt-import.rkt`：按模块/导出名
  解析 raw binding、生成 provider-first 模块 init 顺序（不含转换/GC）；
- 单元测试 `tests/lang/rt-interface-test.rkt`、
  `tests/lang/scheme-rt-import-test.rkt`。

rt 前端类型面只包含整数/bool/void/never/addr/ptr/array/lambda-ptr/struct；
`val/char/string/bytes/vector` 及 `#%utf8/#%string/#%bytes/#%vector` 不在 rt
语言面，接口类型同步收紧。

后续待接口随 rt 能力补齐：

- `sret` 聚合返回分类；
- `struct`/`array` 的导出布局描述；
- `fn-ptr`/call descriptor 元数据；
- rt runtime helper 标准接口导出；
- content hash / 增量接口校验。
