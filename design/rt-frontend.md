# rt frontend：literal、顺序 `let`、每步 s-exp 数据与算法约束

> 状态：v1 已实现并测试；代码在 `compiler/lang/rt/`，
> 测试在 `compiler/tests/rt/frontend-test.rkt
compiler/tests/rt/const-test.rkt`。
> 本阶段**不接 driver/后端主流程**；`frontend.rkt` 只在单模块内跑到 core IR，
> 后端配合和最终接入方式待评估。

---

## 0. 结论

新的 rt 前端流水线：

```text
独立 rt reader（`lang/rt/reader/`）
  -> macro frontend（语法展开；#%... opaque）
  -> macro-module（language-facing syntax）
       -> declare     rt-declarations
       -> parse       raw rt-module（AST 类型字段为 #f）
       -> check       checked rt-module（所有类型收口）
       -> optimize    折叠纯常量原语/不可变 let 常量 -> typed rt-module
       -> storage     storage-plan-module
       -> lower       core-module（常量 if -> jump + 死块裁剪）
```

关键决定：

1. **literal 表面形式**：
   - `"..."` -> `(#%string b ...)`（独立于 bytes）；
   - `#u8(...)` -> `(#%bytes b ...)`；
   - `#\A` / `#\space` / `#\x42` -> `(#%utf8 spec)`；
   - `#(e ...)` -> `(#%vector e ...)`；
   - `#%...` 是编译器求值形式，不是宏；expander 原样保留，rt literal 求值器负责转成原子。
   - **quote / quasiquote / unquote 不是 rt 形式**：不定义 `#%quote` 等求值头；
     `'x` / `'()` 是 rt 不支持的语法，reader 直接作为语法错误拒绝。
2. **新增前端类型**：`char`、`string`、`bytes`（`bytevector` 为表面别名）；
   `char` 是 4 字节 Unicode scalar，`string` 是 immutable UTF-8 handle，
   `bytes` 是 mutable bytevector handle，后二者前端都是 8 字节 raw 值。
3. **`let` 是顺序绑定**：
   - 第 i 个绑定 `init` 只能看到第 0..i-1 个绑定；
   - 每个绑定有独立 local scope，允许顺序遮蔽；
   - 同一次 `let` 内前向/自引用是 unbound error；
   - 与旧实现“先绑定全部 let 名字（letrec）”不同。
4. **每步只输出可打印 s-exp**；诊断是数据；阶段不读全局状态。
5. **本阶段不接后端**：新类型在 lower 里投影到当前 core 最小类型视图；
   字符串/bytes literal 先落成确定性常量 global，vector/聚合构造 lower 暂报诊断。

---

## 1. 阶段与数据契约

每个 pass 的对外形状：

```text
pass : input [x options] -> (values output (listof diagnostic))
```

- 输入输出均为 tagged list / symbol / integer / boolean / proper list；
- `syntax` 只存在于 reader/expander/declare/parse 边界；
- parse 输出之后不再有 scope / 语法对象；
- 阶段内部可用局部 hash 做查询；输出顺序由源码顺序或显式排序决定。

### 1.1 `rt-declarations`（declare 输出）

```scheme
(rt-declarations
  (path m)
  (types   ((type-decl key name type) ...))
  (funs    ((fun-decl key label ret param-types) ...))
  (globals ((global-decl key label type) ...))
  (consts  ((const-decl key name type) ...))
  (structs ((struct-decl key size align fields) ...))
  (exports ((export name space key) ...))
  (imports ((import name space key) ...)))

(struct-decl key size align ((field-key offset type) ...))
(fun-decl key label ret (type ...))
(global-decl key label type)
(rt-global key label type init-or-#f)
```

约束：

- `key` 是 hname 的 datum 形式：
  - module value/type：`(module-ref path runtime defined-sym)`；
  - 局部 key：`(local-ref name id)`。
- function label 固定为 `(path name)` 链；确定性、可 diff。
- `types` 覆盖所有用户声明的 struct/layout-struct；字段 offset 已算好。
- `funs` 顺序=源码顺序；`param-types` 是 source signature 顺序。
- `globals` 顺序=源码顺序；declarations 只描述签名，不携带 init；
  模块实现中的 global 由 `rt-global` 携带 raw/checked init AST。
- `exports` 顺序=provide spec 源码顺序；`imports` 当前单模块为空。
- 函数、变量、类型在模块内是 letrec：所有模块级绑定在 parse body 前已建立；
  名字冲突默认错误，`replace` 才允许替换。

### 1.2 `raw rt-module`（parse 输出）

```scheme
(rt-module
  (path m)
  (globals ((rt-global key label type raw-init-or-#f) ...))
  (consts  ((rt-const key name type init-or-#f) ...))
  (funs    ((typed-fun label name formals ret raw-body src) ...)))
```

parse/check 显式接收 `rt-declarations` 作为模块环境；`rt-module` 不再复制
`types/structs/exports/imports` 等声明信息。

`raw-body` 与 typed body 使用同一套 AST 标签，但每个节点的 `type` 字段为 `#f`
（变量节点可保留已解析声明类型以便定位；check 会重新收口并覆盖）。

AST：

```scheme
(ast tag src type field ...)
```

| tag | 形状（field ...） |
|---|---|
| `literal` | `datum`，datum 为 integer/boolean/`(char n)`/`(string b...)`/`(bytes b...)`/`(layout-ref name kind)` |
| `var` | `key` |
| `define-var` | `key btype init-or-#f`；节点 `type` 为 `void` |
| `set` | `place value` |
| `if` | `test then else` |
| `when` | `test body`；`body` 是 `block` 节点；节点 `type` 为 `void` |
| `while` | `test body`；`body` 是 `block` 节点；节点 `type` 为 `void` |
| `return` | `value-or-#f` |
| `block` | `expr-list`；表面 `begin`/函数体/`let`/`when`/`while` body 均归一成 `block` |
| `let` | `bindings body`；bindings = `((binding key type init src) ...)` |
| `call` | `callee-key rands` |
| `lambda-ptr` | `target-label`；类型是目标函数签名 `(lambda-ptr (τ ...) τ)` |
| `call` | 直接调用：`label rands` |
| `call-ptr` | 间接调用：`target-expr rands`；target 类型是 `lambda-ptr` 签名 |
| `prim` | `name rands`；表达式操作数是 `ast`，类型实参是 `(type τ)`，字段实参是 `(field-key fk)` |
| `addr-of` | `place` |
| `read` | `place` |
| `make` | `struct-type ((field-key . expr) ...)` |
| `zero` | `target-type` |
| `array-of` | `elem-type elem-exprs` |
| `vector-literal` | `elem-type expr-list`（raw elem-type 可为 `#f`） |
| `asm` | `bind fixed effects instrs` |

place：

```scheme
(place var   src type key)
(place field src type base field-key)
(place index src type base index)
(place deref src type ptr explicit-type-or-#f)
```

### 1.3 `typed rt-module`（check 输出）

同形，但：

- 所有 AST 节点和 place 的 `type` 非 `#f`；
- 类型里不再有 `ivar`：
  - 整数字面量先建 fresh integer ivar；
  - 统一约束后仍未约束的 ivar 默认 `s64`；
  - 收口后检查整数字面量是否落在目标 `bnum` 范围内；
- typed `call` 的 target 是静态确定的 code label；typed `call-ptr` 保留运行期 target 表达式；`return` 类型为 `never`；
- module globals 是 `rt-global` record，init 是 checked AST（或 `#f`）；
- `make` 的 field key 已按 struct 声明解析（支持 hygienic scope 子集匹配）。

### 1.4 `storage-plan-module`（storage 输出）

```scheme
(storage-plan-module
  (entries (((fun-label . storage-plan) ...))))

(storage-plan
  (vregs  ((plan-vreg id key type kind name) ...))
  (slots  ((plan-slot id key kind type name) ...))
  (params ((plan-param index key slot-id) ...))
  (sret   (slot-id ...)))
```

分类约束：

```text
aggregate / vector type       -> slot(aggregate)
address-taken scalar          -> slot(local | param)
scalar param                  -> param slot + vreg（entry load）
其他 scalar（char/string/bytes/val 等 raw scalar） -> vreg(local)
sret（聚合返回值）             -> slot(sret), type = (ptr ret)，追加在源参数之后
```

- vreg/slot id 各自从 0 稠密递增；
- 顺序：参数按签名顺序；局部按 AST 源码遍历顺序（let 绑定 / block define-var）；
- `address-taken` 通过纯扫描 `addr-of` place 根变量得到；
- 聚合槽不进入寄存器分配；`val` 是 opaque raw word，可进 vreg；
- 同名 key 只出现一次（local key 已按 scope 区分）。

### 1.5 lower 输入组合

driver 层把三份 leaf 组合传给 lower：

```scheme
(rt-lowering
  (module typed-module)
  (declarations rt-declarations)
  (storage-plan storage-plan-module))
```

pass 本身拆开接收三部分；产出 `core-module`。

### 1.6 core IR（lower 输出，当前后端边界）

输出仍是现有 `core-module` / `core-fun` / `core-block` 形状：

```text
core-module(path, globals, funs)
core-fun(label, name, params, ret, vregs, slots, entry, blocks, src)
```

lower 不产生新 vreg 之外的语言形式；控制形式全部变成 block + terminator。

当前 lower 投影（为暂不接后端准备的过渡层）：

```text
frontend type      core type
char               (bnum 32 #f)
string             (ptr (bnum 8 #f))
bytes              (ptr (bnum 8 #f))
(vector τ n)       (array τ n)           ; storage/plan 层保持 vector
其余               identity（含 struct/array/ptr/lambda-ptr）
```

字符串/bytes literal：

```scheme
;; 每个 literal 生成确定性 label
(const <fun-label> n)
;; 记录在 core-module globals：
(global (const <fun-label> n) (ptr (bnum 8 #f)) (bytes (b ...)))
;; 代码中：
(const src (v id) (g (const <fun-label> n)))
```

后端目前还没有把 `bytes` global init 发射到 data/rodata；这是后续接入点，
不影响前端数据形状。

---

## 2. reader 与 literal 求值约束

### 2.1 reader 规范化

rt reader 是独立 reader，不依赖其他 reader。它把 surface datum 直接变成核心 s-exp：

```text
"abc"      -> (#%string 97 98 99)
#\A        -> (#%utf8 A)
#\space    -> (#%utf8 space)
#\x41      -> (#%utf8 x41)
#(1 2)     -> (#%vector 1 2)
#u8(1 2)   -> (#%bytes 1 2)
#x10       -> 16
```

约束：

- reader 不把 `#%string` 合并成 `#%bytes`：**immutable string 与 mutable bytes 在核心层必须可区分**。
- reader 保留字符表面名，不调用 `char->integer`；字符名解释在 rt literal 求值器。
- `#%...` 不被宏展开器识别为宏，原样进入 language-facing syntax。
- quote/quasiquote/unquote 不进入 reader 的形式表，也没有 `#%quote` 求值形式：
  `'()`、`'x`、`` `x ``、`,x` 都在 reader 处报 rt 不支持的语法错误。
- 读入的普通 module 会注入默认语法模块 require；默认模块是 `lang-lib/` 下的真实 rt module，reader 只按文件路径读取并解析其 module path（默认 `#%rt-default-syntax`），支持多个默认模块。

### 2.2 literal 求值

rt literal 求值器（`literal.rkt` + `parse.rkt`）把 `#%...` 变成原子：

```scheme
(#%utf8 spec)    -> (char n)
(#%string b ...) -> (string b ...)     ; 0..255，且必须构成合法 UTF-8
(#%bytes b ...)  -> (bytes b ...)      ; 0..255
```

quote/quasiquote 不在此表中：它们没有求值后的 atom，也不是 rt 语法。

字符名规则（v1）：

- 整数：合法 Unicode scalar（`0..0x10FFFF`，排除 surrogate）；
- `space/newline/tab/return/nul/null/altmode/backspace/delete/escape/alarm/vtab/page`；
- `x` + 十六进制：按码点解析（如 `#\x42`）；
- 单个字符：取该字符；
- 其他名字：unknown character name diagnostic。

类型：

```scheme
char                       ; 独立类型，不隐式转整数
string                     ; immutable UTF-8 handle
bytes                      ; mutable bytevector handle（表面别名 bytevector）
(vector τ n)               ; vector literal 元素表达式统一到 τ
```

显式转换约束：

- `truncate`：整数或 `char`（视为 32-bit unsigned）→ 目标整数/`char`，目标宽度≤源宽度；
- `zext`：unsigned 整数或 `char` → 更宽的整数；
- `sext`：signed 整数 → 更宽的整数；
- `bitcast`：同宽整数互转；`char` 与 32-bit 整数互转；指针/lambda-ptr 与 64-bit 值/指针互转；
- 不自动插入任何转换。

---

## 3. 顺序 `let`：语法、scope 与算法

表面语法不变：

```scheme
(let (((τ x) init) ...)
  body ...)
```

语义改成严格顺序：

```text
for i = 0 .. n-1:
  type_i  = parse-type(τ_i)
  init_i* = scope(init_i, sc_0..sc_{i-1})     ; 看不到 sc_i..sc_{n-1}
  init_i  = parse/check(init_i*)
  bind x_i in fresh scope sc_i                ; 从 init_{i+1} 起可见
body* = scope(body, sc_0..sc_{n-1})
```

约束：

- 同一 `let` 中 `init_i` 引用 `x_i` 或 `x_j`（`j>i`）⇒ unbound error；
- 每个绑定独立 scope，`(let (((s64 x) 1) ((s64 x) (+ x 1))) ...)` 合法，
  两个 `x` 的 key 不同；
- 类型检查同样顺序：先 check `init_i`，再 unify 声明类型，再把 key 加入类型环境；
- lower 同样顺序：先 lower `init_i`，再把绑定位置加入 env；
- `let` 不是 lambda 糖，不分配闭包，不捕获外层变量。

与 block 级变量 `define`（内部 `define-var`）的区别：

- block 顶层 `(define (τ x) ...)`（内部 `define-var`）仍是 **block letrec scope**：
  同一 block 内所有声明名字先进入 scope，initializer 在声明位置执行；
  声明前允许 `set!`，读取未初始化由运行时/定值检查负责；
- `let` 只做顺序绑定；两者可以嵌套，不冲突。

---

## 4. check 算法约束

1. 整数字面量 fresh integer ivar；算术/比较/赋值/参数/返回/字段/数组 indexed 等
   通过 unify 统一；未约束默认 `s64`；最终做 literal range 检查。
2. `if` 的 test、`when`/`while` 的 test 必须 `bool`；没有隐式 truthiness。
3. `if` 两分支 join：同类型；`never` 吸收；聚合必须完全相同（nominal struct /
   array/vector 元素+长度）。
4. `return` 只在函数内合法；
   - void 函数：`(return)`，不能带值；
   - 非 void 函数：必须带与返回类型统一的值；
   - `return` 节点类型收口为函数返回类型。
5. 聚合：
   - `make S (f e) ...` 必须恰好覆盖所有字段一次，无重复；
   - `make-zero` 只接受 struct/array/vector；
   - `array-of` 元素统一到 elem type，长度一致；
   - 聚合赋值/传参/返回只允许相同聚合类型；
   - 聚合内不允许 `val`（由类型层/后续 verify 约束）。
6. place：
   - `field-ref` base 必须是 struct place，不能直接是 typed ptr；
   - `index-ref` base 必须是 array/vector place，index 统一到 `b64`；
   - `deref`：typed ptr 取 pointee；`(deref raw T)` 用显式 T；
   - `get-addr` 归一成 place 的 `addr-of`，结果 `(ptr place-type)`；
   - 读字段/元素/deref 归一成 `ast read place`。
7. primitives：
   - 整数二元运算左右同类型；`shl/shr/sar` 右操作数是 `b64`；
   - 比较双方同类型（整数/相等 char/string/bytes），结果 `bool`；
   - `land/lor/lnot` 只接受 bool；
   - `load/store` 元素类型限制为 scalar/raw（bnum/bool/addr/char/string/bytes/ptr/lambda-ptr）；
   - `sizeof/alignof/offsetof/array-bytes` 结果 `b64`，不 check 类型实参为 expr。
8. `asm`：
   - `in/out/inout` bind 的 rt 变量解析成 key + 声明类型；
   - `temp` 显式类型；
   - `fixed-reg` 从 raw instrs 提升为 fixed 字段；
   - asm 表达式类型 = 第一个 out/inout 的类型；没有则 `void`。
9. 不进行隐式提升、不混合宽度、不混合符号、不隐式聚合↔指针转换。

---

## 5. lower 算法约束

状态显式、单调递增：

```text
lstate:
  next-vreg / next-slot / next-block / next-ret / next-const
  vregs / slots / done-blocks / current-block
  consts / diagnostics
```

规则：

- storage-plan 的 vreg/slot 先进入 state；lower 只追加临时 vreg/slot。
- 标量局部/参数按 plan 直接映射到 vreg；slot 变量读写走 load/store。
- block 级 `define-var`：lower 入口一次从 storage-plan 建好整个函数的扁平
  `key -> location` 环境（所有 formal/let/define-var 的 key 唯一）；block 不再
  扩展 env，`define-var` 只按源码顺序写预分配 location 的 initializer。
- 顺序 `let`：逐绑定 lower init → 写位置 → 扩展 env → 下一个。
- `if`/`while`/`when`/`return`/`let`/`block` 使用 `lower-expr`/`lower-discard`/
  `lower-tail`/`lower-place` 的 continuation region lowering，详见 `rt-core-forms.md`。
- `addr-of`：lower place 地址；`read`：place 地址 + 标量 load。
- literal：
  - 整数/bool/char：立即数；
  - string/bytes：确定性 `(const <fun-label> n)` global + `(const (g label))`；
- 所有插入/生成的指令继承源 AST 的 src。
- 不可达 block 在输出前 prune；顺序保持源码 block 顺序。
- 标量 tail 位置的直接调用降成 `tailcall`，`lambda-ptr-call` 降成 `tailcall-ptr`（v1 emit fallback 为间接 call + return）；
- inline `asm` 由 lower 转为 core asm（in/out/inout 复用变量 vreg，temp 新建
  vreg，fixed/effects/reads/writes 校验）；
- 聚合构造/赋值/读/传参/返回值、sret、vector literal 的 lower 仍留到后续切面
  （当前返回 diagnostic，不产生错误 core IR）；
- 当前前端只做单模块分析，不做 driver/后端主流程接线。

---

## 6. 当前实现文件

```text
compiler/lang/rt/
  reader.rkt        独立 rt reader 入口；reader/ 下自有 datum/module/loader（#%string / #%bytes / #%utf8 / #%vector）
  syntax.rkt        legacy rt-syntax host module（显式 host-module 测试兼容）
  literal.rkt       #%... literal 求值（char/string/bytes；无 quote 形式）
  types.rkt         frontend types + check-core + lower projection + size/align
  names.rkt         scope/source/rt-binding/field-key 纯数据助手
  errors.rkt        pass diagnostics boundary（rt-fail）
  datum.rkt         raw/typed AST、storage-plan、declarations、rt-module s-exp
  declare.rkt       macro-module -> rt-declarations
  parse.rkt         syntax + declarations -> raw rt-module
  check.rkt         raw -> typed rt-module（含顺序 let、literal、place）
  optimize.rkt      typed -> typed（纯常量折叠、let 常量传播、define-const 解析/内联）
  storage.rkt       typed -> storage-plan-module
  lower.rkt         typed + plan -> core IR（含 char/string/bytes 投影）
  imports.rkt       value/type require 投影 -> rt-imports
  const-value.rkt   （optimize/ 下）模块常量解析、内联、跨模块值收集
  program.rkt       多模块 runtime 顺序、逐模块分析、core-module 合并
  frontend.rkt      analyze-rt-module / compile-rt-module（单模块门面）
  api.rkt           门面
```

测试：

```text
compiler/tests/rt/frontend-test.rkt
compiler/tests/rt/const-test.rkt
```

---

## 7. 待接入/后续

1. **多模块 value/type import/export**：已接入 `lang/rt/imports.rkt` +
   `lang/rt/program.rkt`：从共享 module-graph 按 runtime 依赖拓扑排序，
   `require` spec 投影为 `rt-imports`（value/type，含 rename/prefix/only/
   except/all-from-out 与 re-export），逐模块 declare/parse/check/storage/lower，
   最后合并 core-module。剩余：label space 投影与完整 runtime graph。
2. **后端接入**：
   - `char`/`string`/`bytes` 的 core 类型投影目前是临时方案；
   - string/bytes 常量 global 的 `(bytes ...)` init 已由 `emit-module-data` 发射；
   - vector/聚合 lower 尚未实现；
   - `layout-ref` 目前 lower 成 0 占位（可选 boundary metadata，不属于 rt trunk）；
   - 前端尚未接入 driver/link/镜像主流程。
3. **`(replace ...)` 语义**：宏投影已实现；rt declare 当前剥离 wrapper 做规范化，
   value/type/label 的覆盖语义尚未完整落地。
4. **`layout-bind` / `bind-rt-entry`**：声明/协议形式目前被忽略，待 driver/link
   接入时再消费。
5. **完整定值检查**：当前保留 block define-var 的 letrec scope 与声明位置初始化；
   读未初始化标量的严格报错尚未在新前端实现。
