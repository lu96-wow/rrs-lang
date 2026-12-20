# rebuild 测试分类与局部验证范围

测试按 **架构层/契约 owner** 分类；默认开发循环只跑与当前修改区域对应的局部
fast 测试，QEMU 端到端用例按功能域显式执行。测试入口是 `tests/run.rkt`，分类
清单是唯一来源 `tests/test-plan.rkt`。

## 1. 分类总览

### 1.1 非 QEMU（局部/契约测试）

| 顶层范围 | 原子组 | 覆盖的架构契约 |
|---|---|---|
| `rt` | `rt-common` | rt common/diagnostic/sexp 纯数据工具 |
| `rt` | `rt-frontend` | rt macro/projection、模块图、reader/frontend、lower/optimizer、聚合/变参/fnptr |
| `syntax`（语法一致性） | `rt-syntax` | rt 全语法正例全管线编译 + 负例实例 + 按语法章节负例矩阵（`rt/tests/syntax/`） |
| `rt` | `rt-backend` | shared flow/core IR/CFG/liveness/spill/frame/emit/relax/asm/profile/linker/image-plan、rt driver |
| `scheme-frontend` | `scheme-frontend` | scheme reader、datum、宏展开、declare/parse/prepare |
| `syntax`（语法一致性） | `scheme-syntax` | scheme reader/宏展开/分组编译烟测 + 按语法章节负例矩阵（`scheme/tests/syntax/`） |
| `language-core`（语言核心） | `scheme-core` | scheme 架构分层约束（layer test）、L2 boundary manifest / helper manifest、lowering |
| `language-core`（语言核心） | `state-abi` | layout 声明表/rt-abi/golden、生成 ABI 文件、runtime-abi manifest、runtime 源模块清单 |
| `backend`（后端） | `rt-backend` + `scheme-backend` | shared backend + scheme profile/emit/code-desc + scheme/rt 双 world driver 组合（非 QEMU） |

别名关系（`--list` 可查看）：

- `rt = rt-common + rt-frontend + rt-syntax + rt-backend`
- `syntax = rt-syntax + scheme-syntax`
- `language-core = scheme-core + state-abi`
- `backend = rt-backend + scheme-backend`
- `fast = rt + scheme-frontend + scheme-syntax + language-core + scheme-backend`（默认 profile，不含 QEMU）
- `all = fast + qemu-basic + qemu-continuation + qemu-syntax + qemu-runtime`

### 1.2 QEMU 功能测试

| 组 | 功能域 | 用例文件 | 覆盖 |
|---|---|---|---|
| `qemu-basic` | 基础语法/基础值 | `qemu/backend-qemu-test.rkt` | 调用/let/if/cond/递归/闭包/box/GC/underflow/case-lambda/rest/apply |
| `qemu-basic` | 常量 | `qemu/constant-qemu-test.rkt` | quote/quasiquote、pair/vector/string/bytes/char、常量 GC |
| `qemu-basic` | 值对象 | `qemu/object-qemu-test.rkt`、`record-qemu-test.rkt`、`symbol-qemu-test.rkt`、`number-hash-qemu-test.rkt` | pair/list/vector/string/bytes、record/type space、symbol intern、fixnum/bignum/hash |
| `qemu-basic` | TCO/函数值/模块 | `qemu/tco-qemu-test.rkt`、`function-value-qemu-test.rkt`、`module-init-test.rkt`、`multi-module-test.rkt` | tailcall/tailcall-app、函数值闭包缓存、module init 顺序与多模块 |
| `qemu-continuation` | 延续/控制状态 | `qemu/continuation-qemu-test.rkt` | prompt/abort/callcc/call/ec/composable/dynamic-wind/marks、snapshot GC/trap |
| `qemu-syntax` | 全语言语法实例 | `rt/tests/syntax/syntax-qemu-test.rkt`、`scheme/tests/syntax/syntax-qemu-test.rkt`、`scheme/tests/syntax/boundary-syntax-test.rkt` | rt 全语法分组 QEMU 输出、scheme 语法组运行语义、mixed-reader L2 boundary 转换/state-param/leaf/may-gc? |
| `qemu-runtime` | scheme runtime | `state/tests/runtime-rt-qemu-test.rkt`、`runtime-rt-stress-qemu-test.rkt`、`driver/cross-world-test.rkt`、`driver/boundary-reloc-test.rkt`、`rt/tests/core/image-qemu-test.rkt` | init/alloc/segment/context/GC/underflow/50 次翻转、跨 world 调用、boundary-state 搬移、rt 镜像 boot |

QEMU 组定位是 **功能集成闸门**，不是每次局部改动的默认回归。

## 2. 修改区域 → 局部测试范围

用 `racket tests/run.rkt --for <path>` 自动路由 fast 组；需要 QEMU 闸门时再加
`--with-qemu`。

| 修改区域 | 默认局部组（fast） | 可选 QEMU 闸门 |
|---|---|---|
| `rt/compiler/common/**` | `rt-common` | — |
| `rt/frontend/**`、`rt/compiler/{macro,graph}/**` | `rt-frontend` | `qemu-syntax` |
| `rt/tests/syntax/**` | `rt-syntax` | `qemu-syntax` |
| `rt/compiler/{flow,core,backend}/**`、`rt/compiler/driver/**` | `rt-backend`（影响共享后端的改动同时跑 `scheme-backend`） | codegen/frame/emit 改动：`qemu-basic`；boot/link/image：`qemu-runtime` |
| `rt/runtime/**` | `rt-backend` | `qemu-runtime` |
| `scheme/compiler/{reader,datum,check,declare,parse,frontend,mixed-reader,program}*` | `scheme-frontend` | `qemu-syntax` |
| `scheme/tests/syntax/**` | `scheme-syntax` | `qemu-syntax` |
| `scheme/compiler/lower/**`、`scheme/compiler/boundary/**` | `language-core` | 普通语义：`qemu-basic`；control/continuation 路径：`qemu-continuation` |
| `scheme/state/compiler/{layout,layout-table,layout-runtime,world-init,boundary-state}*`、`rt/compiler/core/rt-abi.rkt` | `language-core`（含 `state-abi`） | `qemu-runtime`；对象值布局改动可加 `qemu-basic` |
| `scheme/state/compiler/{control-lower,snapshot-lower,lowering-state}*` | `language-core` | `qemu-continuation` |
| `scheme/runtime/{value-abi,objects,numbers,hash}.rt` | `language-core`（`state-abi` 校验编译与 manifest） | `qemu-basic`（对象/数字/hash）；影响边界/GC 时加 `qemu-runtime` |
| `scheme/state/runtime/**` | `language-core`（runtime manifest/abi） | `qemu-runtime` |
| `scheme/compiler/backend/**` | `scheme-backend` | `qemu-basic` |
| `scheme/compiler/{driver,api}.rkt`、`scheme/compiler/runtime-sources.rkt` | `scheme-backend` + `language-core` | `qemu-runtime` |
| `scheme/tests/qemu/**`、`scheme/tests/driver/{cross-world,boundary-reloc}*` | 对应用例的 `qemu-*` 组 | 对应 QEMU 组 |

原则：

1. 布局/ABI/生成宏改动先跑 `language-core`（golden/manifest 是局部契约闸门），
   不要立刻跑全部 QEMU；
2. lowering/语义改动先跑 `scheme-core`/`language-core`，再按功能域跑一个 QEMU 组；
3. backend/profile/emit 改动先跑 `backend`，需要端到端确认时只跑 `qemu-basic`；
4. 状态控制（prompt/snapshot/GC/boundary）改动只把 `qemu-continuation` 或
   `qemu-runtime` 作为对应闸门，避免无关 QEMU 用例拖慢反馈。

## 3. 常用命令

```text
# 列出分组和文件数
racket tests/run.rkt --list

# 按修改文件自动选择局部 fast 测试
racket tests/run.rkt --for scheme/state/compiler/layout.rkt

# 自动路由并在需要时带上对应 QEMU 功能组
racket tests/run.rkt --for scheme/state/compiler/control-lower.rkt --with-qemu

# 直接指定一个或多个组（逗号分隔也可）
racket tests/run.rkt scheme-frontend
racket tests/run.rkt syntax
racket tests/run.rkt language-core
racket tests/run.rkt backend
racket tests/run.rkt qemu-continuation
racket tests/run.rkt qemu-syntax
racket tests/run.rkt qemu-runtime

# 全量（含全部 QEMU，耗时较长）
racket tests/run.rkt --all
```

目录级 runner `rt/tests/run.rkt`、`scheme/tests/run.rkt`、
`scheme/state/tests/run.rkt` 作为原始目录入口保留；日常局部验证统一使用
`tests/run.rkt`。
