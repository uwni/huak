# 极坐标、雷达图与曲线刻度尺

在依赖了 Plot 的项目里用 `import "@uwni/plot".*`。仓库的 [examples](examples/) 目录使用相对路径导入。

## 用角度和半径画曲线

```huak
import "@uwni/plot".*

fn gain(a:float) -> float
    2 + math.cos(3deg*a)
end

p := PolarPanel(layers: [Graph(gain, [0, 360])])
default render(Figure(260pt, 260pt, panels: [p]))
```

默认从右侧开始，沿逆时针走一圈。数据里的角度用数值表示，范围是 0 到 360。角度轴、半径轴、辐条和同心圆会自动画出。半径数据全为非负数时，自动线性尺度从零开始。

已有采样数据可以直接用 `Lines(角度列表, 半径列表)` 或 `Scatter(角度列表, 半径列表)`。折线用直线连接样本，函数图会沿曲线自适应采样。两列中任一项为 `none` 都会断开折线。超出角度范围或落在半径起点以内的样本按缺测处理。另可用 `Parametric` 返回一对角度和半径，或用 `Annotate` 标注数据。

要从正上方开始顺时针画半圆，把 `start` 设为 `90deg`，`sweep` 设为 `-180deg`。这两个角度控制纸上的方向和跨度。数据的范围由 `theta` 和 `r` 决定。

```huak
import "@uwni/plot".*

p := PolarPanel(theta: Scale(limits: [0, 12]), start: 90deg, sweep: -180deg,
    theta_ticks: Ticks(step: 2), r: Scale(limits: [0, 10]))
plotting_polar p do
    +Lines([0, 3, 6, 9, 12], [5, 8, 7, 4, 6])
end
default render(Figure(240pt, 240pt, panels: [p]))
```

[对照图源码](examples/polar.huak)里的两个面板共用尺度、刻度、曲线和采样点。直轴同时显示 0° 和 360°。圆周把它们画在同一个位置，只标一次。半圆保留两端。

![直轴与圆周上的同一组刻度](gallery/polar.svg)

## 用一组指标比较多个对象

```huak
import "@uwni/plot".*

p := RadarPanel(["Speed", "Range", "Comfort", "Capacity", "Cost"],
    layers: [Radar([8, 6, 9, 4, 7]), Radar([5, 8, 6, 7, 4])])
default render(Figure(280pt, 250pt, panels: [p]))
```

第一项在正上方，其余各项按列表顺序顺时针排列。至少需要三个不同的指标，每组数据和指标一一对应。默认共用半径尺度。某项是 `none` 时，相邻的两条边断开，这组数据也不再填色。

- 百分制可写 `r: Scale(limits: [0, 100]), r_ticks: Ticks(step: 20)`。
- 指标量纲不同时，给 `scales` 传入与指标同序的 `Scale` 列表。每条辐条单独标数值，所有系列共用这一组尺度。可以用 `reverse: true` 让较小的数值离圆心更远。此时 `r` 和 `r_ticks` 控制背景网格的公共参考尺度，默认范围为 0 到 1。
- 用 `rings: "circle"` 改画圆环，用 `clockwise: false` 改为逆时针。`Radar(..., filled: false)` 只画轮廓。
- [图例与标记示例](examples/radar.huak)用 `plotting_radar` 逐层加入两组数据。

![六项指标对照](gallery/radar.svg)

## 沿一条路径放刻度

```huak
import "@uwni/plot".*
import geometry.arc

dial := arc((0, 0), 70pt, 210deg, -240deg)
default axis_on(dial, Scale(limits: [0, 100]), ticks: Ticks(step: 10, minor: true))
```

`axis_on(curve)` 单独返回一张图片，默认范围为 0 到 1。刻度按路径弧长定位，短线长度、字号和文字间距都用纸面尺寸。路径须为一条非零长度的轮廓。开放路径默认标在前进方向的左侧，闭合路径默认朝外。可用 `side: "left"` 或 `"right"` 指定一侧。

`tick_direction` 控制短线，可选 `"out"`、`"in"`、`"both"`。文字默认水平，`tick_orientation` 可设为 `"tangent"` 或 `"normal"`，还可以叠加 `tick_rotation`。这些选项也适用于 `Axis` 和 `Axis3D`。

![圆弧与贝塞尔曲线上的刻度](gallery/path_axis.svg)

[曲线尺源码](examples/path_axis.huak)

## 自定义坐标轴与网格

只改间距时直接传入 `theta_ticks` 或 `r_ticks`。需要单独放置轴时，使用 `axes` 列表或在块内加入 `+Axis(...)`。第一次显式加轴会替换整组默认轴，`axes: []` 隐藏所有轴。`grid: false` 关闭默认网格，之后仍可给画布添加 `Grid`。

```huak
import "@uwni/plot".*

fig := Figure(260pt, 260pt)
p := add_panel(fig, PolarPanel(r: Scale(limits: [0, 1]), grid: false))
angles := Ticks(step: 30)
levels := Ticks(step: 0.25)
plotting_polar p do
    +Axis("theta", p.theta, ticks: angles, format: "degrees", tick_orientation: "tangent")
    +Axis("r", p.r, at: 90, ticks: levels)
    +Scatter([20, 70, 145, 210, 340], [0.6, 0.8, 0.3, 0.7, 0.45])
end
fig.grids += [Grid(theta: p.theta, ticks: angles, across: [p]),
              Grid(r: p.r, ticks: levels, across: [p])]
default render(fig)
```

`Axis("theta", ..., at: 半径)` 指定圆弧，`Axis("r", ..., at: 角度)` 指定辐条。雷达图用指标名指定辐条。显式的 `Axis` 省略 `ticks` 时只画轴线。`Grid(theta: ...)` 画辐条，`Grid(r: ...)` 画等值线。共用同一个 `Scale` 和 `Ticks` 的轴与网格在一次布局中只选取一组刻度。

独立曲线尺支持断轴。目前极坐标和雷达面板只支持连续尺度，轴线不带箭头。极坐标的物理跨度须大于零且不超过一圈，方向由正负号决定。
