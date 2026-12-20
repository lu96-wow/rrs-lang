# rebuild/rt/frontend

rt 语言前端（已迁入；来自 `history/compiler/lang/rt/` 与 reader 选择器相关部分）。

职责：

- 独立 rt reader/loader（拒绝 quote/quasiquote，rt 默认语法模块）；
- 纯 pass：`declare -> parse -> check -> optimize -> storage -> lower`；
- 多模块 value/type require/provide 投影与 core 合并；
- 输出共享 core IR。

不包含 scheme 语言规则、tagged value、GC/控制状态。
