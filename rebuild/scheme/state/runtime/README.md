# rebuild/scheme/state/runtime

scheme 状态管理的 runtime 侧实现（rt 源文件 `.rt`，由 rt 前端/后端编译；当前已实现
`state-abi.rt`，其余 planned）。

文件：

- `state-abi.rt` — 已实现：状态常量/字段偏移/size/flags（零参宏），与
  `../compiler/layout.rkt` 由 golden 测试锁定；
- `control.rt` — prompt/winder/mark/continuation/escape/composable 状态转移 helper；
- `snapshot.rt` — snapshot arena 分配/回收/扫描/owner/free-list/live-mark/sweep；
- `gc.rt` — scheme 状态 GC 编排：活动栈/有界快照/控制对象/根表精确扫描；
- `roots.rt` — global roots 表登记与扫描；
- `init.rt` — scheme state（world-context/runtime-state/stack A-B/heap/snapshot arena）
  初始化；
- `boundary.rt` — per-call boundary-state 保存/恢复与 hidden trailing 参数协议。

规则：

- 用 rt 源语言实现，不靠编译器生成大段状态 asm；
- 遵守 leaf/may-gc? 与 home-slot GC-safe 协议；
- 与 `../compiler/layout.rkt` 保持一致；
- 下一阶段 Chez stack reify 只替换 snapshot 后端实现，不污染 control/roots/boundary 契约。
