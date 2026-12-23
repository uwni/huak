# render

将不可变的 `drawing.DisplayList` 场景渲染并导出为 SVG、PDF 或连续 SVG 动画的后端适配层。

## 依赖边界

- **允许依赖**：`@import("drawing")`、`libtypst`、`xml_parser`、`workers`、`../animation/`。
- **严格禁止**：禁止依赖 `language` 或 `tooling`；所有输入均为纯几何与样式数据，不接触脚本 VM。
- **对外入口**：[root.zig](root.zig)（即 `huak.render`）。

## 子模块分工

| 子模块 | 职责 |
| --- | --- |
| [typst/](typst/README.md) | 将 `DisplayList`、物理笔迹与排版帧编码为 `libtypst` 原生场景并调度网格/图层导出 |
| [svg/](svg/README.md) | SVG 补丁栅格化（2×2 SSAA）、三角化线性渐变回退、样式注入与 CSS/SMIL 动画编码 |
| [pdf/](pdf/README.md) | Typst 无法原生表达的 Type 7 补丁网格（含不透明 RGB、恒定透明度与 Luminosity `/SMask`）单页 PDF 编码器 |

## 测试

单元测试与夹具集中在 `tests/` 目录下，随 `backend` 套件运行：

```sh
zig build test -p "$(mktemp -d)" -Dsuite=backend
```
