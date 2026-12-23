# render/typst

将 `drawing.DisplayList` 转换为 `libtypst` 原生场景的适配器，负责物理笔迹展开、样式/路径缓存以及 PDF/SVG 差异化路由。

## 文件与子目录分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `scene.zig` | `submit` / `submitPicture` / `viewport` 入口与分层场景构建器（`Builder`） |
| `pen.zig` | 物理笔尖、动态扫掠与路径渐变的几何准备与包围盒计算 |
| `scene/NativeSegments.zig`、`scene/native.zig` | `DisplayList` 路径段批量编码、C 结构体转换与路径/样式缓存 |
| `scene/strokes.zig` | 物理笔迹单次展开与复用 |
| `scene/paint.zig` | 填充与描边路由（原生渐变、`ColorField` 分片裁剪与网格路由） |
| `scene/pdf_graphics.zig` | PDF 路径下调用 `render/pdf` 编码补丁页与 `libtypst` 透明度图层导入 |
| `scene/svg_meshes.zig` | SVG 路径下调用 `render/svg` 执行补丁栅格化或三角化，并处理 `evenodd` 裁剪规范化 |
