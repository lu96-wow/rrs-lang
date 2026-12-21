# rebuild design

本目录描述下一代编译器的架构与数据契约，是实际重构时的第一参考。`history/` 只用于对照旧实现和旧形状，不作为新契约。

## 文档约定

1. 所有跨层信息都用强类型记录和 Entity/Facet 描述；文档中的 Racket `struct` 为语义示意，不要求逐字段照抄实现。
2. 每份层文档必须说明：
   - 该层负责的翻译功能；
   - 消费的 facet/实体；
   - 产生的 facet/实体及关键字段；
   - 下一层真正需要的信息；
   - 诊断与溯源要求；
   - 可打印视图关注点。
3. 所有用户源相关的位置统一使用 `srcloc`；所有名称/绑定/声明身份统一使用卫生作用域身份（`hname` / `ScopeSet` / `BindingKey`）解析出的稳定 ID。
4. 跨实体引用只传 ID；集合 facet 只保存有序 ID 或索引，不内联对象。
5. 诊断是数据：pass/translator 返回或写入诊断存储，只有在 driver/CLI 边界才转换为异常或文本输出。
6. 打印是派生视图：任何 `view/sexp` 都不能成为 translator 的输入。

## 索引

| 文档 | 内容 |
|---|---|
| [architecture.md](architecture.md) | 总分层、翻译网、编译流、依赖方向与顶层不变量 |
| [info-model.md](info-model.md) | Entity/Facet/InfoKey/CompileStore、ID、srcloc、卫生身份、诊断与溯源 |
| [frontend-reader.md](frontend-reader.md) | SourceUnit、混合读取器、rt reader、模块语法、协议路径与依赖 |
| [frontend-macro.md](frontend-macro.md) | 语法/作用域、phase 值、宏展开、模块协议与 module graph |
| [rt-language-core.md](rt-language-core.md) | 声明、类型/布局、raw/checked/optimized AST、storage plan、core lowering |
| [compile-core.md](compile-core.md) | core IR、CFG/liveness/RA/spill/frame、最终 IR、asm 与数据项 |
| [world-image.md](world-image.md) | world artifact、L1/L2/L3、image plan、镜像与跨世界边界 |
| [printing.md](printing.md) | facet schema、可打印视图注册表、查询和输出规则 |
| [scheme-layer.md](scheme-layer.md) | scheme 语言层：reader/macro 接入、frontend、lowering、runtime 与两 world 边界 |
| [scheme-state.md](scheme-state.md) | scheme 复杂语言状态：布局/GC/控制/snapshot/boundary-state |
| [migration-history.md](migration-history.md) | 旧 history 形状到新 Information Model 的映射 |
| [implementation-plan.md](implementation-plan.md) | rt 迁移分层边界与实施契约 |
| [scheme-implementation-plan.md](scheme-implementation-plan.md) | scheme 迁移分层边界与实施契约 |

## 硬约束速览

- `rt/**` 不得依赖 `scheme/**`。
- 共享编译器核心不出现 scheme 专用语义分支；语言差异通过语言层和 profile 表达。
- Entity 身份不能依赖显示字符串；显示字符串变化不能改变绑定/链接身份。
- 每一层的最终输出都必须能通过 facet 查询到；不能有只存在于 translator 内部、下一层无法按契约取用的隐式信息。
