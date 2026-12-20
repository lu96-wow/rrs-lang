# rebuild/rt/frontend

rt 语言前端。

## 职责

- 独立 rt reader/loader：自带 lexer/datum/syntax/module/loader，不共享 scheme
  reader 核心或语言策略；拒绝 quote/quasiquote，支持 shorthand module、默认语法
  模块注入、相对 require 路径解析与文件依赖加载；
- 接收共享宏前端输出的 `macro-program` / `macro-module`；
- 纯 s-exp pass：`declare -> parse -> check -> optimize -> storage -> lower`；
- 多模块 value/type require/provide 投影与 core 合并；
- 输出共享 core IR。

不包含 scheme 语言规则、tagged value、GC 或控制状态。
