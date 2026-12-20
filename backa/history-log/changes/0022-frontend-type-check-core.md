# 0022 · 前端类型与检查 core 分离；`addr` 独立于 `b64`

- **状态**：已接受
- **日期**：2026-12-12
- **修改**：`common/type.rkt`、`common/check-type.rkt`、`lang/rt/typecheck.rkt`、
  `lang/rt/core-cfg.rkt`、`bir/verify.rkt`、`bir/lower-rt.rkt`、`vasm/elaborate.rkt`、
  `common/module-symbol.rkt`、`stable/07`
- **关联**：`07 §2`、`08 §3`、`12 §3.2`、`0014`

## 问题

前端类型需要保留语言身份和额外信息：

- `addr` 是独立类型，可以携带 b64 没有的地址信息；
- `struct S` 是 nominal 类型，布局相同的不同 struct 不能相等；
- `array` / `lambda-ptr` 需要保留元素/签名结构。

但类型检查只关心“能否互相替换”的检查 core。之前只有一个 `type-equal?`，
它同时承担前端身份和检查等价，导致：

- `addr` 若想独立存在，就无法和 `b64` 在检查时相等；
- 若为了检查相等而把 `addr` 伪装成 `b64`，前端身份又丢了；
- BIR/vasm/接口/序列化也被迫使用同一套相等判断。

## 决定

1. **前端类型保留完整身份。**
   - `type` 继续保存 labels / kind / size/align/gc / info。
   - `addr` 有独立 `kind/info`，不是 b64 的重复实例。
   - `ptr` 作为 `addr` 的源码兼容别名，不新增第二种地址类型。

2. **类型检查使用 check core。**
   - 新增 `common/check-type.rkt`。
   - `type->check-core` 投影：

     | 前端类型 | check core |
     |---|---|
     | `b64` | `bnum(64,#f)` |
     | `addr` | `bnum(64,#f)` |
     | `s64` | `bnum(64,#t)` |
     | `struct S` | `(struct labels(S))` |
     | `array T n` | `(array core(T), n)` |
     | `lambda-ptr` | `(lambda params result)` |

   - 类型检查的 unify / join / return / prim 规则使用 `check-core-equal?`。
   - `type-equal?` 继续表示前端身份，给接口、provide/require、序列化、诊断使用。

3. **core 投影不是单射。**
   - `addr` 和 `b64` 投影后相同，不能从 core 恢复 `addr`。
   - AST、声明、接口保留前端 `type`；check core 只是检查视图。
   - 字面量由上下文得到前端类型（例如 addr），而不是只留下 core。

4. **nominal/结构信息不能被 core 抹掉。**
   - `struct S` 的 core 含 nominal label；
   - `array` / `lambda-ptr` 的 core 递归保留元素和签名；
   - 这保证“检查基于 core”不等于“所有布局相同的类型都相等”。

5. **检查相等用于需要可替换性的下层。**
   - BIR verify、vasm vreg 合并也使用 check core，因为 `addr`/`b64` 在存储与
     ABI 上相同；
   - lower 需要规范整数指令时按 check core 生成 `b8..s64/b64` 的规范 bnum，
     slot 本身仍保留前端类型。

6. **地址检查以 check core 为准。**
   - `field-ref` / `load` / `store` / `ptr-*` 的 base 接受 check core 为
     `bnum(64,#f)` 的类型，所以 `addr` 和 `b64` 都可以；
   - `ptr->b64` / `b64->ptr` 保留为兼容写法，但检查上已不承担类型桥接。

## 不变量

- `type-equal? addr b64` 为假；
- `check-core-equal? (type->check-core addr) (type->check-core b64)` 为真；
- 两个字段相同的不同 struct 前端与 core 都不相等；
- 前端 `type` 不被 check core 覆盖；
- `type->datum` 对 struct/array/lambda-ptr 递归生成纯数据。

## 测试

- `rt-typecheck-test`：addr/b64 前端不同、check core 相同；b64 可作为访问基址；
  nominal struct core 不同；type datum 递归 round-trip。
- 全量 compiler 测试通过。
