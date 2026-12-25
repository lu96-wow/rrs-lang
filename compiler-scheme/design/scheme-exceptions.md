# Scheme 异常与条件系统设计（E 阶段）

> 状态：设计基线（已确认）。采用 **Racket 风格 condition/异常模型 + R7RS-small
> 精简兼容面**，并把语言级异常、runtime contract trap、硬件/微内核 fault 严格分层。
>
> **实施顺序**：先完成基础数据类型（char/string/symbol/vector/bytevector/hash 等，
> 以及基本相等/哈希/打印/字面量支持），再按本文 E1–E4 落地异常系统。条件对象的
> message/irritants、扩展字段、Racket 风格属性表和调试输出都依赖这些基础对象；
> 在这些类型稳定之前，不用临时占位结构固化 exn/condition 的对外语义。
>
> 相关文档：`scheme-continuation.md`、`scheme-abi.md`、`scheme-gc.md`、
> `scheme-srt.md`、`scheme-compiler.md`、`r7rs-frontend.md`、`scheme-world.md`。

## 0. 目标、范围与固定决策

### 0.1 目标

- 提供 Racket 风格的条件对象和异常接口：`exn` 类型层次、`with-handlers`、
  `raise`/`raise-continuable`、`exn-*` 访问器、基础构造器与谓词；
- 提供 R7RS-small 兼容面：`raise`、`raise-continuable`、`with-exception-handler`、
  `guard`、`error`、`error-object?`/`error-object-message`/`error-object-irritants`、
  `read-error?`、`file-error?`；
- 与现有定界延续/prompt/winder/frame marks/GC 完整协作：handler 链属于 continuation
  动态状态，可被捕获、恢复、拼接和丢弃；
- 为裸机微内核保留清晰边界：语言异常是纯语言机制；硬件 fault、IRQ、capability/syscall
  错误走平台/内核接口，不直接对 Scheme 栈做异常 unwind；
- 把 R7RS 中需要系统支持的部分隔离到 Platform/Runtime Interface（PAL）和可选库
  adapter，核心语言不依赖 UART、文件、时钟或进程。

### 0.2 非目标（第一版）

- 不实现完整 Racket `prop:`/struct condition 属性系统、任意的条件组合
  （`make-condition`/property 合成）和所有 `exn:fail:*` 子类；
- 不实现完整的 Racket `raise-argument-error` 系列消息格式化；先提供核心构造器，
  其余按需补齐；
- 不实现 `exn:break`、threads、places 相关异常；
- 不把硬件 fault 映射成普通 `guard` 可捕获异常；
- 不在异常系统里引入任何系统调用。

### 0.3 已确认决策

1. **语义基线**：底层 `raise`/`raise-continuable`/`with-exception-handler` 按 R7RS
   精确动态环境语义；高层 `with-handlers` 按 Racket 语义（先展开动态 extent，再匹配
   predicate/handler）。
2. **对象模型**：v1 使用内建 `exn` 对象（type 22）承载 Racket/R7RS 条件；保留
   `kind/flags` 层次和 `extra` 扩展字段，后续 record/struct 系统落地后再统一到可扩展
   condition 类型/属性。
3. **handler 链**：使用现有 `ctx.current_exception` 动态根和 Scheme list 链；
   prompt/continuation 复用保留 value 槽保存入口/相对 handler 链，不扩大现有 160B
   context 或 80B continuation 固定头。
4. **分层**：语言异常可 catchable；runtime 状态损坏保持 fatal/panic；内核 fault
   是平台事件。
5. **系统依赖隔离**：`(scheme base)`/控制/异常是纯语言核心；端口基于抽象 byte
   source/sink；文件/时钟/进程等走 PAL/能力服务 adapters，裸机 v1 可返回
   `exn:fail:unsupported` 或不提供相应可选库。

### 0.4 前置基础类型（先于 E1）

异常设计可以独立冻结，但实现排在以下基础数据类型之后：

| 基础类型 | 现有 ABI 状态 | 异常系统依赖点 |
|---|---|---|
| `char` | tag `010` 已有 | 字符串/字符字面量、诊断文本 |
| `utf-string` / `utf-string-zero` | type 2/3 已在 ABI 表 | `error` message、`exn-message`、R7RS 兼容 |
| `symbol` | 运行期现为 interned id 立即数（tag `101`），type 4 预留 | `who`、消息中的符号、打印、哈希键 |
| `vector` | type 5 已在 ABI 表 | 批次数据、条件扩展字段/测试辅助 |
| `bytevector` | type 6 已在 ABI 表 | byte 端口、hash/序列化基础 |
| `hash` / `hash-storage` | type 16/17 预留占位 | condition 属性/扩展表、库数据结构和 kernel 对象 |
| `pair` / list | type 1 已落地 | irritants、handler 链、alist 扩展字段 |

基础类型阶段至少应保证：

- 字面量读取与打印（string/char/symbol/vector/bytevector）；
- 基础构造/访问/修改操作与 `equal?`/`eqv?`/`eq?` 语义；
- hash 的精确/`equal?` 键模式（至少 `equal?`/`eq?` 之一明确并稳定）；
- GC 精确扫描（vector/hash 的 value 槽，string/bytevector raw 字节）；
- 与现有 values/mark-set 动态 size 分配和 type-desc 连续表约定一致。

在这些类型落地后，本文中的 `message`/`who`/`extra` 使用正式对象，而不是占位编码。

---

## 1. 三层错误模型

### 1.1 语言级 condition / exception（A 层）

- 由 Scheme 代码或编译器在安全 Scheme 调用边界产生；
- 被 `raise` 的值可以是任意 Scheme 值；`error` 产生 `exn` 对象；
- 处理器按动态 handler 链分派；
- 与 `dynamic-wind`、`call/cc`、prompt/abort、composable continuation 正常交互；
- 纯语言机制，不依赖平台服务。

### 1.2 Runtime contract error / trap（B 层）

例如 arity 错误、单值上下文收到 values bundle、values/mark-set 下标越界、
无匹配 prompt tag、除零等。

- 可恢复的契约错误最终转成可捕获的 `exn:fail:contract*` 条件；
- 转换必须发生在有合法 Scheme 帧和正确 `gc_info` 的位置；
- GC/栈/ABI/snapshot 结构损坏保持 panic，不可捕获。

### 1.3 硬件 / 微内核 fault 与事件（C 层）

例如页错误、非法指令、对齐错误、非法 capability、timer/设备中断、trap/系统调用。

- **不是 Scheme 异常**；
- trap 入口保存机器上下文并切换到 runtime/kernel 栈；
- 用户任务 fault 作为 fault 事件/IPC 交给 fault handler/pager 或终止/重启任务；
- 内核 API 错误通过显式状态/错误码返回，由上层 Scheme 库决定是否转为条件；
- 内核 invariant 破坏直接 panic。

核心原则：

```text
语言异常：   同一任务内，合法 Scheme 栈边界上的非局部控制流
runtime trap：安全边界上可恢复 -> condition；状态损坏 -> panic
硬件 fault： 内核事件/任务生命周期，不直接 Scheme unwind
```

---

## 2. R7RS 核心语义

### 2.1 动态 handler 链

`with-exception-handler` 安装动态 handler 节点：

```text
chain = null | (handler . outer-chain)
```

调用 handler 的规则：

- handler 在 `raise` 的同一个动态环境中运行；
- 调用期间当前 handler 临时变为 `outer-chain`；
- handler 内再次 `raise` 交给外层 handler；
- handler 调用前**不展开栈、不执行 `dynamic-wind` 的 `after`**；
- 只有 handler 自己通过 continuation/`guard` 逃逸时，才由 continuation 转移
  执行 winder 的 after/before。

### 2.2 `raise`

`(raise obj)` 是 non-continuable：

1. 取 `chain` 当前链；若为空则进入顶层 uncaught 处理；
2. 取 `handler = car(chain)`、`parent = cdr(chain)`；
3. `%set-current-exception! parent`；
4. 调用 `handler(obj)`；
5. 若 handler 正常返回，则在 handler 的动态环境（当前 handler 已是 parent）中
   向外层抛 secondary exception：
   `raise (secondary-exn -- "exception handler returned")`；
6. 若 handler 逃逸，continuation 恢复会按 captured handler chain 恢复动态状态，
   无需手工恢复。

### 2.3 `raise-continuable`

`(raise-continuable obj)`：

1. 记录原 `chain`；
2. 临时把当前 handler 切成 parent；
3. 调用 `handler(obj)`；
4. 若 handler 正常返回，恢复 `%set-current-exception! chain`，并把 handler 的结果
   （零/单/多值 bundle）作为 `raise-continuable` 的结果返回；
5. 若 handler 逃逸，由 continuation 机制处理。

### 2.4 `with-exception-handler`

概念实现（放在受信模块中，避免用户模块单值检查误伤 values bundle）：

```text
old = %get-current-exception
%set-current-exception! (cons handler old)
result = thunk()                 ; 多值透传
%set-current-exception! old
result
```

若 thunk 逃逸，由 continuation 恢复正确链。

### 2.5 `guard`

`guard` 按 R7RS 语义实现为宏/受信展开，采用双 continuation：

```text
guard-k   : 逃逸回 guard 调用的动态环境，用于匹配子句返回值
handler-k : 无匹配时回到原 raise 的动态环境，恢复向外层 handler 重抛
```

流程：

1. 取得 `guard-k`；
2. 在 `body` 外安装临时 handler；
3. 异常发生时，handler 内部取得 `handler-k`：
   - 通过 `guard-k` 回到 `guard` 的动态环境；
   - 在 guard 动态环境内按 `cond` 规则测试 clause；
   - 匹配成功则把结果（支持多值）送回 `guard` 调用点；
   - 全部不匹配则通过 `handler-k` 回到原 raise 动态环境，再用当前（已切到外层的）
      handler 重抛；
4. `body` 正常返回时也通过 `guard-k` 返回，支持多值；
5. 匹配 clause 后的逃逸正常触发 `dynamic-wind` 的 after。

实现时必须验证 clause 求值动态环境、无匹配重抛环境、多值透传、handler 链恢复。

---

## 3. Racket 风格 `with-handlers`

### 3.1 固定语义

Racket 实测语义（作为验收基准）：

```racket
(with-handlers ([pred handler])
  (dynamic-wind before body after))
```

异常时观察顺序：

```text
before -> body -> after -> pred -> handler
```

即：

- 先逃逸到 `with-handlers` 边界，完成栈展开和 winder 转移；
- 然后在 `with-handlers` 的 tail position 依次求 predicate；
- 第一个匹配的 handler 在 `with-handlers` 的 tail position 调用；
- 没有匹配时，异常继续交给外层 handler。

`with-handlers` 必须接受任意 raised value（不只是 exn）；predicate 接收该值。

### 3.2 实现方式

基于现有 prompt/abort/escape continuation：

1. `with-handlers` 建立自己的捕获边界（可使用内部 exception prompt tag +
   唯一/嵌套识别，或等价 continuation 捕获）；
2. 在动态 handler 链安装内部 handler；
3. 内部 handler 收到 condition 后不直接调用 user predicate，而是 escape/abort 到
   `with-handlers` 边界；
4. 边界重新进入后已离开 body 动态 extent（已跑 after）；
5. 依次求 predicate；匹配则 tail-call user handler；
6. 全不匹配则用外层 handler 重新 `raise`。

注意：

- 不能把 `with-handlers` 简化成底层同栈 handler，否则 `after` 会在 predicate/handler
  之后执行，与 Racket 语义不符；
- 现有 `call-with-continuation-prompt`/`abort-current-continuation` 已具备实现基础；
- 若内部边界需要穿过用户 prompt，需要明确 prompt tag/barrier 组合规则并写测试。

### 3.3 `with-handlers*`、`call-with-exception-handler`

- `with-handlers*`、`call-with-exception-handler`、Racket 的 `raise` 与 R7RS
  `raise-continuable` 交叉语义在 E3 按 Racket 权威文档补齐；
- 第一版先保证 `with-handlers`、`raise`、`raise-continuable`、
  `with-exception-handler`、`guard` 闭环；
- 不把未确认的 Racket 边界行为提前固化到 ABI/宏接口。

---

## 4. Condition / `exn` 对象设计

### 4.1 v1 内建 `exn` 对象（type 22）

在基础类型落地后，使用 type 22 作为内建 `exn` 对象；布局：

```text
type = 22 (exn), 可搬堆对象, size = 64
+0   header
+8   kind/flags          raw：错误类别/继承位（不扫描）
+16  message            value：utf-string / utf-string-zero / #f
+24  irritants          value：list / null
+32  continuation-marks value：mark-set (type 21) / #f
+40  who/srcloc         value：symbol / string / pair / #f
+48  extra              value：扩展字段（alist/list/hash/vector）/ null
+56  reserved           value：保留（后续 condition 合成/属性）
```

- GC 扫描 `+16..+56` 全部 value 槽；`+8` 为 raw；
- 需要新增 `exn` type descriptor、连续表项与 `sc_gc_scan_exn`（或通用布局扫描）；
- `exn` 是不可变条件对象：公开不提供字段修改接口；构造器生成新对象。

### 4.2 `kind/flags` 层次

v1 用 raw 位/编号表示继承关系，谓词检查位集合：

```text
exn
  exn:fail
    exn:fail:contract
      exn:fail:contract:arity
      exn:fail:contract:result-arity
      exn:fail:contract:type
      exn:fail:contract:range
      exn:fail:contract:continuation
    exn:fail:read
    exn:fail:filesystem
    exn:fail:unsupported
    exn:fail:resource
    exn:fail:capability       ; 可选：能力服务错误
```

- `exn?` 对任意 `exn` 对象为真；
- `exn:fail?` 对 fail 层次为真；
- `exn:fail:contract?` 覆盖所有契约错误；
- R7RS `read-error?` / `file-error?` 分别查 read/filesystem 位；
- 后续 record/struct/properties 落地后，可以保持这些谓词作为兼容视图，底层增加
  用户自定义 condition/struct 支持。

### 4.3 Racket / R7RS 公开接口

**Racket 风格（E2/E3 导出）：**

```scheme
exn? exn:fail? exn:fail:contract? exn:fail:contract:arity?
exn-message exn-irritants exn-continuation-marks exn-srcloc
;; 构造器/辅助（按需）
exn:fail exn:fail:contract exn:fail:read
exn:fail:filesystem exn:fail:unsupported
raise-user-error
```

**R7RS 兼容面（E2 导出）：**

```scheme
raise raise-continuable with-exception-handler guard
error
error-object? error-object-message error-object-irritants
read-error? file-error?
```

映射：

- `error` 构造 `exn:fail` 并 `raise`；
- `error-object?` 对 `exn:fail`（或带 message/irritants 的条件）为真；
- `error-object-message` -> `exn-message`；
- `error-object-irritants` -> `exn-irritants`；
- `(error msg irritant ...)` 要求 `msg` 为字符串；在基础字符串落地后直接使用正式
  `utf-string`/`utf-string-zero`。

### 4.4 `exn-continuation-marks`

- 复用 type 21 `mark-set`；
- `error`/高层构造器可捕获当前 continuation marks
  （通过现有 `%current-marks-bundle default-continuation-prompt-tag`）；
- 第一版允许 E1/E2 先存 `#f`，E3 补齐自动捕获与测试；
- 捕获 marks 会分配 mark-set，构造/raise 时必须在正常 Scheme 帧里保持 GC 可达；
- 不要求对任意 `(raise v)` 的非 exn 值额外封装。

### 4.5 扩展性

- `extra` 第一阶段可放 alist（key/value list）或 hash；
- 需要附加结构化信息（例如 capability/操作/错误码）时，可按约定 key 放入 `extra`；
- 等 record/struct/properties 系统落地后，再评估：
  - 是否把 `exn` 改为基于 record 的实现；
  - 是否支持 `condition` 组合和 `prop:exn`;
  - 保持现有谓词/访问器兼容。

---

## 5. Handler 链与现有 ABI / Continuation 的衔接

### 5.1 现有预留槽

当前 ABI 已提供给异常系统使用的槽，不需要扩大固定头：

```text
ctx +104  current_exception      ; 当前 handler 链头，GC 已扫描，boot 初始化为 null
ctx +112  current_parameters     ; 保留给后续 parameterize，不在本阶段使用
prompt +48 reserved_value        ; 用作 entry_exception_handlers
continuation +72 reserved_state  ; 用作相对/full exception handler 链
```

检查约束：

- `ctx.current_exception` 已在 GC context 根列表中 copy-forward；
- prompt `+48` 与 continuation `+72` 已是 value 字段并已扫描；
- 新增 handler 链节点如果使用 Scheme list/pair，无需新 type 或 GC scanner；
- 若未来 handler node 需要更多元数据，再升级为 typed handler node 并增加 scanner。

### 5.2 Handler 链表示

v1 推荐：

```text
handler-chain := null | (cons handler parent-chain)
```

- `handler`：可调用闭包（R7RS handler 或 `with-handlers` 内部 escape handler）；
- `parent-chain`：外层链；
- 链节点不可变，共享尾链；
- GC 按普通 pair 扫描。

### 5.3 低层原语（内部 `%`）

```scheme
%get-current-exception
%set-current-exception!
%make-exn            ; kind/message/irritants/marks/who/extra
%exn-kind
%exn-kind?
%exn-message
%exn-irritants
%exn-continuation-marks
%exn-who
%exn-extra
```

- 链操作本身可由受信 Scheme 层用 `cons`/`car`/`cdr` 组合；
- 视 emitter 需要，可把 `%get/set-current-exception!` 作为与
  `%get/set-current-winders!` 同类的动态状态原语实现；
- 单值上下文检查对受信 control/exception 模块豁免；公开 API 层负责在用户单值
  上下文边界使用 `%single-value`。

### 5.4 Continuation 动态状态规则

与 prompt/winder 完全对称：

- **prompt 安装**：
  - 创建 prompt 时把当前 handler 链存入 prompt `+48` 作为
    `entry_exception_handlers`；
- **delimited capture**：
  - 找到匹配边界 prompt P；
  - 当前 handler 链中高于 `P.entry_exception_handlers` 的部分是相对 handler 链；
  - 把相对链 clone 为 parent=null 的链存入 continuation `+72`；
  - 边界以下的外层 handler 不进入 slice；
- **abort 到 prompt P**：
  - `%set-current-exception! P.entry_exception_handlers`；
  - barrier 之上帧内安装的 handler 随帧丢弃；
- **delimited / call/cc apply**：
  - 目标 base = 目标 prompt 的 `entry_exception_handlers`；
  - 把捕获的相对 handler 链 splice 到 base 上；
  - 安装到 `ctx.current_exception`；
- **composable apply**：
  - 目标 base = 当前上下文的 handler 链；
  - 把捕获的相对链 splice 到当前链上；
- **full capture / resume fallback**：
  - 保存/恢复完整 handler 链（存在 `+72`，prompt 边界为 null）；
- **GC**：
  - handler 链节点和 prompt/continuation 槽中的链指针都由现有 value 扫描或 pair
    扫描更新；
  - clone/splice 可能分配，必须在已有 Scheme 栈帧中执行并保持中间对象 GC 可达。

### 5.5 Handler 链与 `dynamic-wind`

- `with-exception-handler` 安装/卸载本身不触发 winder 转移；
- 底层 `raise`/`raise-continuable` 调用 handler 时不展开栈；
- `guard` 匹配后通过 continuation 逃逸时，由 continuation apply 路径执行 winder
  转移；
- `with-handlers` 通过 prompt/abort 逃逸时，由 abort 路径执行
  current winders -> prompt 入场 winders 的转移，再匹配/调用 handler；
- handler 内再次 `raise` 或执行 continuation 跳转时，以已更新的 handler 链/
  winder 链继续。

---

## 6. Runtime contract error 与 trap 迁移

### 6.1 现有 exit 映射

| 当前 trap / exit | 目标语义 |
|---|---|
| `abi-exit-type` (1) | 类型契约错误 -> `exn:fail:contract:type`（可恢复时） |
| `abi-exit-arity` (13) | `exn:fail:contract:arity` |
| `abi-exit-arithmetic-overflow` (3?) | 数值/资源错误，待数值塔设计确认 |
| `abi-exit-alloc-exhausted` | 第一版仍 panic；后续可分任务资源条件 |
| `abi-exit-heap-corrupt` / invalid tag | 永远 panic/fatal |
| `abi-exit-no-prompt` (19) | `exn:fail:contract:continuation` 或同类契约条件 |
| `abi-exit-result-arity` (20) | `exn:fail:contract:result-arity` |
| values-ref/mark-set-ref 越界 (12) | `exn:fail:contract:range` |
| 无 handler 捕获的异常 | 顶层 uncaught 处理（debug 输出 + task-exit 非零） |

### 6.2 安全转换规则

- 不在 srt runtime helper、trap entry、interrupt 上下文直接调用 Scheme `raise`；
- runtime helper 发现错误时返回状态/错误码；
- 在已回到合法 Scheme 帧、具有正确 `gc_info` 和 `live_mask` 的边界构造 exn 并
  `raise`；
- 若错误由编译器生成的检查指令发现（如 arity/result-arity），需要保证失败路径有
  合法调用/帧元数据，或调用受信 Scheme 慢路径 helper；
- `raise` 构造 exn 可能触发 GC，handler 链/condition/参数必须在 Scheme frame 槽中
  GC 可达。

### 6.3 永远保持 fatal 的情况

- GC scanner/live_mask/type descriptor 损坏；
- stack segment/snapshot/cut 元数据损坏；
- code/frame ABI 损坏；
- runtime/GC stack 重入错误；
- 内核 invariant 破坏；
- 在中断/trap 上下文检测到的损坏状态。

---

## 7. 裸机 / 微内核平台边界

### 7.1 Platform/Runtime Interface（PAL）

语言核心只认识抽象接口，不认识 UART、磁盘或进程表。第一版 PAL 最小集合：

```text
memory:
  mem-grow / page-alloc          ; 后续接微内核内存管理
console:
  console-byte-sink              ; 当前写 placeholder UART
debug:
  panic-byte-write               ; 最小无分配 polled debug 输出
lifecycle:
  task-exit / emergency-exit     ; 当前 halt/reset/QEMU exit，后续 task 退出
time:
  monotonic-tick                 ; 可选；无硬件时钟时 stub
trap/event:
  trap-entry / fault-delivery    ; 后续内核入口
ipc/capability:
  capability-invoke              ; 后续微内核服务
```

### 7.2 R7RS 系统相关库策略

- `(scheme base)` / 控制 / 异常：纯语言核心，完整可用；
- `(scheme write)` / `(scheme read)`：建立在抽象 byte source/sink 和内存端口上；
  console output port 通过 adapter 接 `console-byte-sink`；
- `(scheme file)`：依赖文件系统 capability 服务；裸机 v1：
  - 不提供该库，或
  - 提供接口但调用返回 `exn:fail:unsupported`；
- `(scheme time)`：接 `monotonic-tick`；无时钟时 stub 或 unsupported；
- `(scheme process-context)`：`exit`/`emergency-exit` 接 PAL `task-exit`；
  `command-line` 接启动参数或空 list；
- `(scheme load)` / `(scheme repl)` / `interaction-environment`：后置；
- `features` / `cond-expand` 必须如实声明可用库，不假装支持 POSIX。

### 7.3 硬件 fault / IRQ / syscall / capability

- trap 入口保存最小机器上下文（PC/寄存器/cause/sp）；
- 立即切换到 runtime/kernel 栈，禁止在中断/trap 栈上跑 Scheme handler、分配或 GC；
- 分类处理：
  - 内核 invariant 破坏 -> panic（无 GC 的 debug sink）；
  - 用户任务 fault -> 挂起任务，发 fault 事件/IPC 给 fault handler/pager，或终止/
    重启；
  - 页错误有 pager -> 请求映射并恢复原指令，或终止；
  - timer/设备 IRQ -> 非分配短处理 + 延迟事件；
  - syscall/capability invoke -> 显式状态/结果或 IPC 回复；
- 用户态 Scheme 库可把内核错误码转换成条件（如 `exn:fail:capability` /
  `exn:fail:contract`），但这是上层协议映射，不是内核 unwind Scheme 栈；
- `panic`/uncaught 顶层输出通过最小 debug sink，不依赖 port/GC/allocator。

---

## 8. 模块与公开 API 面

- 受信运行时实现：
  - 新增受信异常/控制实现（可放入 `(scheme control)` 或独立受信模块，默认编译）；
  - 该模块豁免用户单值检查，负责 handler 链、`raise`/`raise-continuable`、
    `with-exception-handler`、`guard` 底层组合、多值透传；
- `(scheme base)` facade：
  - 暴露 R7RS 标准名：`raise`、`raise-continuable`、
    `with-exception-handler`、`guard`、`error`、`error-object?`、
    `error-object-message`、`error-object-irritants`、`read-error?`、`file-error?`；
- Racket 风格扩展名：
  - `with-handlers`、`exn?`、`exn:fail?`、`exn:fail:contract?`、
    `exn-message`、`exn-irritants`、`exn-continuation-marks`、`exn-srcloc`、
    基础 `exn:fail*` 构造器/谓词；
  - 可按项目模块策略放入默认可见扩展或单独 `(scheme exn)`/内部库，但必须与 R7RS
    名称无冲突且解析器/模块投影能稳定处理；
- 默认语法宏：
  - `guard`、`with-handlers`（必要时 `with-handlers*`）可放在默认语法或 base
    facade 展开；宏展开只生成受信原语调用和普通 lambda/continuation 组合；
- 所有新增原语同步更新：
  - `compiler-scheme/abi/scheme.rkt` / `runtime/srt/abi.srt`；
  - `parse.rkt` 原语 arity、effects、lower-lir/emitter/GC scanner；
  - `design/scheme-abi.md`、`scheme-gc.md`、`scheme-srt.md`、`r7rs-frontend.md`。

---

## 9. 实施阶段与验收

### E1：条件对象 + handler 链核心

- 新增 type 22 `exn` 布局、descriptor、GC scanner（依赖基础类型先行）；
- 接入 `ctx.current_exception`、prompt `entry_exception_handlers`、continuation
  相对/full handler 链；
- 实现动态状态原语与 `%make-exn`/accessors；
- 实现 `raise`、`raise-continuable`、`with-exception-handler`；
- GC/capture/restore/abort/compose 对 handler 链的正确处理；
- 测试：
  - handler 同动态环境，`dynamic-wind after` 不提前；
  - handler 返回触发 secondary exception；
  - `raise-continuable` 返回值/多值；
  - 嵌套 handler 外层链；
  - continuation 捕获/恢复/abort/composable 后 handler 链正确；
  - GC 压力下 handler 链与 exn 存活/搬移。

### E2：R7RS 兼容面 + `guard`

- `guard` 双 continuation 实现；
- `error`、`error-object?`/message/irritants、`read-error?`、`file-error?`；
- R7RS 测试：clause 动态环境、无匹配重抛、多值、与 `dynamic-wind`/
  `call/cc`/prompt 组合。

### E3：Racket 风格层

- `with-handlers` 基于 prompt/abort 的“先展开再匹配/handler”语义；
- `exn` 谓词/访问器、基础构造器/辅助；
- `exn-continuation-marks` 自动捕获与测试；
- 验证顺序 `before -> body -> after -> pred -> handler`、无匹配传播、tail position、
  任意 raised value、多值 handler 结果。

### E4：Trap 迁移与平台隔离

- 逐步把 arity/result-arity/range/no-prompt 等从 fatal exit 改成安全边界 condition；
- 顶层 uncaught 处理；
- PAL 最小接口、console byte sink、panic debug sink、task-exit；
- 可选库 unsupported/能力 adapter 策略与 `cond-expand`/`features` 测试；
- 保持损坏类 fatal 的负例测试。

### 测试矩阵补充

- host 侧 module/宏展开/语法测试；
- QEMU 正例/负例：catchable condition vs fatal exit；
- 跨段/深栈/GC 搬移中的 raise/handler/guard/with-handlers；
- 与 continuation marks、winders、prompt tags、composable continuations 的组合；
- 失败路径不得误扫/误恢复栈或泄漏 handler 链。

---

## 10. 不变量

1. 语言异常只在合法 Scheme 调用边界构造/分派；不在 srt helper、trap entry、
   IRQ 上下文执行 Scheme `raise`；
2. 底层 `raise`/`raise-continuable`/`with-exception-handler` 不提前展开栈或执行
   winder after；高层 `with-handlers` 按 Racket 语义先展开再匹配；
3. handler 链是 continuation 动态状态的一部分：capture/abort/apply/compose 必须
   克隆/拼接/恢复相对链，不泄漏外边界 handler 到 slice，也不覆盖目标外层链；
4. `exn` 所有 value 槽被 GC 精确扫描，raw kind/flags 不扫描；handler 链节点通过
   现有 pair/value 扫描保持可达；
5. 内核 fault/IRQ 不映射成普通 `guard` 异常；状态损坏绝不异常恢复；
6. R7RS 系统相关库通过 PAL/能力 adapter 接入，语言核心不直接访问 UART/文件/
   时钟/进程；
7. 本文实现以基础数据类型（string/symbol/vector/bytevector/hash 等）稳定为前提，
   不把临时占位实现固化为对外条件对象语义。
