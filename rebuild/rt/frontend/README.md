# rebuild/rt/frontend

rt 语言前端。

## 职责

- 独立 rt reader/loader（拒绝 quote/quasiquote，加载 rt 默认语法模块）；
- 纯 s-exp pass：`declare -> parse -> check -> optimize -> storage -> lower`；
- 多模块 value/type require/provide 投影与 core 合并；
- 输出共享 core IR。

不包含 scheme 语言规则、tagged value、GC 或控制状态。
