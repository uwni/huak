# language/runtime

Huak 语言运行时宿主的内建函数实现与资源管理部件，挂载于 [../Runtime.zig](../Runtime.zig)（实现 `machine/Host.zig` 接口）。

## 依赖边界

- 通过 `@import("drawing")` 访问几何、路径、笔尖、区域、样式与三维投影核心，通过 `libtypst` 访问排版引擎，通过 `../render/` 导出 SVG/PDF。

## 文件与子目录分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `builtin_calls.zig` | 穷举式内建函数总路由表 |
| `conversions.zig`、`object_handles.zig`、`objects.zig`、`formatting.zig` | VM 值与原生几何/样式/句柄转换、场景对象所有权管理与字符串格式化 |
| `math.zig`、`special.zig`、`expressions.zig`、`solver.zig` | 数学/特殊函数、符号表达式构建与线性约束求解 |
| `paths.zig`、`path_queries.zig`、`path_lift.zig`、`regions.zig`、`transforms.zig`、`Mapping.zig` | 路径构造/查询/交点提升、区域布尔/偏移与坐标变换 |
| `scales.zig` | 解码色标与插值空间，供 `color.sample` 和颜色函数的符号绑定共用。标量取色可直接借用一维渐变的色表 |
| `paints.zig`、`pen.zig`、`StrokeCache.zig`、`fields.zig`、`pictures.zig`、`outlines.zig`、`animation.zig` | 颜色、空间/路径/二维场渐变（`gradient.field`）、笔尖缓存、画布/图层与动画 |
| `projection.zig`、`projection/`、`model.zig` | 三维造型句柄与 OCCT 投影线稿/光照结果转换 |
| `typeset_text.zig`、`typesetting.zig`、`typst_bindings.zig` | `libtypst` 文字度量、排版缓存与 `huak` 命名空间数据桥接 |
| `tasks.zig` | 并行构图任务执行器到 `Runtime` 资源登记表的快照与合并桥接 |

## 测试

对应单元测试位于 [../tests/runtime/](../tests/runtime/)，随 `backend` 与 `language_native` 套件运行。
