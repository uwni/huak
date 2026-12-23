# drawing/region

二维曲线区域的布尔运算、偏移、描边轮廓规范化与覆盖区域计算，对外通过 [root.zig](root.zig)（即 `drawing.region`）暴露。

## 文件与子目录分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `root.zig` | 公开入口与参数校验：`combine`（并/交/差/异或）、`offset`、`stroke`、`profileStroke`、`clipRegion`、`clipLines`、`windingAt` |
| `boolean.zig`、[boolean/](boolean/README.md) | 源自 Paper.js 的纯 Zig `f64` 曲线布尔引擎（坐标归一化、求交、平面图、绕数与轮廓恢复） |
| [pathops/](pathops/README.md) | 源自 Skia PathOps 的高精度曲线求交与绕数辅助 |
| `stroke.zig`、`stroke/` | 定宽与变宽轮廓追踪及规范化 |
| `coverage.zig` | 解释 `DisplayList` 样式、变换、填充规则与裁剪，计算实际墨域覆盖路径 |

## 测试

单元测试位于 [../tests/region/](../tests/region/)，集成回归位于顶层 `tests/region/`，通过 `-Dsuite=geometry`、`-Dsuite=region`、`-Dsuite=region_operations` 运行。
