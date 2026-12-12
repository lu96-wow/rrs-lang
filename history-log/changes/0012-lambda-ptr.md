# 0012 · `lambda-ptr`：函数指针

- **状态**：已被 `0031` 取代（lambda-ptr 不再读运行时 code-desc）

> 本文保留为历史记录；当前语义见 `0031-lambda-ptr-compile-time.md`。
- **日期**：2026-12-10
- **修改**：`stable/03-frames.md`、`stable/07-rt-lang.md`、`stable/08-pipeline.md`、
  `stable/12-modules.md`、`stable/13-backend.md`

## 决定

1. `lambda-ptr` 是独立的静态类型：

   ```scheme
   (lambda-ptr (τarg ...) τret)
   ```

   运行时表示是 8 字节 raw `b64`，存的是被调函数的 **`code-desc` 地址**，不是裸 `entry`。
   原因：caller 建帧需要 `frame-size`、`layout-ptr` 和参数槽偏移；这些都在 `code-desc` /
   `layout` 里。

2. 取值：

   ```scheme
   (lambda-ptr f)
   ```

   `f` 必须是静态 `define-fun`。结果类型由 `f` 的签名推出，值是 `&code-desc(f)`。
   没有捕获环境；捕获自由变量的 lambda 需要 closure，不是 `lambda-ptr`。

3. 调用：

   ```scheme
   (lambda-ptr-call fp arg ...)
   ```

   类型检查 `fp : (lambda-ptr (τarg ...) τret)`、实参类型和返回值。
   运行时从 `code-desc` 读 `entry`/`frame-size`/`layout-ptr`，从 `layout` 的
   `param-slot[i]`（偏移 `80 + 8*i`）读目标参数槽偏移，然后按 `04 §3` 建帧。

4. 尾位置：`lambda-ptr-call` 在尾位置（函数体末尾、`if` 分支、`begin`/`let` 末尾、
   `return` 值位置）就是间接尾调用。
   - 目标帧 ≤ 当前帧：就地重建 `SFP[1]`、复制参数、`sfp` 不变、跳到 `entry`。
   - 目标帧更大：退化为普通 call + return；语义仍是尾调用，只是临时多一帧。

5. 模块级 `define-var` 的初值可以是 `(lambda-ptr f)`；data 段用
   `(value 8 (… f desc))` 写 code-desc 地址。

## 不做

- 闭包调用：`lambda-ptr` 不携带环境。
- 捕获 lambda 的直接 `lambda-ptr` 化：需要 closure 设计。
- `rt` 不引入闭包：无 GC、无隐式分配；需要上下文时显式传 `ctx`，见 `07 §3.3`。
- 函数指针的隐式 `b64` / `layout-addr` 互转：`lambda-ptr` 是独立类型，不隐式转换。
