# drawing/path

平面曲线路径的核心表示、构造、编辑、精确求交、裁剪与拓扑高度提升模块。

## 公开入口

通过 [../root.zig](../root.zig) 暴露 `Path`、`Measure`、`Lift`、`crossings`、`hobby`、`path_construct`、`path_fillet`。

## 文件与子目录分工

| 入口 / 目录 | 职责 |
| --- | --- |
| `Path.zig`、`Segments.zig`、`SegmentView.zig`、`SegmentFrame.zig`、`Source.zig`、`KnotTable.zig`、`CurveReader.zig` | 单块平坦分配的段落存储（DOD）、只读视图、按需源参数保留（`Source`）与已解节表 |
| `arc/`（`Arc.zig`、`arcs.zig`、`parameter.zig`、`intersect.zig`） | 精确圆弧表示、角参数化与圆弧求交 |
| `cubic/`（`Pair.zig`、`intersect.zig`、`filter.zig`、`eliminate.zig`、`degenerate.zig`、`roots.zig`） | 三次 Bézier 过滤求交、精确消元、退化处理与根求解 |
| `hobby/`（`hobby.zig`） | MetaPost / Hobby 平滑样条与张力/卷曲求解 |
| `crossings/`（`crossings.zig`） | 路径交点与自交事件提取（含原参数时间） |
| `lift/`（`Lift.zig`） | 交点上下关系约束到连续高度模型的求解与重排（供 `weave`/`visible`） |
| `Measure.zig`、`construct.zig`、`contours.zig`、`trim.zig`、`fillet.zig`、`flatten.zig`、`intersect.zig`、`line_intersect.zig`、`SharedProjection.zig`、`equation.zig`、`curve.zig`、`Direction.zig`、`placement.zig` | 弧长测量、基本图元构造、裁剪、倒角、展平与通用求交分派 |

## 测试

对应单元测试位于 [../tests/path/](../tests/path/)，随 `geometry` 套件运行。
