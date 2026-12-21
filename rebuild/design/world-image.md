# World / Link / Image 层与跨世界边界

本层把编译后的 world 产物组合成可加载镜像。它分成三个正交契约：

- **L1**：raw symbol/section/export/import/ABI 与 world-artifact；
- **L2**：消费方语言侧的 boundary manifest（scheme 调用 rt 时的转换/状态/GC 语义）；
- **L3**：boot/entry/init-desc/context 与 image-plan 组合。

## 1. World 实体与产物

```racket
;; world-id / image-id 定义见 info-model.md。

(struct world-artifact
  (link-abi        ; L1 协议版本
   world           ; world-id
   sections        ; (listof section)
   exports         ; (listof export-entry)
   imports)        ; (listof import-entry)
  ...)

(struct section
  (name            ; symbol
   kind            ; code | data | hole
   align           ; positive integer
   items)          ; (listof asm-item | data-item)
  ...)
```

Facet：

| Facet | Value | 作用 |
|---|---|---|
| `(world, world/sections)` | `(listof section)` | 物理 section |
| `(world, world/exports)` | `(listof export-entry)` | 对外 raw 符号/ABI |
| `(world, world/imports)` | `(listof import-entry)` | 对其它 world 符号的显式声明 |
| `(world, world/abi-layout)` | `abi-layout` | 冻结 raw ABI 块尺寸/槽偏移/对齐（由共享 raw ABI 单一来源派生） |
| `(world, world/artifact)` | `world-artifact` | 可独立序列化/链接的产物 |
| `(image, image/plan)` | `image-plan` | L3 组合计划 |
| `(image, image)` | `image` | 最终加载镜像 |

`world-artifact` 是真正的持久化/交换 artifact，可以定义明确的 encode/decode；调试 s-exp view 只是可选视图，不是交换协议。

world 组合层除了模块导出，还会生成/提供 L3 所需的组合导出（例如 boot、
entry、init-desc、world-context、rt-stack/rt-arena 等 data/anchor exports）。这些导出与模块导出一样通过 L1 export 记录表示，属于 artifact 构建策略，不进入语言语义 facet。

## 2. L1：符号/ABI 描述

### 2.1 Label / Code ABI

```racket
;; link-label 统一使用 compile-core 的 `label` 记录（parts 为符号/字符串/整数/
;; 嵌套 label）；链接前规范化并比较 chain。

(struct code-abi
  (frame-size
   header
   params            ; (listof code-abi-param)
   ret)              ; code-ret
  ...)

(struct code-abi-param
  (index offset kind width align)
  ...)                ; kind = raw | sret

(struct code-ret
  (kind width)        ; kind = void | raw；void 时 width=#f
  ...)
```

### 2.2 Export / Import

```racket
(struct code-export
  (symbol            ; label
   abi)              ; code-abi
  ...)

(struct data-export
  (symbol
   size
   align)
  ...)

(struct anchor-export
  (symbol
   section-name
   position)         ; start | end
  ...)

(struct code-import
  (symbol
   abi)
  ...)

(struct data-import
  (symbol
   size
   align)
  ...)

(struct anchor-import
  (symbol
   section-name
   position)
  ...)
```

L1 明确不包含：

- 转换类型（fixnum/boolean/addr 等）；
- leaf/may-gc?、live-map、GC roots；
- boundary-state / state 槽语义；
- world-context/runtime-state/init-desc 字段布局；
- continuation/prompt/winder/mark/snapshot 状态；
- 语言级 require/provide 名字空间语义。

L1 只描述 raw 链接。语言值转换/GC 策略属于 L2 消费方 manifest。

## 3. L2：消费方 Boundary Manifest

L2 是语言侧（scheme）调用另一个 world（rt）时的编译期契约，不进入 L1 export：

```racket
(struct boundary-manifest
  (link-abi
   entries)          ; (listof boundary-entry)
  ...)

(struct boundary-entry
  (symbol            ; 目标 L1 code export 身份
   args              ; (listof conversion-type)
   ret               ; conversion-type
   state-param       ; #f | 0-based rt param 下标
   flags)            ; barrier-flags：leaf | may-gc?
  ...)
```

`conversion-type`：

```text
raw     ; 8B 不透明 word
addr    ; 8B raw 地址 word
fixnum  ; scheme tagged fixnum <-> raw 64-bit
boolean ; scheme bool <-> raw 0/1
void    ; 结果转换（仅 ret）
```

校验规则：

- entry 必须解析到唯一 L1 `code-export`；
- `len(args) + (state-param 存在 ? 1 : 0) = rt code-abi 参数个数`；
- 所有 rt 参数都是 `(kind raw) (width 8)`；
- `ret=void` 要求 rt code-ret `void`；否则要求 raw 8；
- `may-gc?` 必须提供整数 `state-param`；
- 结构性/ABI 错误形成诊断，在 driver 边界抛出。

L2 manifest 只被语言 compiler/lowering 消费；world/link/image 层不解释转换或 GC flags。

## 4. L3：Image Plan 与 Image

### 4.1 ImagePlan

```racket
(struct image-ref
  (world-id
   symbol)            ; label
  ...)

(struct image-plan
  (link-abi
   worlds             ; (listof world-id)，确定顺序
   boot               ; image-ref，镜像入口 code export
   entry              ; image-ref，被启动 world 的入口 code export
   init-desc          ; image-ref，冻结 init-desc data export
   context            ; image-ref，冻结 world-context data export
   section-order)     ; ((world-id section-name) ...)，完整无重复
  ...)
```

约束：

- `worlds` 与实际提供的 artifacts 一一对应；
- boot/entry 必须是 code export；init-desc/context 必须是 data export；
- init-desc/context 尺寸/对齐与冻结布局一致（见 §5）；
- `section-order` 覆盖所有 artifact sections 恰好一次；boot section 最先；
- 所有 code section 在 data/hole section 前；
- 跨 artifact 引用先通过 L1 validate world links，再由 L3 校验组合。

### 4.2 Image

```racket
(struct image
  (base              ; 加载基址
   entry             ; 入口地址
   segments          ; (listof image-segment)
   symbols           ; ((link-label . address) ...)
   bytes)            ; 最终 flat image bytes
  ...)

(struct image-segment
  (name              ; section 名
   kind              ; code | data | hole
   start             ; 地址
   size
   bytes)            ; hole 为空 bytes 或 #f
  ...)
```

`image` 是最终产物；可打印 view 中 bytes 显示摘要/长度，不能把整个镜像当普通调试数据。

## 5. 冻结 raw 块与布局所有权

以下块由 L3 共享契约定义，布局常量必须有单一来源：

### 5.1 world-context

```text
world-context: 208B，16B 对齐
  rt 槽：rt-seg 48 / rt-slim 56 / rt-sfp 64 / rt-arena-lim 72 / rt-arena-ap 80
  各 world 共享字段：seg/slim/sfp/heap 等（由共享 raw ABI 声明）
  per-process ctx / boundary 相关字段由共享 ABI 声明
```

### 5.2 init-desc

```text
init-desc: 176B，8B 对齐
  entry-world / entry / context / runtime-state / code-map /
  underflow-entry / global-roots / stack-arena / ... /
  rt-stack / rt-arena / snapshot-arena 等槽
```

布局所有权：

- `rt/compiler/core` 的共享 raw ABI 模块拥有尺寸、槽偏移、对齐；
- 消费方 world（如 scheme/state）只从该单一来源派生自己的别名，不重复写魔法数；
- layout golden/manifest 测试锁定数值；
- 这些布局信息也可以作为 `world/abi-layout` facet 保存，供打印/校验/生成 asm 使用。

## 6. World link 校验与链接表

```racket
(struct world-link-table
  (exports           ; 已解析/规范化 exports
   imports)          ; 已解析/规范化 imports（指向 (world, symbol)）
  ...)
```

`validate-world-links` 检查：

1. artifact/link-abi/section/export/import 形状；
2. section 名和 export 符号跨 artifact 唯一；
3. code/data export 的 label 在本地 section 定义；anchor export 的 section 存在；
4. imports 解析到另一个 artifact 的唯一 export；
5. kind/ABI/size-align/section-position 精确匹配；
6. 拒绝 self-import 与未声明跨 artifact 引用；
7. 为 anchor exports materialize section label。

链接后的 section 顺序由 image-plan 的 `section-order` 决定；L3 不重新解释符号解析规则。

## 7. 跨世界调用与状态边界（scheme/rt）

为后续 scheme 预留的显式信息，不进入 rt 语义核心：

- L1 `world/exports`：rt helper 的 raw code/data ABI；
- L2 `boundary/manifest`：scheme 编译器的转换/state-param/leaf/may-gc? 表；
- scheme lowering 产生 `boundary/call` facade（目标 symbol、转换、state 槽、live-map 发布策略）；
- scheme/state 拥有布局/GC/控制/快照 facet；
- rt 只消费 raw ABI、section、memory/GC raw helper 参数，不理解 scheme tagged value 或控制状态语义。

规则：

- 跨世界调用必须显式声明参数/结果转换、state-param、leaf/may-gc?；
- `rt` 后端不出现 scheme 专用 op 分支；
- scheme 通过显式 `boundary-call` 或 raw helper 调用 rt；
- `rt/**` 不依赖 `scheme/**`。

## 8. 下一层需要什么

Driver / CLI 需要：

1. `(image, image/plan)` 校验后的组合计划；
2. 各 world 的 `world/artifact`（sections/exports/imports）；
3. `(image, image)` 与 symbols/bytes；
4. `(world, world/link-table)` 摘要；
5. 诊断与必要的打印视图。

加载器/QEMU 只需要最终 `image` 的 base/entry/segments/bytes。

## 9. 可打印视图

- `world/artifact`：按 world、sections、exports、imports 打印；items 只显示摘要或按需展开；
- `world/link-table`：打印已解析 import/export 表；
- `image/plan`：打印 worlds/boot/entry/init-desc/context/section-order；
- `image`：打印 base/entry/segments/symbols 和 bytes 长度/摘要；
- `world/abi-layout`：打印冻结块尺寸/槽偏移/对齐；
- 正式持久化（如 `.world` 文件）应使用 artifact 的显式 encode/decode，不用 debug view。

## 10. 不变量

| ID | 不变量 |
|---|---|
| WL1 | L1 只含 raw symbol/section/ABI；不含转换、GC、语言语义 |
| WL2 | L2 只属于消费方语言编译器；不进入 image plan；不进入 L1 export |
| WL3 | L3 只做 world 组合与 boot/section 放置；不重新解释跨 artifact 符号解析 |
| WL4 | 所有跨 artifact 引用必须显式 import/export，禁止隐式符号解析 |
| WL5 | init-desc/world-context 尺寸/槽偏移单一来源，并有 golden/manifest 校验 |
| WL6 | world-artifact 可显式序列化/读回并校验；打印 view 不是持久化格式 |
| WL7 | 跨世界调用必须显式声明 ABI/转换/state/GC 策略；rt 不解释 scheme 语义 |
