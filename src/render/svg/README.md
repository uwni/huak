# render/svg

SVG 导出增强层：负责网格填充的栅格化/矢量三角化、透明度图层样式表注入以及连续 CSS/SMIL 动画编码。

## 文件与子目录分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `raster.zig`、`raster/` | 纯 Zig 2×2 SSAA 补丁/扇形/颜色补丁并行栅格化器（带边界抗黑边扩张与精确矢量 `<clipPath>`） |
| `mesh.zig` | SVG 矢量三角网格回退模式（线性渐变拟合与不透明三角形接缝微扩） |
| `styles.zig` | 透明度图层 CSS 规则与网格标签样式注入 |
| `animation.zig`、`animation/`、`CssEncoder.zig`、`SmilEncoder.zig`、`values.zig`、`xml.zig` | SVG DOM 解析与 CSS/SMIL 关键帧动画编码 |

## 测试

对应单元测试位于 [../tests/svg/](../tests/svg/)，随 `backend` 套件运行。
