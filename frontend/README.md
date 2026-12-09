# scheme 前端（01）

这是 `design/01-syntax.md` 的可运行实现。宿主是 Racket；输出是 `core-expr`，不依赖 Racket 的 syntax/expander 实现。

```
text --reader--> syntax --expander--> syntax --parse--> core-expr
                                        \--static--> 折叠后的 core-expr
```

## 文件

| 文件 | 内容 |
|---|---|
| `syntax.rkt` | `syntax` / `srcloc`、属性、整树 scope 操作 |
| `scope.rkt` | 降序 scope set、绑定表、最大子集 `resolve`、标识符相等、`datum->syntax` |
| `reader.rkt` | 文本 → syntax（proper/improper list、vector、bytevector、quote 糖、注释、精确 srcloc） |
| `env.rkt` | 13 个 core form、scheme 侧原语目录、P1 名称、纯原语白名单 |
| `expand.rkt` | 调度、双重 flip 卫生、`local-expand`、module 两遍扫描、13 core form |
| `eval.rkt` | phase-1 解释器（`#%define-syntaxes` / `begin-for-syntax`） |
| `prim.rkt` | phase-1 可用的 P0/P1 与普通值操作 |
| `prelude.rkt` | 宿主引导 prelude：`define`、`define-syntax`、`let`、`let*`、`cond`、`when`、`unless`、`and`、`or`、`not`、`list`、`vector` |
| `syntax-pattern.rkt` | 模式/模板共享辅助（split list、pattern vars、syntax list 构造） |
| `syntax-rules.rkt` | 宿主 boot-0 原型：`syntax-rules` 的模式匹配与模板展开 |
| `syntax-case.rkt` | 宿主 boot-1 原型：`syntax-case`、`with-syntax`、`syntax` |
| `parse.rkt` | 展开后 syntax → `core-expr`；自由变量、captured/mutated、boxed? |
| `static.rkt` | 静态变量展开 + 纯表达式折叠 |
| `pipeline.rkt` | 流水线主干：`read-program → expand-program → parse-program → optimize-program` |
| `main.rkt` | 公开门面：重导出流水线和各阶段入口 |
| `cli.rkt` | 命令行驱动 |
| `tests/` | reader / scope / expander / parse / static 测试 |

## 代码组织

整个前端按“主干 + 辅助表 + 局部函数”组织，而不是按文件堆功能：

```text
pipeline.rkt
  compile-source / compile-forms / compile-file      ; 入口
    read-program      : text -> (listof syntax)       ; reader 阶段
    expand-program    : module syntax -> syntax       ; expander 阶段
    parse-program     : syntax -> module-expr         ; parse 阶段
    optimize-program  : module-expr -> module-expr    ; static 阶段
```

每个阶段模块内部保持同样结构：

1. **公开入口**：只暴露下一阶段真正需要的函数。
2. **主干路径**：有明确名字的递归/迭代入口，例如 `expand`、`parse-expression`、`static-eval`。
3. **辅助函数**：按职责分组，例如 `expand-<core-form>`、`parse-<expr>`、`collect-<analysis>`、`make-<syntax>`。
4. **局部功能**：只在单个主干步骤里使用的闭包或 `let` 绑定，不外泄。

命名约定：

| 前缀 | 含义 |
|---|---|
| `read-*` | 文本 -> syntax |
| `expand-*` | syntax -> syntax，保留 scope |
| `parse-*` | syntax -> core-expr，scope 在此消失 |
| `static-*` | core-expr 的静态分析/折叠 |
| `collect-*` | 只读遍历，收集 key / code-expr |
| `make-*` | 构造 syntax 或中间数据 |
| `*-binding?` | 绑定类别判定 |

## 使用

```sh
# 展开结果（datum）
racket cli.rkt program.scm --expand --datum

# 未静态折叠的 core-expr
racket cli.rkt program.scm --core

# 默认：静态折叠后的 core-expr
racket cli.rkt program.scm

# 测试
raco test tests
```

程序必须是一个 `module`：

```scheme
(module demo scheme
  (define (fact n)
    (if (< n 2) 1 (* n (fact (- n 1)))))
  (define (main) (fact 5)))
```

## 已实现的不变量

- **S1–S3**：syntax 树完整性、scope id 单调、绑定挂在最大 scope、最大子集解析。
- **S4**：宏输入/输出各 flip 一次；`syntax-track-origin` 记录使用点。
- **S5**：`#%define-values` 与 module 定义先绑定后展开 RHS。
- **S6/S7**：core form 展开器只返回 syntax；parse 只读 scope、不展开。
- **S8**：`#%define-syntaxes` / `begin-for-syntax` 在 phase 1 求值；phase 1 代码不进入 parse。
- **S9**：展开器没有 `define`/`let`/`cond` 专用路径；它们由 prelude transformer 产生 core form。
- **S10**：scope id、局部 key、code 名都来自单调计数器；布局相关计算留给后续阶段。

## 与文档目标的已知差距

这些是当前实现边界，不是静默行为：

1. **prelude 是宿主引导层。** `prelude.rkt` 用 Racket 过程实现 transformer，尚未替换为 `boot-0` / `boot-1` 的自举源码。展开器本身不识别这些名字。
2. **`let` 目前展开为 lambda 应用。** 07 中“let 不是 IIFE”的槽分配方案属于 memory 轴；在前端没有 `let` core form 的前提下，prelude 只能先给出语义等价的 lambda 应用。
3. **`prim-ref-expr` 是内部扩展。** 01 §9.2 没有“原语作为一等值”的节点，但 04 R5 要求原语一等。parse 对裸原语（如 `(define f car)`）产生 `prim-ref-expr`；`prim-app-expr` 的既有形状不变。
4. **boxing 只做到判定。** parse 计算 `captured? ∧ mutated?` 并写入 `free-entry.mode`；`box-expr` / `box-ref-expr` 节点已定义，但把它们插入到 owner 帧的初始化/读写是 memory 轴 pass 的工作。
5. **`rt` profile 未实现。** `(module ... rt ...)` 会明确报错；05 的 `rt` core-expr/typecheck 是下一阶段。
6. **`syntax-case` / `syntax-rules` / `with-syntax` / `syntax` 是宿主 boot 原型。** 语义已可用（literals、`_`、datum pattern、proper/improper list、vector、一层 ellipsis、`(syntax tmpl)`），但实现仍是 Racket 宿主代码，不是 in-language boot-0/boot-1；尚未支持嵌套 ellipsis 模板、fender、`quasisyntax`、自定义 ellipsis 标识符。
7. **CLI 只打印 core-expr，不生成代码。** 槽分类、layout、lower、BIR 属于 `02`/`05`。
8. **模块系统与 image-map 层未实现。** 设计见 `design/stable/12-modules.md` 与 `11-image-map.md`；当前实现仍是单 module、裸模块级 key，没有 module symbol、`provide`/`require`、`layout-bind`、`image-ref` 或 link 阶段。

## 关键实现选择

- scope set 的内部键是 **降序 scope id 列表**。绑定表以该键为 hash key，避免对含可变表的 scope 结构做 `equal?` 递归。
- `resolve` 只从标识符携带的 scope 中找候选，再取唯一最大子集；不可比较的多个最大候选报 `ambiguous`。
- 宏 transformer 是新造的 `macro` scope；引入标识符若来自宿主 prelude，使用空 scope 构造，因此输出 flip 后只带引入 scope，不会被使用点同名绑定捕获。用户宏可以用 `(datum->syntax #f d)` 构造同样“只在初始环境解析”的标识符。
- `datum->syntax` 采用 Racket 语义：`d` 中的 syntax 原样保留，只有非 syntax 节点用 ctx 的 scope/srcloc/props 包装；`ctx = #f` 表示空 scope set、`#f` srcloc、空 props。这样输入 syntax 的 scope 不会在模板构造时丢失。
- `syntax-local-introduce` 翻转当前**全部** introduction scope；`syntax-local-context` / `syntax-local-phase-level` 暴露当前展开上下文；`local-expand` 的第二个参数既可以是内部 `ectx`，也可以是 `'expression` / `'module` / `'top-level`。
- phase-1 闭包就是 Racket 过程；phase-1 词法环境使用共享 box，`set!` 对所有闭包可见。
- `syntax-case` / `with-syntax` 用一个 phase-1 全局变量 `#%syntax-case-bindings` 保存当前模式变量 alist；嵌套展开会 `append` 新绑定并保存/恢复旧值，因此内层模板也能看到外层模式变量。
- module 扫描先完成所有变量绑定与按序安装的 syntax 绑定，再展开 RHS 和表达式。

## 宏作者的语法构造

`datum->syntax` 现在与 Racket 对齐：`d` 中已有的 syntax 原样保留，只包装非 syntax 节点。`ctx = #f` 表示空 scope set，因此引入标识符只在初始环境（core form / 原语 / prelude）解析：

```scheme
;; 保留输入 e 的 use-site scope；引入的 begin 不会解析到使用点同名绑定
(datum->syntax #f (list 'begin e e))
```

新增/对齐的 P1：

| 操作 | 行为 |
|---|---|
| `syntax-local-context` | 返回 `'expression` / `'module` / `'top-level` |
| `syntax-local-phase-level` | 返回当前 phase（0/1） |
| `syntax-local-introduce` | 翻转当前全部 introduction scope |
| `local-expand(id, ctx)` | `ctx` 可为内部 `ectx`、`#f`，或 `'expression` / `'module` / `'top-level` |

### 声明式宏

`define-syntax` 的 RHS 可以直接使用 `syntax-rules`：

```scheme
(define-syntax my-or
  (syntax-rules ()
    ((_ a b) (let ((t a)) (if t t b)))))
```

`#%define-syntaxes` 的 transformer 里可以使用 `syntax-case`、`with-syntax` 和 `syntax`：

```scheme
(define-syntax my-if
  (lambda (stx)
    (syntax-case stx ()
      ((_ c t e) (syntax (if c t e))))))

(define-syntax my-or2
  (lambda (stx)
    (syntax-case stx ()
      ((_ a b)
       (with-syntax (((tmp) (generate-temporaries (syntax (a)))))
         (syntax (let ((tmp a)) (if tmp tmp b))))))))
```

当前支持 literals、`_`、datum pattern、proper/improper list、vector、一层 ellipsis，以及 `(syntax tmpl)`；不支持嵌套 ellipsis 模板、fender 和 `quasisyntax`。

## 参考的 Racket 实现

实现时对照了 `refs/racket/racket/src/expander/`：

- `syntax/scope.rkt`：降序 scope set、绑定表、最大子集解析；这里去掉了 multi-scope、shift、fallback 累积。
- `syntax/syntax.rkt`：`datum->syntax` 保留已有 syntax 对象，只包装非 syntax 节点；`#f` 上下文使用空 scope set。
- `expand/syntax-local.rkt`：`syntax-local-introduce` 翻转当前全部 introduction scope；`syntax-local-context` / `syntax-local-phase-level` 读取当前展开上下文。
- `expand/main.rkt` 的 `apply-transformer`：保留“新建 macro scope → 输入 flip → 调用 → 输出 flip → track origin”；去掉了 use-site scope 与定义上下文累积。
- `expand/expr.rkt` 的两段式：先展开到 core form/变量，再由 parse 重新解析绑定得到 key。
- `expand/module.rkt`：只保留 module 边界与两遍 body；没有 `#%module-begin` 和子模块。
- `racket/private/stxcase.rkt` / `stxcase-scheme.rkt`：`syntax-case` 的模式解释器和 `syntax-rules` 的薄封装；这里改成宿主 Racket 实现，保留相同的模式/模板语义。

示例程序见 `examples/demo.scm`：

```sh
racket cli.rkt examples/demo.scm --expand --datum
```
