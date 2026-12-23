# drawing/style

颜色数学、统一画笔/渐变数据模型（`Paint`/`Pen`/`Gradient`）、共享样式池，以及 1D/2D 颜色函数自适应线性化引擎，对外通过 [../style.zig](../style.zig)（即 `drawing.style`）暴露。

## 文件与子目录分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `../style.zig` | 外观入口：`Paint`、`Pen`、`Gradient`（`linear`/`radial`/`patches`/`fan`/`color_patches`/`field`/`path`）、`Style` |
| `Color.zig`、`space.zig`、`color_math.zig`、`transfer.zig` | RGBA 颜色类型、sRGB/HSL/HSV/Oklab/Oklch 色彩空间转换与精确传输函数 |
| `sampling.zig`、`Coordinate.zig`、`PathGradient.zig` | 色标表（`Scale`/`Stops`/`Ramp`）、归一化坐标与路径渐变定义 |
| `Patches.zig`、`Conic.zig`、`ColorPatches.zig`、`ColorField.zig` | 标量补丁、扇形渐变、角点双线性颜色补丁（支持透明）与分片平滑二维颜色场（DOD 连续裁剪银行） |
| `Pool.zig`、`Store.zig` | 样式去重池与跨池共享的线程安全补丁存储（`Store.Shared(T)`） |
| `color_bounds.zig`、`palette_bounds.zig`、`linearize.zig`、`linearize/` | 1D/2D 颜色包络与误差证明（`Proof`）、色标包络以及二维自适应线性化与区域填充（`Field.zig`、`region_fill.zig`） |

## 测试

对应单元测试位于 [../tests/style/](../tests/style/)，随 `geometry` 套件运行。
