# rebuild/rt/tests

rt 层测试。分类见 `../../design/testing.md`；入口：

```sh
cd rebuild && racket tests/run.rkt rt
```

可细分为 `rt-common` / `rt-frontend` / `rt-syntax` / `rt-backend`。

## 覆盖

- `common/`、`graph/`、`macro/`：数据工具、模块图、宏前端/投影；
- `rt/`：reader/frontend/多模块/optimizer/lower/聚合/sret/asm/constant/fnptr；
- `syntax/`：按语法章节组织的 rt 全语言正例（全管线编译 + QEMU 输出）与负例
  矩阵；覆盖矩阵见 `syntax/README.md`；
- `core/`、`flow/`、`driver/`：shared backend/flow/IR/frame/emit/relax/image/
  linker/profile/driver；
- rt runtime 原语与 QEMU smoke。

测试路径从 `rebuild/` 根解析，可独立于外层目录运行。
