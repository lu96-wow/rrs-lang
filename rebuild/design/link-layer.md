# 跨世界连接层（L1 / L2 / L3）

> 状态：
> - L1 符号连接层：已实现（`rt/compiler/core/{link-contract,world,linker}.rkt`）。
> - L2 scheme boundary manifest 契约：已实现纯 s-exp 形状与 ABI 校验
>   （`scheme/compiler/boundary/manifest.rkt`）；scheme import 投影与 lowering 已接入。
> - rt/scheme 分离模型与边界状态契约见 `separation-model.md`。
> - L3 boot/image composition：已实现 rt-only 与 scheme+rt 双 world
>   （`rt/compiler/core/image-plan.rkt`）：`image-plan` 形状/校验、
>   `init-desc`/`world-context` 冻结尺寸检查、显式 section 排序、anchor
>   materialization 与 `compose-image`；rt driver 与 scheme driver 均由 image-plan
>   驱动。scheme world 的 boot/`__init`/`init-desc`/world-context 与 boot-owned
>   memory sections 由 `scheme/state/compiler/world-init.rkt` 生成并导出为 L1
>   code/data export，rt world 提供 runtime 函数 exports；scheme world 显式
>   import 这些 rt symbols。
>
> 目标：独立编译的世界只通过“带 raw ABI 描述的符号 + 消费方 manifest +
> 显式 image/boot plan”组合，连接层不承载任何语言值/GC/控制状态语义。

## 1. 三层边界

| 层 | 所在位置 | 回答的问题 | 明确不包含 |
|---|---|---|---|
| L1 符号连接 | `rt/compiler/core/` | 有哪些 section/export/import，raw code/data/anchor 形状是什么 | 转换类型、leaf/may-gc?、GC 根、live-map、boot 槽内容 |
| L2 消费方 manifest | `scheme/compiler/boundary/` | scheme 如何调用某个 rt 函数：参数/结果转换、state 参数位置、是否发布 live-map | section 放置、entry 选择、boot/init-desc 组合、GC 根扫描策略 |
| L3 image/boot 组合 | `rt/compiler/core/` | 哪些 world artifact 组合成镜像，entry/boot/init-desc/context 选谁，section 如何摆放 | 参数转换、GC 标志、continuation/prompt/winder 状态机 |

依赖方向：

```text
L3 -> L1
L2 -> L1（只读取 code export 的 raw ABI）
scheme compiler lowering -> L2 -> L1
L1 不知道 L2/L3；L2 不知道 section 物理布局；L3 不解释 L2 的转换/flags
```

## 2. L1（已实现）

### 2.1 world-artifact

```scheme
(world-artifact
  (link-abi 1)
  (world <symbol>)
  (sections (<section> ...))
  (exports (<export> ...))
  (imports (<import> ...)))
```

`link-abi` 是此 s-exp 协议版本；`world` 是通用世界标签，不硬编码 rt/scheme。

### 2.2 section

```scheme
(section
  (name <symbol>)
  (kind code | data | hole)
  (align <positive-int>)
  (items (<asm-item> | <data-item> ...)))
```

### 2.3 export

```scheme
;; code
(export
  (symbol (rt.objects object-alloc))
  (kind code)
  (abi
    (frame-size 64)
    (header 24)
    (params
      ((param (index 0) (offset 24) (kind raw) (width 8) (align 8))
       ...))
    (ret (kind raw) (width 8))))

;; data
(export (symbol (rt.globals counter)) (kind data) (size 8) (align 8))

;; section anchor
(export
  (symbol scheme-heap-a)
  (kind section-anchor)
  (section scheme-heap-a)
  (position start))
```

`ret` 形状：`(ret (kind void))` 或 `(ret (kind raw) (width 8))`。
code ABI 只有 raw 帧布局信息，没有参数转换、GC 标志或 live-map。

### 2.4 import

```scheme
(import (symbol (rt.objects object-alloc)) (kind code) (abi <code-abi>))
(import (symbol (rt.globals counter)) (kind data) (size 8) (align 8))
(import (symbol scheme-heap-a) (kind section-anchor)
        (section scheme-heap-a) (position start))
```

规则：

- 跨 artifact 的 asm/data 符号引用必须声明为 import；
- import 必须解析到另一个 artifact 的唯一 export；
- kind 与 ABI/size/align/section-position 必须精确匹配；
- 禁止 self-import。

### 2.5 符号/label

```scheme
<label> ::= <atom> | (<label> ...)
<atom>  ::= symbol | string | integer
```

与 asm label-chain 一致，规范化后比较。

### 2.6 L1 明确不包含

- `leaf` / `may-gc?` / live-map / GC roots；
- `fixnum` / `boolean` / `addr` 等转换类型；
- `boundary-state` / per-call state 槽语义；
- `world-context` / `runtime-state` / `init-desc` 字段布局；
- continuation/prompt/winder/mark/snapshot 状态；
- trampoline/mailbox/参数转换逻辑；
- 语言级 require/provide 名字空间语义；
- 世界方向策略与 entry/section 放置（由 L3 image plan 决定）。

### 2.7 rt 侧 GC 无关约定

- rt 语言不再有 `boundary-export` 等 scheme-facing 声明；
- rt 函数需要调用上下文时使用显式 raw 参数（如 `(b64 ctx)`；may-gc? helper 从 `ctx.wc-boundary-state` 取得当前 boundary-state）；
- rt 编译器只根据 frame-layout 生成 raw code ABI：
  `frame-size / header / raw params / raw|void ret`；
- rt world 的 exports 来自 module `provide` 的函数/全局（按模块与声明顺序确定性生成）；
- rt artifact 的 imports 正常为空；
- rt exports 不携带 leaf/may-gc? 等标志。

## 3. L2 scheme boundary manifest（契约已实现）

模块：`rebuild/scheme/compiler/boundary/manifest.rkt`
测试：`rebuild/scheme/tests/boundary/boundary-manifest-test.rkt`

### 3.1 可打印形状

```scheme
(scheme-boundary-manifest
  (link-abi 1)
  (entries
    ((boundary-entry
       (symbol (rt.objects object-alloc))
       (args (raw))
       (ret raw)
       (state-param 1)
       (flags (may-gc?)))
     (boundary-entry
       (symbol (rt.math inc))
       (args (fixnum))
       (ret fixnum)
       (state-param #f)
       (flags (leaf))))))
```

字段固定且规范化顺序为 `symbol / args / ret / state-param / flags`；
`entries` 中 symbol 唯一，round-trip 序列化保持确定顺序。

### 3.2 转换类型

参数转换类型（`args`）：

- `raw`：8B 不透明 word，不做转换；
- `addr`：8B raw 地址 word（当前与 raw 同宽，语义上表示地址）；
- `fixnum`：scheme tagged fixnum 与 raw 64-bit word 互转；
- `boolean`：scheme 布尔值（`#f`/`#t`）与 raw 0/1 互转。

结果转换类型（`ret`）：以上四种，再加：

- `void`：无返回值（对应 rt `(ret (kind void))`）。

`args` 只列 scheme 可见参数，不包含 state 参数。

### 3.3 `state-param`

`state-param` 是 `#f` 或 rt 函数 `params` 中的 0-based 下标：

- `#f`：没有 state 参数，`args` 与 rt params 一一对应；
- 整数 `i`：scheme 编译器在 rt 第 `i` 个参数位置写入当前 per-process `ctx`
  句柄（raw 8B）；rt helper 通过 `ctx.wc-boundary-state` 取得当前 per-call
  boundary-state（槽本身留在可搬移的 scheme caller frame 中，由 GC 搬栈时通过
  `ctx.wc-boundary-state` 更新）；`args`（长度 = rt params - 1）按顺序映射到其余
  rt 参数。

这样 rt helper 的上下文参数是显式 raw 形参（例如 `(b64 ctx)`），位置由 L2
声明，不依赖隐藏尾参数的硬编码假设；L1 只看到普通 raw param。

### 3.4 flags

`flags` 必填为以下二者之一：

- `(leaf)`：不发布 return-point live-map，调用点可跳过 live-map 写入；
- `(may-gc?)`：调用前把当前 return-point live-map 发布到 per-call
  boundary-state，并**必须**提供整数 `state-param`。

flags 只属于 scheme lowering 的 safepoint/live-map 策略；不写入 L1 export，
不参与 L1 ABI 匹配。

### 3.5 校验规则

`validate-scheme-boundary-manifest` 做结构性校验（非法形状抛参数错误）：
manifest 版本、字段顺序、entry 符号唯一、转换类型、state-param 类型、
flags 集合以及 `may-gc? -> state-param` 约束。

`boundary-manifest-diagnostics` 对照 L1 `exports` 返回可打印 `diagnostic` 列表
（`kind 'boundary`，`who 'scheme-boundary`）：

1. entry symbol 必须解析到唯一 L1 export，且 `kind = code`；
2. rt param 数量必须等于 `len(args) + (state-param 是否存在 ? 1 : 0)`；
3. `state-param` 下标必须在 rt params 范围内；
4. 所有 rt param 必须是 `(kind raw) (width 8)`（state 参数同样）；
5. 用户参数按顺序映射到除 state-param 外的 rt params；
6. `ret = void` 要求 rt ret `(kind void)`；其余要求 rt ret
   `(kind raw) (width 8)`；
7. 结构性错误和 ABI 错误都作为诊断数据返回，异常只在 driver 边界抛出。

当前模块已接入 scheme imports 投影与 lowering：显式 boundary-call 使用 manifest
的 `symbol/args/ret/state-param/flags`；scheme 内部 GC slow path 使用
`scheme/state/compiler/gc-abi.rkt` 的显式 state-param 常量。built-in primitive
helper 也已统一到同形状的 scheme 侧 manifest：`scheme/compiler/boundary/helpers.rkt`
登记 116 个 objects/numbers/hash/symbol helper，`lower/boundary.rkt` 的
`emit-runtime-helper-call!` 以该表为唯一 ABI 真源；lowering 调用点只传实参，
不再重复声明 ret/param/flags。

## 4. L3 boot/image composition（首片已实现）

模块：`rebuild/rt/compiler/core/image-plan.rkt`
测试：`rebuild/rt/tests/core/image-plan-test.rkt`

rt driver 与 scheme driver（`scheme/compiler/driver.rkt`）都已通过
`compose-image` + `image-plan` 生成镜像；双 world（scheme + rt）boot/init-desc/
dispatch 与 QEMU 运行已打通。

### 4.1 可打印形状

```scheme
(image-plan
  (link-abi 1)
  (worlds (rt scheme))
  (boot (ref rt boot))
  (entry (ref scheme (scheme main)))
  (init-desc (ref rt init-desc))
  (context (ref rt world-context))
  (section-order ((rt boot)
                  (scheme scheme-text)
                  (rt rt-text)
                  (rt rt-data)
                  (scheme scheme-data)
                  (rt boundary-rodata)
                  (rt world-context)
                  (rt rt-stack)
                  (rt rt-arena))))
```

其中 `ref` 形状为 `(ref (world <symbol>) (symbol <link-label>))`。

- `worlds`：参与组合的 world 标签，顺序确定；
- `boot`：镜像入口 code export，boot stub 所在 section 必须最先放置；
- `entry`：被启动的 world entry code export（rt-only 时为 `(rt main)` 或
  `#%image-init` 绑定的导出）；
- `init-desc` / `context`：L1 data export，分别指向冻结的 176B `init-desc` 与
  208B `world-context` 块（尾部 8B padding，16B 对齐）；
- `section-order`：对每个 artifact section 的完整、无重复排序，用
  `(world section-name)` 引用。

### 4.2 校验与组合规则

`validate-image-plan` / `validate-image-plan-against-artifacts`（已实现）检查：

1. `link-abi` 正确，字段形状/顺序固定；
2. `worlds` 与实际传入的 artifacts 一一对应，world 标签唯一；
3. `boot`、`entry` 解析到 kind `code` 的 L1 export；`init-desc`、`context`
   解析到 kind `data` 的 L1 export；
4. `init-desc` export 的 `size/align` 匹配冻结布局（176B/8B），`context`
   匹配 208B/16B；字段偏移仍由 `rt/compiler/core/rt-abi.rkt` 单点拥有；
5. `section-order` 必须恰好覆盖所有 artifact sections 各一次；boot section
   排在最前，所有 code section 在 data/hole section 之前；
6. boot export 必须在 boot section 中定义；该 section 的首个 label 可作为镜像
   entry label；
7. 所有引用先经过 L1 `validate-world-links`/import 校验，L3 不重新解释跨
   artifact symbol 解析规则。

`compose-image`（已实现）流程：

```text
artifacts + image-plan
  -> validate-world-links            ; L1 校验与 link table
  -> validate-image-plan             ; L3 校验
  -> materialize section-anchor      ; L1
  -> reorder sections per plan       ; L3，确定性顺序
  -> link-sections #:entry-label boot export
  -> image
```

### 4.3 所有权划分

- **L3 / rt/compiler**：验证 init-desc/context 块尺寸与 section 放置、驱动
  L1 linker、检查最终 image 包含 boot/entry/init-desc/context 符号（rt-only 与
  scheme+rt 双 world 均已实现）；同时提供 rt-only boot/init-desc 实现；
- **scheme/state/compiler**：`world-init.rkt` 生成 scheme world 的 boot stub、
  dual-world `__init` asm（调用 `scheme.world-init/{rt,scheme}-world-init`）、
  `init-desc` scheme 专属槽（`entry-world=0`、runtime-state/code-map/
  underflow-entry/global-roots/arenas/heaps/rt memory）、entry dispatch 与
  boot-owned memory sections；scheme driver 负责选取 world composition 并调用
  通用 L3 `compose-image`；
- **L1**：只负责 section/export/import/link-abi，不生成也不读取
  `init-desc`/`world-context` 字段语义；
- **L2**：不进入 image plan；manifest 由 scheme compiler 单独针对 L1 code exports
  校验。

## 5. L1 linker 校验（已实现）

`validate-world-links` / `link-world-artifacts` 做：

1. 校验 artifact、section、export/import 形状和 link-abi；
2. section 名、export 符号跨 artifact 唯一；
3. code/data export 的 label 必须在本地 sections 定义，anchor export 的 section 必须存在；
4. 解析 imports，并校验 kind / code ABI / data size-align / anchor section-position；
5. 拒绝 self-import 与未声明的跨 artifact 引用；
6. 为 section-anchor exports materialize 对应 label；
7. 按确定性 section 顺序合并并 relax/image。

`validate-world-links` 返回可打印摘要：

```scheme
(world-link-table
  (exports (((a main) a code) ...))
  (imports (((b (a main) a) ...))))
```
