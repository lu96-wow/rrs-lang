# 0031 · lambda-ptr：带目标函数类型的 raw 变量

- **状态**：已实现
- **日期**：2026-12-11
- **取代**：`0012` 的“运行时 code-desc 函数指针”语义
- **关联**：`07 §2/§3`、`08 §2/§5/§6`、`13 §5`、`12 §3.2`

## 0. 一句话

`lambda-ptr` 是**带目标函数类型描述的 raw 8 字节变量**。定义和调用使用静态函数类型；
传递、存储、计算时它就是 b64。调用点在编译期由类型确定目标函数，直接发普通
`call`/`tailcall`，不读运行时 `code-desc`。

## 1. 类型和语法

```scheme
(lambda-ptr f)       ; 类型：目标函数是 f，签名由 f 给出
(lambda-ptr p f)     ; 定义变量 p，类型 = (lambda-ptr f)，值 = f 的入口地址
(lambda-ptr-call p a b)
```

- `f` 在类型/定义点按模块/词法作用域解析；受 import、rename/prefix 和本地遮蔽影响。
- 类型相等要求目标函数身份相同；`(lambda-ptr add)` 与 `(lambda-ptr sub)` 即使签名相同也不相等。
- 类型只保存目标 label；签名由 `fun-info` 签名环境提供（`0032`）。
- `lambda-ptr` 是 raw 8B 存储类型，可用于变量、参数、返回、struct 字段、array。
- `bitcast` 支持 `lambda-ptr <-> b64`；调用目标仍由静态 `lambda-ptr` 类型决定。
- 不提供泛型“任意同签名函数”的 lambda-ptr；需要运行时 dispatch 时用 scheme closure
  或 raw `addr`/asm，而不是 `lambda-ptr`。

## 2. 编译

- `typecheck` 把 `call-ptr-expr` 的 target 解析为 `(lambda-ptr f)` 中的 `f`，填入 `key`。
- `flow` / `lower` 把 `lambda-ptr-call` 直接 lower 成 `i-call f` / `i-tailcall f`。
- `i-call-ptr` / `i-tailcall-ptr` 从 rt 路径删除。
- `lambda-ptr` 值 lower 为函数入口地址常量；`code-desc` 仍供 scheme closure、运行时原语表
  和底层 asm 使用，但不由 rt 的 `lambda-ptr` 调用读取。

## 3. 栈 ABI

因为目标是编译期已知：

- callee frame-size / layout / entry 都是编译期常量；
- 直接调用和尾调用使用普通函数调用协议；
- 目标帧更大的尾调用由 backend 退化为普通 call + 当前帧返回（v1），语义仍是尾调用；
- 不再存在运行期 `code-desc` 读取和 lambda-ptr 目标未知的情况。

## 4. 名字作用域

- `(lambda-ptr p f)` 中的 `p` 是普通词法值绑定，可被内层绑定遮蔽；
- `f` 在定义点解析并固定；之后同名遮蔽不会改变 `p` 的目标；
- `lambda-ptr` 不参与运行期函数表构造；需要 code-desc 表时用显式地址常量。
