# animation

声明式动画时间轴、缓动函数、路径运动与离散帧采样求值模块。

## 依赖边界

- **允许依赖**：`@import("drawing")`（几何、路径、变换与样式类型）。
- **不包含**：不依赖 `libtypst`、`language` 或 SVG/PDF 编码器；导出层由 `src/render/svg/` 消费本模块产出的轨道数据。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `root.zig` | 动画轨道、属性通道、缓动曲线与时间轴核心数据结构 |
| `motion.zig` | 沿路径弧长/切向旋转的运动轨道求值 |
| `evaluate.zig` | 在指定时刻计算单个对象或整棵场景的插值状态 |
| `sampling.zig` | 连续动画的自适应时间采样与关键帧表生成 |

## 测试

单元测试位于 `tests/animation.zig`，随 `backend` 与 `animation_native` 套件运行。
