# 总体架构

## 1. 定位

编译器不是一串互相返回大对象的 pass，而是一个**翻译网 + 信息库**：

```text
                  ┌──────────────────────────────────────┐
                  │           Translate / Compile        │
                  │                                      │
 SourceUnit ─────▶│  Reader → Macro → Language Core      │
                  │              → Core IR → Backend     │
                  │              → World → Link/Image    │
                  └──────────────┬───────────────────────┘
                                 │ 读/写
                                 ▼
                  ┌──────────────────────────────────────┐
                  │           CompileStore               │
                  │  key = (EntityID, Facet)             │
                  │  value = 强类型记录                   │
                  │  deps / origin / diagnostics         │
                  └──────────────┬───────────────────────┘
                                 │ 派生
                                 ▼
                  ┌──────────────────────────────────────┐
                  │        View / Print Registry         │
                  │  summary / s-exp / deps / ...        │
                  └──────────────────────────────────────┘
```

- **翻译层**只负责把一种表示变成下一层需要的表示；
- **信息库**保存“某个实体在某方面的信息”，支持按需取用、依赖追踪、增量重算和打印；
- **视图层**把信息投影成可打印形式，其中 `sexp` 只是其中一种特殊能力。

## 2. 分层与职责

```text
源输入 / Source
  │  reader 翻译
  ▼
前端语法层 / Frontend Syntax
  │  macro 翻译
  ▼
语言语义层 / Language Semantics（rt 为第一实现）
  │  lower 翻译
  ▼
共享 Core IR
  │  backend 翻译
  ▼
目标代码 / Assembly + Metadata
  │  world/link 翻译
  ▼
World Artifact → Image Plan → Image
```

### 2.1 源与读取器层

负责把文本 SourceUnit 翻译成模块身份、语法节点、协议路径和源依赖。语言选择只决定使用哪套独立 reader 策略；reader 不决定值/类型/宏语义。

### 2.2 宏前端层

负责共享的卫生展开、phase 处理、require/provide 的宏/phase 投影和语言无关的模块图。它只理解 Syntax/Scope/Binding/Phase/Protocol 这些信息类别，不读写语言值/类型/标签语义。

### 2.3 语言语义层

rt 语言层负责把展开后的语言语法翻译为声明、类型/布局、类型化 AST、存储计划和 core IR 所需信息。不同语言拥有各自的这一步；共享的只有信息模型、module graph、core IR 和后端。

### 2.4 共享 Core IR 与后端

Core IR 是语言无关的机器相关中间表示。后端通过 `backend-profile` 提供 op schema、ABI/frame policy、emit/metadata 扩展点；共享引擎不出现 scheme 专用分支。

后端分析（CFG、liveness、weights、interference、allocation、spill、frame、final IR、asm）都是可查询的 per-function / per-module facet。

### 2.5 World / Link / Image 层

每个 world 独立产出 sections、exports、imports 和 raw ABI 描述；L2 boundary manifest 属于消费方语言侧；L3 image plan 负责选择 boot/entry/init-desc/context 和 section 顺序，最终组合为 image。

## 3. 信息模型摘要

完整定义见 [info-model.md](info-model.md)。每条跨层信息都由 `(entity, facet)` 定位：

```scheme
(info-key <entity-id> <facet>)
```

Entity 是稳定身份对象，Facet 是信息类别。每个 info entry 携带：

```racket
(struct info-entry
  (key        ; info-key
   value      ; 强类型记录
   producer   ; translator-id
   deps       ; (listof info-key)
   origin     ; srcloc | entity/provenance ref
   status))   ; complete | partial | failed
```

设计约束：

1. **一个 facet 只有一个主生产者**；消费者只读。
2. **同一个 Entity 的多类信息分 facet 存放**，不能把一个实体的所有信息塞进一个不可拆的大对象。
3. **跨实体引用只传 ID**，不复制对象；例如 `module/core` 只存 `function-id`/`global-id` 列表。
4. **诊断独立存放**，通过 owner/info-key/srcloc 关联；不混入语义 value。
5. **确定性**：集合 facet 的迭代顺序必须显式排序，不能依赖 hash 遍历顺序。

## 4. 全项目统一的两个基础标准

### 4.1 `srcloc`：报错与溯源标准

所有层共用 [info-model.md](info-model.md) 中定义的 `srcloc`：

```racket
(struct srcloc (source-id start end) ...)
```

规则：

- reader 创建的所有语法节点必须保留 `srcloc`；
- 宏展开生成的新节点尽可能继承触发 form 的 `srcloc`，合成关系记录在 origin/provenance；
- AST、place、asm、core instruction、诊断、布局/导出等凡是能追溯到用户源的地方都携带 `srcloc` 或可解析到 `srcloc` 的 origin；
- 诊断输出、调试打印和错误信息都只从这一个位置类型取值；
- 不使用显示文本/行列号解析来代替 `srcloc`。

### 4.2 卫生身份：名称与绑定判断标准

所有名称比较、绑定解析、声明身份和跨模块引用使用 [info-model.md](info-model.md) 定义的卫生身份模型：

```racket
(struct scope (id key kind interned?) ...)
(struct scope-set (scopes ids count code) ...)
(struct hname (space key spelling) ...)       ; identity = (space . key)
(struct module-key (path phase defined-sym) ...)
(struct local-key (name id) ...)
```

规则：

- 相等判断使用 `(space, key)` 或解析后的 `symbol-id`/`local-id`，不使用 `spelling`；
- `spelling` 只用于展示、导出名和诊断；
- 标识符的解析选择其 scope-set 的最大合法绑定子集，歧义报错；
- 语言层的声明、引用、类型字段、导入/导出都引用解析后的稳定 ID；
- 跨模块导入把本地标识符解析为 provider 的 `symbol-id`，不通过名称字符串匹配。

## 5. 翻译流与按需取用

### 5.1 逻辑依赖流

```text
source/unit
  -> module/draft, syntax/tree, module/protocol-forms, module/deps
  -> module/expanded-syntax, binding/scope, macro/*, module/protocol, module/graph
  -> module/declarations, symbol/declaration,
     (type-id, type/definition), (type-id, struct/layout),
     module/exports, module/imports, module/entry
  -> function/raw-ast, global/raw-init
  -> function/typed-ast, function/optimized-ast, function/constness
  -> function/storage
  -> module/core, function/core, global/core
  -> function/cfg, function/live-info, function/weights,
     function/ra-problem, function/allocation, function/spill-map,
     function/spill-plan, function/frame, function/final
  -> module/asm, module/data, module/metadata
  -> world/sections, world/exports, world/imports, world/artifact
  -> world/link-table, image/plan, image
```

这只是逻辑依赖，不是要求实现把所有信息一次性装进一个大对象。消费者通过 store 查询自己需要的 facet；实现可以先按稳定阶段顺序运行，同时记录依赖，为后续增量/按函数并行/局部打印留出结构。

### 5.2 多模块与多 world

- `ModuleId` 是模块命名空间；所有符号/函数/类型都属于一个模块。
- 多模块先按 provider-first 解析依赖，每模块独立产生声明与 core，之后可以合并/索引到程序级 core。
- `WorldId` 是链接层命名空间；每个 world 有自己的 sections/exports/imports。
- scheme world 与 rt world 只通过显式 L1 raw 符号/ABI 和 L2 boundary manifest 交互；`rt` 信息库不识别 scheme 语言语义。

## 6. 目录布局（建议）

```text
rebuild/
  README.md
  design/                  # 本目录
  core/
    info/                  # entity-id/facet/info-key/store/schema/view
    source/                # source-unit, srcloc, source map
    diagnostic/            # 诊断数据与边界
    module/                # module-id, protocol, graph, binding 基础
    syntax/                # syntax node / scope-world / hygiene
    types/                 # 类型与布局记录
    ir/                    # core IR 记录
    artifact/              # section/world/abi/image 记录
  frontend/
    reader/                # 混合选择器 + 独立 rt reader
    macro/                 # 共享宏前端
  rt/
    declare/ parse/ check/ optimize/ storage/ lower/
  backend/
    cfg/ live/ weights/ ra/ spill/ frame/ emit/
  link/
    world/ image/
  driver/                  # 不承载语义：解析选项、请求 facet、汇总/打印/落镜像
```

## 7. 顶层不变量

| ID | 不变量 |
|---|---|
| A1 | 跨层基本数据是强类型记录和 `(entity, facet)`；s-exp 仅作为 view |
| A2 | `srcloc` 是所有用户源错误、诊断和溯源的唯一位置类型 |
| A3 | 卫生身份（scope/hname/解析后 ID）是名称/绑定/声明身份的唯一判断标准；spelling 不参与身份相等 |
| A4 | 跨实体只传 ID；集合 facet 存 ID/索引，不内联实体对象 |
| A5 | 诊断是数据，不随 value 混传；异常只在 driver/CLI 边界转换 |
| A6 | 每个 facet 单一生产者、不可变值；消费者只读；deps 记录翻译关系 |
| A7 | 所有跨层集合输出必须确定顺序；不依赖 hash 迭代顺序 |
| A8 | rt/** 不依赖 scheme/**；共享 core/backend 不出现 scheme 专用分支 |
| A9 | 语言差异通过语言层 translator 和 profile 扩展点表达；共享 IR 保持语言无关 |
| A10 | 每层都可通过 view 注册表按实体/facet 打印；打印视图不可回灌为 translator 输入 |
