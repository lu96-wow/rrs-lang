# scheme-runtime 低层子集与 scheme 自举运行时设计

> 状态：最终设计基线（已按本设计重构 scheme 后端：GC 运行时由
> `lang-lib/scheme-runtime/*.sr` 用 scheme-runtime 编写并由 scheme 编译器编译，
> emitter 只保留 boot/trap/stack/alloc-entry trampoline）。
> 方案 ABI 见 `design/scheme-abi.md`，GC 元数据见 `design/scheme-gc.md`；
> rt 独立世界见 `design/rt-world.md` / `design/rt-abi.md`。
> 本文定义 scheme 世界内部的低层语言、运行时实现边界、编译流水线与不变量。

## 0. 定位与总体架构

rt 与 scheme 保持完全分离：rt 不理解 scheme 的 tagged value、24B 帧头、
`gc_info`、semispace、continuation，scheme 的 GC 也不通过 `rt-interface` 或 rt
运行时实现。scheme 世界内部采用两层：

```text
scheme 用户语言
  tagged value / closure / GC / continuation / 安全原语
        │
        ▼  同一个 scheme 编译器 / 同一个镜像
scheme-runtime 低层语言
  raw u64 / 显式内存 / external label / 固定寄存器 intrinsic
  无 GC、无自动分配、无 safepoint、无 closure
        │
        ▼
scheme emitter 保留的极小机器 trampoline
  boot / finish / halt / trap / stack overflow-underflow
  alloc slow-stub 入口 / call-tailcall 建帧模板
        │
        ▼
flat image: code + rodata metadata + data + bss + scheme heap + stack arena
```

类比 Mezzano：上层 Lisp 与底层运行时使用同一语言世界，底层依赖内建低层原语与
少量机器入口；我们的对应物是 **scheme 用户语言 + scheme-runtime 低层子集 +
后端机器 trampoline**，而不是再引入第三门语言。

设计原则：

1. **rt/scheme 语义分离**：rt 只通过 `rt-interface` 给 scheme 侧 FFI wrapper
   使用；scheme-runtime 是 scheme 世界的私有低层层，不进入 rt。
2. **ABI 单一来源**：所有 frame/context/gc_info/type_desc/trap/exit 常量来自
   `compiler/abi/scheme.rkt`；runtime 源码不手写偏移魔数。
3. **完整重构而非临时旁路**：GC 扫描/复制/Cheney/根扫描全部用 scheme-runtime
   实现；`backend/scheme/gc.rkt` 这类“在 Racket 里拼 GC 汇编”的实现被删除；
   emitter 只保留必须精确控制机器状态的入口模板。
4. **runtime 帧不进入 GC 扫描**：GC helper 从 caller frame 开始扫；helper 自身
   及其 runtime 子调用帧位于根链之外，不产生、不消费 scheme live-mask。

---

## 1. 世界与模块边界

### 1.1 模块语言

- 用户模块：`(module <path> scheme ...)`。
- 运行时模块：`(module <path> scheme-runtime ...)`。

`scheme-runtime` 是有独立 reader policy 与 parser 的低层方言：

- 不走用户宏系统/默认语法模块注入；语法是固定的核心形式集合，保证运行时代码
  可审计、确定性、无宏阶段依赖；
- 模块顶层只允许：

```scheme
(module <path> scheme-runtime
  (require <path> ...)              ; 仅 scheme-runtime 模块依赖
  (provide <name> ...)              ; 导出 raw helper 入口/标签名
  (define-raw-global <name>)        ; bss 中 8B raw 全局槽，不进入 GC roots
  (define (<name> <param> ...) body ...))
```

- 顶层函数只有 `define`；函数名即链接标签（同时函数入口仍可用
  compiler 内部 `sc_entry_<id>` 标签，emitter 额外发射同名 alias label）。
- `require/provide` 只解析 scheme-runtime 模块之间的 raw 依赖，不参与 scheme
  用户模块 `require`；runtime 模块由编译器作为内置运行时库统一加载/链接。
- runtime 模块集合由 `lang-lib/scheme-runtime/*.sr` 提供，当前为 `gc.sr`；
  将来 continuation/stack/runtime-support 等可继续拆模块。

### 1.2 与 rt 的隔离

- `scheme-runtime` 编译器不消费 `rt-interface`，也不产生 `rt-interface`；
- rt 的 16B 帧、rt 全局/bss、rt inline asm 语义与 scheme-runtime 无共享；
- 两者只共享宿主机器的编码/镜像/layout 基础设施（`backend/rv64/`）；
- scheme 镜像中运行时代码与用户 scheme 代码一起链接，但语言/ABI 语义仍属
  scheme 世界。

---

## 2. 值模型与执行模型

### 2.1 raw 值与内存

- scheme-runtime 中所有值都是 **64-bit raw word**（`u64` 视图），不是 tagged
  scheme value；
- 整数常量按 64-bit 模 2^64 处理；`#t/#f` 仅作为 1/0 语法糖；
- 比较返回 0/1；`if`/`while` 条件非 0 为真；
- 所有算术/位运算/内存访问是显式 raw 语义：无隐式转换、无自动 trap、无
  运行期类型检查、无自动分配；
- scheme 值与 raw word 的转换只在明确的 runtime 边界步骤存在（GC 扫描按 tag
  规则解释 value 槽；runtime 自身不把 raw word 当 scheme value 使用）。

### 2.2 固定寄存器

runtime 通过 intrinsic 访问 scheme 固定寄存器角色：

```text
ctx  seg  slim  lim  ap  sfp  rv
```

其余 GPR 是 caller-clobbered scratch，由编译器同一 liveness/regalloc/assign
处理；没有 callee-saved 约定。runtime 不直接使用机器 `sp/ra`。

### 2.3 raw 函数调用约定

- 与 scheme 一样采用 **caller 建帧**、24B scheme frame header；
- 函数入口 `sl-param` 读取参数槽：slot 0 保留 self/scratch 字，用户参数从
  slot 1 开始；返回值在 `rv`；
- 调用建立 24B header（`return_pc`/`parent_offset`/`return_gc_info`）；
- **runtime helper 调用链不产生 GC 根**：alloc slow stub 进入 GC helper 的
  帧头 `return_gc_info` 指向触发分配的 scheme safepoint；GC 从
  `helper.parent_offset` 指向的 scheme caller frame 开始扫描，helper 自身与
  helper 内部的 runtime 子调用帧都不会被扫描；
- runtime 函数只做直接调用，无闭包/first-class call/动态调用/尾调用优化；
- GC helper 可达的 runtime 调用图必须 **无环**；编译器按帧大小计算最深调用链
  的静态 stack budget，alloc slow stub 在建 helper frame 前检查
  `helper_base + budget <= slim`，不足走新段 overflow，确保 GC 过程中不会因
  runtime 子调用栈不足而半途分配新段/触发重入。

### 2.4 runtime 入口与返回

- helper 入口仍使用 `sl-ret` 语义：读取当前帧 header 的 `return_pc` /
  `parent_offset`，必要时走 underflow helper；
- runtime 代码只通过 `raw-set-reg!` 更新 `ap/lim` 等固定角色，通过 `return`
  产生最终 `rv` 值；
- `raw-trap` 直接跳到共享 fatal 出口（`sc_trap_alloc` / `sc_trap_heap_corrupt`
  / `sc_trap_invalid_tag`）。

---

## 3. 语言表面

### 3.1 表达式与语句

```scheme
; 常量 / 变量
expr ::= integer | #t | #f | identifier

       | (let ((x expr) ...) body ...)   ; 顺序绑定、可 set!
       | (set! x expr)                   ; 返回 0
       | (begin expr ...)                ; 空 begin 返回 0
       | (if test then else)             ; test 非 0 为真，返回分支值
       | (while test body ...)           ; 返回 0
       | (return expr?)                  ; 结束当前函数，返回 expr 或 0
       | (<function> arg ...)            ; 直接 raw 调用
       | (raw-trap <label>)              ; 跳到外部 fatal label，不返回
```

绑定是词法作用域；`let` 顺序求值（后一个初始值可见前面的绑定）；局部变量可被
`set!` 多次赋值；`while` 无隐式 break/continue，通过条件/return/raw-trap 控制。

### 3.2 raw 原语

```text
; 64-bit 算术 / 位运算 / 比较（结果为 u64；比较为 0/1）
raw-add raw-sub raw-mul
raw-and raw-or raw-xor raw-not
raw-shl raw-shr raw-sar
raw-eq raw-ne raw-ult raw-ule raw-ugt raw-uge
raw-slt raw-sle raw-sgt raw-sge

; 显式内存访问（addr + 立即数 byte offset）
(raw-load64 addr offset) -> u64
(raw-store64! addr offset value) -> 0

; 标签/全局地址
(raw-label <symbol-or-label-chain>) -> addr

; 固定寄存器访问
(raw-reg <role>) -> raw
(raw-set-reg! <role> expr) -> 0

; fatal
(raw-trap <trap-label>)
```

约束：

- `raw-load64`/`raw-store64!` 是 8B 自然对齐 raw 访问，不查空/不检查越界；
- 地址算术用普通 64-bit 原始算术或 `raw-add`；
- 外部 label 使用 ABI 标签名（如 `(type_desc_table)`、`sc_trap_alloc`）或
  `define-raw-global` 声明的符号；
- 无分配、无 scheme 原语（`cons/car/...`）、无 closure、无全局 mutable
  scheme value 访问。

---

## 4. 编译流水线

```text
reader (scheme-runtime policy)
  -> scheme-runtime parser (AST: sr-program/module/function/expr)
  -> backend/scheme/runtime-lower.rkt  (同一 scheme LIR：新增 raw 指令)
  -> 与用户 scheme 的 lower-lir 结果合并为同一 sl-program
  -> optimize -> liveness -> regalloc -> assign -> emit
  -> 同一个 RV64 flat image
```

关键点：

- `scheme-runtime` 不经过 scheme 用户 API 的 Core IR/lambda/closure/box
  分析；它直接 lower 到共享 LIR 的 raw 指令；liveness/regalloc/assign/emit
  与用户 scheme 共用，但 runtime 帧不进入 GC 根元数据的使用路径；
- LIR 新增：`raw-binop/raw-unop/raw-load/raw-store/raw-label/raw-reg/
  raw-set-reg` 指令与 `trap` terminator；analyzer 对它们给出精确
  uses/defs/effects；
- runtime 函数的帧布局/元数据仍由 assign 生成，但 GC 扫描入口由 helper
  header 的 `parent_offset` 直接决定，不扫描 runtime helper 帧；
- `sl-program` 携带 `runtime-globals`（bss raw 槽）；emitter 把它们放入 bss，
  不加进 `sc_globals` root 表；
- 用户 scheme 的 frame/live-mask/gc_info/type_desc v2 发射规则保持不变。

### 4.1 内置运行时加载

- `backend/scheme/compile.rkt` 在每次编译 scheme 程序时加载
  `lang-lib/scheme-runtime/*.sr` 并 lower/合并；
- 编译结果确定、可打印、可复现；同一 runtime 源码重复编译得到相同 LIR；
- 宿主编译器在 Racket 中运行，不要求 scheme 先自举；将来 scheme 编译器
  可以编译自身 runtime 源码，但加载路径/ABI 不变。

---

## 5. GC 实现结构

`lang-lib/scheme-runtime/gc.sr` 实现 `design/scheme-gc.md` 的 v2 算法：

```text
raw globals:
  sc_gc_from_start / from_end / to_start / to_end / to_ap

functions:
  sc_gc_copy_forward        ; tag/range/forward/copy/memcpy + forwarding mark
  sc_gc_scan_window         ; frame value/ptr class window + live_mask bit 测试
  sc_gc_scan_range          ; globals/constants/extra roots 连续槽扫描
  sc_gc_scan_layout         ; object_layout bitmap 扫描
  sc_gc_scan_object         ; type_desc + ptr-off/n-ptr 或 layout 扫描
  sc_gc_alloc_raw           ; 入口：metadata version、space 初始化、栈扫描、
                            ; roots、Cheney、交换空间、bump 分配、更新 ap/lim
```

### 5.1 alloc slow stub 契约

emitter 的 alloc slow stub 负责机器入口部分：

```text
helper_base = sfp + caller_frame_size
check helper_base + helper_budget <= slim else overflow 新段
helper_base[0] = site resume label       ; return_pc
helper_base[1] = sfp - seg               ; parent_offset
helper_base[2] = gc_info(site)           ; return_gc_info（当前 scheme safepoint）
helper_base slot0 = 0                    ; reserved self word
helper_base slot1 = requested size       ; sc_gc_alloc_raw 唯一用户参数
sfp = helper_base
jump sc_gc_alloc_raw entry
```

`helper_budget` 由编译器根据 runtime 调用图计算：
`budget(f) = frame_size(f) + max(budget(callee))`，环/超段上限在编译期报错。

### 5.2 返回与 fatal

- `sc_gc_alloc_raw` 返回前更新 `ap/lim`，通过 `return to_ap` 设置 `rv`；
- 正常 helper 返回恢复 caller `sfp`；overflow 新段首帧返回走 underflow 链，
  目标仍是 site resume label；
- tag 5..7 / 非法堆指针 / 分配耗尽分别 `raw-trap` 到
  `sc_trap_invalid_tag` / `sc_trap_heap_corrupt` / `sc_trap_alloc`。

---

## 6. emitter 保留的机器边界

只保留必须直接控制机器状态/入口协议的模板：

- `sc_boot` / `sc_finish` / `sc_halt` / `sc_trap_*`；
- `sc_stack_overflow` / `sc_stack_underflow`；
- 普通 scheme call/call-direct/tailcall 的建帧、参数复制、header 写入；
- alloc fast-path bump 与 per-site slow-stub 入口（建 helper frame、跳 runtime
  helper）；
- 用户 scheme 的 `gc_info`/`live_mask`/`frame_layout`/`code_desc`/`type_desc`
  rodata 发射。

不保留：

- GC 扫描/复制/Cheney/根扫描的汇编生成（原 `backend/scheme/gc.rkt` 已删除）；
- runtime helper 子函数实现；
- 任何在 Racket 侧用 Racket 数据结构模拟运行时算法的旁路。

---

## 7. 校验与测试

1. `scheme-runtime` parser/lowering 单元测试：词法绑定、set!、while、return、
   raw 运算/load/store/label/reg、trap terminator；
2. runtime 编译约束：循环调用图拒绝；helper stack budget 计算与段容量检查；
3. 缺少 runtime 模块/重复函数/重复 raw global/冲突标签诊断；
4. metadata 契约保持：24B frame、gc_info/live_mask/frame_layout/type_desc v2、
   无 code_table/code_map；
5. QEMU 小半空间/分段栈/高压力/分配耗尽测试与之前一致；
6. 生成代码检查：`sc_gc_alloc_raw` 定义来自 runtime lowering，
   `backend/scheme/gc.rkt` 不再存在/不产生 asm；runtime 字段无 scheme 分配/
   safepoint 指令；GC 路径无 PC 查找。

---

## 8. 不变量清单

1. scheme-runtime 中所有值都是 raw u64，不含 tagged scheme 值语义；
2. runtime 函数无自动分配/GC/safepoint/closure/动态调用；
3. runtime frame 不参与 scheme GC 扫描；GC 只从 helper.parent_offset 指定的
   scheme caller frame 开始按 gc_info/live_mask 扫描；
4. GC helper 调用图无环且 stack budget 静态可证不超过段容量；
5. runtime 全局在 bss、8B raw，不进入 scheme value root 表；
6. ABI 常量/帧偏移/元数据版本全部来自 `compiler/abi/scheme.rkt`；
7. rt 与 scheme-runtime 不共享语义 ABI、不互相调用；
8. emitter 只保留入口/trampoline；所有 GC 算法/数据操作由 scheme-runtime 源码
   经同一 scheme 编译器编译。
