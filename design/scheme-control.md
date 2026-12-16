# scheme 控制：以有界延续为基础延续

> 状态：设计稿，尚未实现代码。本文是 scheme 控制语义与运行时表示的唯一入口；
> `scheme-abi.md §7` 与 `scheme-gc.md` 引用本文。运行时栈/段/复制机制见
> `scheme-runtime.md`，其机器层细节借鉴 `refs/chez`。

---

## 0. 结论

- **基础延续是有界（delimited）延续**：`prompt` 建立边界，`abort` 捕获从当前点到
  匹配 prompt 的有界延续并转到 handler，`resume` 调用捕获到的有界延续。
- **`call/cc` / `call/1cc` 不是 IR/ABI 原语**：由有界延续 + 顶层 root prompt 在
  prelude/运行时中构造；`call/cc` 是“捕获到 root prompt 的 delimited
  continuation”的用法。
- **trap/异常/escape 等控制也建立在同一套 prompt/abort 机制上**：不单独引入一套
  无界延续或长跳转原语。
- **运行时实现借鉴 Chez**：堆分配分段栈、SFP 指向帧低地址、SFP[0] 返回地址/
  返回点信息、caller 建帧并跳转、栈溢出时切分/复制栈段、underflow 入口恢复、
  continuation 记录保存段链与恢复地址、GC 按帧遍历栈段。具体映射见
  `scheme-runtime.md`。

---

## 1. 控制原语

### 1.1 表面/前端

scheme prelude 对外提供：

```scheme
(call-with-prompt <tag> <handler> <thunk>)
(abort-to-prompt <tag> <value>)
(call/cc <proc>)          ; 派生
(call/1cc <proc>)         ; 派生，可选 one-shot 优化
(trap <code>)             ; 运行时 trap，走同一 abort 机制
```

`call-with-prompt`：

1. 在当前 `(seg, sfp)` 位置压入 prompt 记录 `P = (tag, handler, parent, ...)`；
2. 调用 `thunk`；
3. 正常返回：弹出 `P`，返回 `thunk` 的值；
4. 若内部发生 `abort-to-prompt` 且 tag 匹配 `P`：
   - 捕获从 `P` 边界到 abort 点的有界延续 `k`（包含其中的内部 prompt）；
   - 从活跃 prompt 链移除 `P` 及其上的 prompt（内部 prompt 收入 `k`）；
   - 调用 `(handler k value)`；
   - handler 的返回值为 `call-with-prompt` 的结果；若 handler 调用 `(k v)`，
     `k` 将控制转回捕获时的切片并把结果交付给 prompt 的继续部分（即
     `call-with-prompt` 的返回位置）。

`abort-to-prompt`：

- 沿活跃 prompt 链查找 tag；找不到是运行时错误（进入 trap/root 处理）；
- 找到后捕获匹配范围内栈切片和内部 prompt 链，截断活跃栈/prompt 链到 prompt
  边界，再调用 handler。

`k` 是一等 scheme 值（procedure）：

```text
(k v)
  = 中止当前上下文到 k 的 prompt 边界
  + 把 k 捕获的栈切片/prompt 链恢复到活跃世界
  + 把 v 交付到捕获点（abort 表达式的位置）
  + 切片执行完后的结果作为 prompt 边界处的结果返回
```

- **multi-shot**：`k` 可以被调用多次；每次调用都从冻结的捕获数据复制出新的
  活跃栈切片，再次调用不会消耗原 `k`（v1 默认语义）；
- **one-shot 优化**：`call/1cc` 可把 `k` 标记为 one-shot；若实现选择原地复用
  栈段，第二次调用进入 trap。是否启用优化不改变 multi-shot 默认语义；
- 捕获点可以在帧内任意偏移，不要求位于调用边界；恢复按代码侧 `frame-layout`
  与 return-point `live-map` 复制/重建帧，再按 continuation 记录的
  `resume-addr/offset` 跳到精确控制点。

### 1.2 IR/后端操作

scheme core IR 提供显式控制操作（形状最终由 `scheme-core-ir.md` 固定）：

```text
(prompt-push src tag handler)
(prompt-pop  src)
(abort-to-prompt src tag value)
(resume src k value)
(trap src code)
```

- `call-with-prompt` 由 `prompt-push` / 调用 thunk / 正常路径 `prompt-pop` /
  abort handler 分支组成；
- `call/cc` / `call/1cc` 不进入 IR；它们是 prelude 在 `revert-to-root-prompt`
  约定之上的普通 scheme 过程；
- `prompt-push/pop/abort/resume` 是控制边界，不是普通函数调用；emit 展开为
  `scheme-runtime.md` 的段冻结/复制/underflow 恢复序列或 runtime helper 调用；
- 这些操作都是 safepoint 约束点：活着的 `value`/`ptr` 必须在帧槽 home，寄存器
  不是 GC root；捕获/恢复本身使用 raw 地址/偏移，不持有未登记的 scheme 值。

---

## 2. call/cc 如何由有界延续构造

顶层启动时安装一个 **root prompt**（tag 为内部保留值，handler 由 runtime 提供）。
`call/cc` 在 prelude 中按有界延续定义：

```scheme
;; 概念定义，最终形式由 prelude/runtime 约定
(define (call/cc f)
  (abort-to-root-prompt (make-callcc-request f)))
```

root handler 收到匹配到 root prompt 的 `k` 和请求：

```text
root-handler(k, (callcc-request f)):
  ;; f 收到一个 procedure：调用它即以 v 恢复 k
  (let ((v (f (lambda (v) (resume k v)))))
    ;; f 正常返回：让 call/cc 返回 v，并继续 k 之后的程序
    (resume k v))
```

性质：

- `f` 调用 `(k' v)` 时，`resume k v` 将控制交给捕获切片，`f` 当前剩余上下文被
  放弃；这正是 `call/cc` 的逃逸语义；
- `f` 正常返回 `v` 时，`resume k v` 使 `(call/cc f)` 返回 `v` 并继续调用者；
- `k` 是 root prompt 界定的有界延续，捕获了从程序入口/root 到 call/cc 点的
  栈切片、内部 prompt 链和动态状态；多次调用 `k` 等价于 multi-shot call/cc；
- `call/1cc` 使用同一构造，只把 continuation 标记为 one-shot 供运行时优化。

约束：

- 不新增 `callcc`/`nuate` 这类 IR/ABI 原语；底层只有有界延续机制；
- `call/cc` 的语义测试必须覆盖：正常返回、逃逸调用、多次调用、与内部 prompt
  共存、与 trap 的交互；
- 如果 root prompt 被 `call/cc` 捕获并逃逸，内部 prompt 必须随 continuation
  一并保存/恢复，不能丢失。

---

## 3. prompt 链与 continuation 表示

### 3.1 prompt 记录

```scheme
(prompt
  (header ...)       ; GC 对象头 / type=prompt
  (tag value)        ; 匹配用 tag（eq?）
  (handler value)    ; scheme closure
  (parent value)     ; 外层 prompt 记录或 #f
  (seg-pos raw)      ; 边界所在段（活跃时可为段对象/链深度）
  (sfp-off raw))     ; 边界帧的段内偏移（不是绝对栈地址）
```

- prompt 链属于 scheme world 的可变状态，是 GC root 的一部分；
- 边界用 `(seg, sfp-offset)` 表示，保存相对偏移而非可移动/可复制的绝对帧地址，
  以便 continuation 复制段后仍能定位边界；
- prompt 不是栈帧，也不强制成为段边界；它与 `(seg, sfp-offset)` 对应即可；
- 捕获到内层 prompt 时，匹配 prompt 上方的 prompt 记录随栈切片一起收入
  continuation；恢复到新栈后这些内部 prompt 记录重新挂回活跃链。

### 3.2 有界 continuation 对象

```scheme
(delimited-continuation
  (header ...)         ; type=continuation
  (prompt-boundary ...) ; 目标 prompt 的边界描述/内部 prompt 链
  (seg-chain ...)      ; 冻结的栈段链
  (top-off raw)        ; 捕获点在顶层冻结段内的偏移
  (resume-addr raw)    ; 捕获点代码地址（链接期常量，不是堆指针）
  (winders value)      ; 可选：dynamic-wind / 动态状态链（后续阶段）
  (flags ...))         ; multi-shot / one-shot 等
```

- `seg-chain` 参考 Chez continuation 的 `stack/length/clength/link/return-address`
  思想：保存的是捕获范围内的栈切片（不是无条件保存整个程序栈）；
- 捕获/恢复使用代码侧 `frame-layout` 做帧复制、用 return-point/safepoint
  `live-map` 精确重建活槽，`resume-addr` 编码控制恢复点；不携带
  per-instruction 栈映射（live-map 本身是位图，存活信息精确）；
- 目标 prompt 本身不放进 continuation；scope 外部的 prompt 保持在活跃链；
- GC 扫描 continuation 的 `prompt-boundary`、`seg-chain`/内部 prompt 等 GC
  字段；raw 偏移/代码地址不扫描。

---

## 4. 与 trap / 异常 / 动态状态的关系

- `trap` 通过同一套 prompt 搜索/abort 机制截断到最近 prompt：
  - 有 prompt：把 trap 信息作为 abort payload，调用 handler（具体 handler 协议
    由运行时/prelude 约定）；
  - 无 prompt：进入 root/trap 终止路径；
  - 不重置机器 `sp`（scheme ABI 不使用机器栈做 scheme 控制流）。
- 异常系统（`raise`/`guard`/`with-exception-handler`）以后用 prompt 构造；
  v1 只要求 `trap` 路径可用，不要求完整异常层次。
- `dynamic-wind` / `parameterize` 如果实现，其 winders/动态绑定链必须像 Chez
  continuation 一样随 continuation 捕获/恢复（见 continuation 的 `winders`
  字段）；v1 可先只保留字段，不实现完整 `dynamic-wind`。
- `with-continuation-mark` 若以后需要，作为 continuation mark 链附加在帧/世界
  状态上，不改变基础 prompt/abort 协议。

---

## 5. 运行时恢复算法（语义层）

捕获与恢复的精确实现见 `scheme-runtime.md`；语义层保证：

1. `abort-to-prompt` 找到匹配 prompt 后，先固定匹配范围的栈切片（从 prompt 边界
   到当前点），包括切片内 prompt 链；
2. 从活跃世界截断该切片及匹配 prompt，回到 prompt 边界之前的上下文；
3. 调用 handler `(handler k value)`；
4. 恢复 `k` 时把冻结切片复制到活跃栈（multi-shot 每次复制），按各帧
   return-point 的 `live-map`/代码侧 `frame-layout` 恢复活槽，并把 prompt 链
   恢复到切片内对应位置；
5. `resume` 按 `resume-addr` 跳转到捕获点，把值交付到 abort 表达式结果位置；
6. 切片执行结束到达其边界时，结果成为 `call-with-prompt`/`resume` 的结果。

---

## 6. 与 Chez 的对应关系

Chez 没有内建 `call-with-prompt`/`abort-to-prompt` 原语，但它提供了我们需要的
全部机器层机制；本项目在其上增加有界 prompt 协议：

| 本项目 | refs/chez 参考 | 采用方式 |
|---|---|---|
| 堆分配分段栈、SFP 低地址、SFP[0] 返回地址、caller 建帧跳转 | `refs/chez/IMPLEMENTATION.md` “Functions and Calls”；`refs/chez/c/schsig.c` | 采用同一骨架；scheme 帧头压缩为 2 字（返回地址 + 父帧偏移），无 layout 指针 |
| 栈溢出切分/复制、underflow 入口、`nuate` 恢复 | `refs/chez/c/schsig.c` `S_overflow`/`split`；`refs/chez/s/cpnanopass.ss` `nuate-help`/`callcc` | 采用；有界捕获只切分到 prompt 边界 |
| continuation 记录保存 `stack/length/clength/link/return-address` | `refs/chez/s/cmacros.ss` continuation 结构；`refs/chez/s/cpnanopass.ss` `reify-cc-help` | 采用段链+长度+偏移思想，增加 prompt 边界 |
| one-shot / multi-shot 标记与缓存栈 | `refs/chez/s/cmacros.ss` `shot-1-shot-flag`/`stack-cache`；`nuate-help` | v1 默认 multi-shot 复制；one-shot 作为优化 |
| 栈段 GC 扫描/复制 | `refs/chez/c/gc.c` `copy_stack`；`refs/chez/s/mkgc.ss` `trace-stack` | 采用堆上段对象 + per-return-point `live-map` 精确扫描；段 immobile 方案按 `scheme-gc.md` |
| `winders`/`attachments` 随 continuation 保存 | `refs/chez/s/cmacros.ss` continuation 字段 | 保留 `winders` 扩展位，后续实现 |
| 栈复制式 capture/resume 的朴素语义参照 | `refs/chibi-scheme/vm.c` `sexp_save_stack`/`sexp_restore_stack`/`SEXP_OP_CALLCC`/`SEXP_OP_RESUMECC` | 作为 delimited capture/abort/resume 的语义 oracle/早期参考；最终用 Chez 段切片 |
| `dynamic-wind` 点链/travel 算法 | `refs/chibi-scheme/lib/init-7.scm` `%make-point`/`%dk`/`travel-to-point!` | 参考 prelude 的 winder 链实现，适配 prompt/continuation |
| 异常 handler/protect 的 continuation 构造 | `refs/chibi-scheme/lib/init-7.scm` `with-exception-handler`/`protect` | 参考后续异常/prelude 实现；v1 先做 trap |

不照搬 Chez 的部分：

- 不引入 C ABI/FFI、`setjmp/longjmp`、C 栈；
- Chez 的 per-return-point `rp-header`/live mask **直接采用**：本项目 v1 在代码侧
  发射 per-safepoint/return-point `live-map` + `frame-layout`，配合
  `resume-addr/offset` 做精确捕获/恢复；帧内不存 layout 指针；
- Chez 的分代/dirty-card GC 不是 v1 目标；GC 的 semispace copying 设计见
  `scheme-gc.md`。

---

## 7. 不变量（控制）

| ID | 不变量 |
|---|---|
| SC-C1 | 基础控制原语是 delimited continuation：prompt 建立边界，abort 捕获到匹配 prompt，resume 恢复捕获切片；不把无界 call/cc 作为 IR/ABI 原语 |
| SC-C2 | `call/cc`/`call/1cc` 在 prelude/运行时由 delimited continuation + root prompt 构造；底层 IR 不出现 callcc/nuate 专用原语 |
| SC-C3 | 捕获点由 `(live-map/frame-layout, resume-addr/offset)` 精确描述，不要求位于帧边界，不携带 per-instruction 栈映射；恢复按 live-map 精确重建活槽 |
| SC-C4 | 捕获切片包含其内部 prompt 链；abort/resume 必须一致地截断/恢复 prompt 链，root prompt 与内部 prompt 不丢失 |
| SC-C5 | 有界 continuation 默认 multi-shot：每次调用复制冻结切片；one-shot 只作为显式优化并需 trap 检测 |
| SC-C6 | prompt 边界/continuation 保存段内偏移与代码地址，不保存可移动堆对象的裸地址 |
| SC-C7 | trap 走 prompt/abort 机制；无 prompt 时进入 root 终止路径；不使用机器 `sp` 重置 |
| SC-C8 | 控制捕获/恢复点是 safepoint 约束点：活值在 home 帧槽，寄存器不是 GC root |
| SC-C9 | 运行时栈段/帧/capture/restore/GC 扫描遵循 `scheme-runtime.md` 的 Chez 借鉴方案 |
