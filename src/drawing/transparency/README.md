# drawing/transparency

透明度拍平引擎（对应 `object.flatten_transparency`）：将含半透明颜色、渐变、网格、分片颜色场与透明度图层的 `DisplayList` 转换为在指定纸色上视觉等价的纯不透明 `DisplayList`，对外通过 [../transparency.zig](../transparency.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `../transparency.zig` | 公开入口 `flatten`、预乘 Porter–Duff `over` 运算与近似报告（`Approximations`） |
| `reading.zig`、`levels.zig`、`visibility.zig`、`coverage.zig` | 场景树解析、按绘制顺序分层的平面覆盖裁剪与重叠筛选 |
| `paints.zig`、`axis.zig`、`coordinates.zig`、`stops.zig`、`Derivative.zig` | 渐变合成表达式、同轴/异轴投影、停点扫掠与曲率估计 |
| `linearity.zig`、`bilinear.zig`、`planar.zig`、`reduction.zig`、`proof_budget.zig` | 有理多项式仿射/双线性精确性证明（含受限工作预算） |
| `meshes.zig` | `Patches`/`Conic`/`ColorPatches`/`ColorField` 的可见补丁裁剪、恒定/变化 alpha 合成与网格共享 |
| `writing.zig` | 将拍平后的节点树回写为不透明 `DisplayList` |

## 测试

对应单元测试与精确像素参考采样器位于 [../tests/transparency/](../tests/transparency/)，随 `geometry` 套件运行。
