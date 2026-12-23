# drawing/pen

物理笔尖几何、动态笔迹扫掠、虚线切分、材料带面与路径渐变解析模块，对外通过 [root.zig](root.zig)（即 `drawing.pen`）暴露。

## 依赖边界

- 依赖 `geometry`、`path`、`region`、`style` 与 `expr`，不依赖渲染后端或语言运行时。

## 文件与子目录分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `root.zig` | 对外入口：`Nib`、`Motion`、`Ribbon`、`resolveStroke`、`strokeOutline`、`envelope`、`motionOutline`、`resolvePaint` |
| `nib.zig`、`stroke.zig` | 椭圆/凸多边形物理笔尖表示、端帽与连接样式定义 |
| `envelope.zig`、`envelope/`、`outline.zig`、`outline/` | 固定凸笔尖的曲线包络构造与静态描边轮廓生成 |
| `Motion.zig`、`sweep.zig`、`sweep/`、`SweepBoundary.zig`、`sweep_patch.zig` | 变宽/变转角运动轨道与动态笔尖扫掠轮廓 |
| `dash.zig`、`dash/` | 虚线切分与源参数区间保留（`withSource`） |
| `sections.zig`、`sections/` | 按参数区间提取笔迹分段 |
| `Ribbon.zig`、`ribbon/` | 带宽与深度的材料带面表示（供 `drawing.visibility` 消费） |
| `gradient/` | 沿中心线弧长或源参数将 `PathGradient` 解析为空间补丁网格 |

## 测试

对应单元测试位于 [../tests/pen/](../tests/pen/)，随 `geometry` 套件运行。
