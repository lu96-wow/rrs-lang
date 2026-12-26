# RV64 backend implementation

机器层设计、阶段顺序与不变量以 [`../backend-v2/README.md`](../backend-v2/README.md)
为唯一真源。本目录是当前 RV64 实现。

## 模块

- `ir.rkt` — typed pre-RA pcode IR（含 `phome-addr` / `pframesize` / `psafepoint`）、
  固定尺寸、控制形式与 barrier 查询、pvreg 查询。
- `frame.rkt` — 共享 `frame-policy` / `frame-layout-plan` / 最终 `frame-facts`。
- `layout.rkt` — code-only layout 适配器，返回 per-item / label 地址。
- `relax.rkt` — RA 前分支/跳转单调松弛，只创建 pvreg scratch。
- `allocate.rkt` — relaxed-pcode CFG liveness、pvreg 干涉、barrier/safepoint
  must-slot 推导、home 分配（register/slot）与 safepoint live 集合。
- `convert.rkt` — concrete asm snippet -> typed pcode。
- `lower.rkt` — post-RA lowering，解析 phome/pframesize，检查 item 尺寸与 code
  layout 不变。
- `pipeline.rkt` — rt/srt/scheme 共享的 layout -> relax -> liveness/home allocation
  -> final frame facts -> lower 编排。
- `main.rkt` — 对外 re-export。
- `rt-frame.rkt` — rt 原始 frame 布局与 pre-frame 计划。
- `rt-emit.rkt` — rt pre-emitter，输出固定尺寸 pcode + data/metadata。
- `rt-compile.rkt` — rt 编排：emit -> relax -> allocate -> lower -> asm/image。
- `image.rkt` — 最终 data/metadata/code 布局、校验、绑定、编码。
- `target.rkt` — 平台 profile、寄存器角色、emitter scratch、image 常量。

## 测试

- `compiler/tests/backend/rv64-layout-relax-test.rkt`
- `compiler/tests/backend/rv64-alloc-test.rkt`
- `compiler/tests/backend/rv64-rt-pipeline-test.rkt`
- `compiler/tests/backend/rt-frame-test.rkt`
