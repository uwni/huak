# 三维统计图

`Panel3D` 与 2D `Panel` 共用 `Figure`、`Scale`、`Ticks`、`Grid`（支持 `z:`）、`legend` 和 `colorbar`，可在同一张画布中与 2D 面板并排混排并共享尺度；三维遮挡、交线和着色统一交给 `space.project`，坐标轴与刻度文字由 Typst 原生排版。

```huak
import "../plot.huak".*
import palette
import space

data := [[0, 1, 2, 3], [1, 2, none, 4], [2, 3, 4, 5]]
xs := Scale()
ys := Scale()
fig := figure with width 18cm height 8.5cm
left := add_panel(fig, Panel(cell: (0, 0), x: xs, y: ys))
right := add_panel3d(fig, Panel3D(cell: (0, 1), x: xs, y: ys, camera: space.orthographic(-52deg, 28deg)))

plotting left do
    title typ[2D Heatmap]
    +Axis("bottom", xs, ticks: Ticks(step: 1))
    +Axis("left", ys, ticks: Ticks(step: 1))
    +Heatmap(data, colormap: palette.viridis(), clim: [0, 5])
end

plotting3d right do
    title typ[3D Heatmap]
    +Axis3D("x", xs, ticks: Ticks(step: 1), label: typ[Column])
    +Axis3D("y", ys, ticks: Ticks(step: 1), label: typ[Row])
    +Axis3D("z", right.z, ticks: Ticks(step: 1), label: typ[Value])
    +Heatmap3D(data, colormap: palette.viridis(), clim: [0, 5])
    colorbar "right"
end
default render fig
```

- `Heatmap3D(values)`：直接承接 `Heatmap` 的二维数据与 `xedges`/`yedges`/`colormap`/`clim`，默认按高度取色标单色 + 打光 + 留缝（`gap: (0.18, 0.18)`），可选 `gap: (0, 0)`、`shading: "none"` 或 `color_mode: "gradient"`。见[三维热图示例](examples/heatmap3d.huak)。
- `Bar3D(xs, ys, zs)`：2D `Bar` 的三维推广，默认分类轴，支持正负堆叠（`stack:` / `stacked`）与系列图例。见[三维堆叠柱状图示例](examples/bar3d.huak)。
- `Surface3D(values)` 与 `Graph3D(f, x_interval, y_interval)`：默认光滑 B 样条曲面（`space.surface`）、默认无光以忠实色标；可开启 `light: true`，或切 `interpolation: "linear"` 支持缺测空洞与 `mesh:` 网格线。见[三维曲面示例](examples/surface3d.huak)。
- `Lines3D(xs, ys, zs)`、`Band3D(xs, ys, lower, upper)`（快捷函数 `area3d`）与 `Scatter3D(xs, ys, zs)`：原生三维曲线、平/弯帘幕带（纯填色、不含描边）与散点/脉冲针（`stem: true`、`stem_axis: "x"|"y"|"z"`）；任意坐标轴传标量时自动广播到该平面，默认 `"linear"` 插值，可选 `interpolation: "smooth"`。见[傅立叶级数分解示例](examples/fourier3d.huak)。
- `Waterfall3D(values)`：与 `Heatmap3D` / `Surface3D` 共用二维矩阵与色标约定，默认按行沿 `x` 切片（`slice: "y"`，可切 `"x"`）、按高度连续渐变 + 不透明遮挡 + 顶部脊线，支持 `opacity` 半透明、`interpolation: "smooth"` 及 `color_mode: "slice"` 按切片着色。见[时频瀑布图示例](examples/waterfall3d.huak)。
