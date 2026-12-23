# Plot for Huak

Plot 是独立的二维绘图包。主要接口使用 Huak 的块、mixfix 和图层组合，几何和文字通过 Huak 引擎输出 SVG/PDF。

```huak
import "../plot.huak".*

fig := figure with width 14cm height 9cm
ax := add_panel(fig)
point := marker "circle" sized 5pt

plotting ax do
    title typ[Measurement and model]
    +Axis("bottom", ax.x, ticks: Ticks(), label: typ[Time $t$])
    +Axis("left", ax.y, ticks: Ticks(), label: typ[Amplitude])
    +lines x [0,1,2] y [0,1,0.6] named typ[Model]
    +scatter x [0,1,2] y [0.1,0.9,0.7] marked point named typ[Measured]
    legend inside(x: 0)
end

default render fig
```

以上脚本放在 `examples/` 下。`add_panel(fig)` 创建绘图区并把它加入画布。`plotting` 块中的 `+` 添加图层或坐标轴，最后用 `render` 绘制。

其他项目在自己的 `huak.zon` 的 `.dependencies` 里写 `.{ .name = "@uwni/plot", .path = "<到本目录的相对路径>" }`，再 `import "@uwni/plot".*`。plot 画箭头用的 arrows 已在本目录的 `huak.zon` 里声明，使用方不必再写。

## 共享时间轴与跨图网格

```huak
import "../plot.huak".*

time := Scale(limits: [0, 4])
seconds := Ticks(step: 1)
a := Panel(x: time)
b := Panel(x: time, cell: (1, 0))
fig := Figure(360pt, 240pt, panels: [a, b],
    grids: [Grid(x: time, ticks: seconds, across: [a, b])])

plotting a do
    +Axis("left", a.y, ticks: Ticks())
    +Lines([0, 1, 3, 4], [0, 1, 0, 2])
end
plotting b do
    +Axis("left", b.y, ticks: Ticks())
    +Axis("bottom", time, ticks: seconds, label: typ[Time (s)])
    +Lines([0, 1, 2, 4], [8, 3, 5, 2])
end
default render fig
```

`Scale` 定义数据到绘图区的映射。两个面板引用同一个 `time`，所以共享时间范围。`Ticks` 定义刻度选取规则。底轴和网格同时引用 `time` 和 `seconds`，因此只需计算一套刻度值。

`Grid` 属于 `Figure`。`x:` 在横轴刻度处画竖线，`y:` 在纵轴刻度处画横线。`across:` 列出使用同一尺度且在相应方向对齐的面板。网格可以独立于坐标轴显示，穿过相邻面板间的空隙，在未选的行列和断轴缺口处留空。`Grid(x: a.x, y: a.y, ticks: Ticks(), across: [a])` 在单图上按两个方向各自的范围生成刻度。两方向也可以各写一个 `Grid`，分别传入不同的规则。用 `level: "minor"` 选择次刻度，`pen:` 控制线型。

[三路波形源码](examples/shared_grid.huak) · [SVG](gallery/shared_grid.svg)

网格默认在数据下方。要在填色区域上标出采样时刻，设置 `foreground: true` 即可将这组网格画在数据上方、坐标轴与图例下方。

![三路波形共用时间轴，主次网格贯穿各图](gallery/shared_grid.svg)

## 刻度与副轴

| 需要的效果 | 写法 |
| --- | --- |
| 只画轴线 | `Axis("bottom", a.x)` |
| 自动选取刻度 | `Axis("bottom", a.x, ticks: Ticks())` |
| 每隔 2 个单位画刻度 | `Axis("bottom", a.x, ticks: Ticks(step: 2))` |
| 在指定位置显示标签，隐藏短线 | `Axis("top", a.x, ticks: Ticks(values: [0, 3, 9]), ticks_visible: false)` |

同一尺度可配多套刻度。要让上、下两轴共用自动选取的刻度，就把同一个 `Ticks()` 对象传给它们。字体、标签和短线方向由各自的 `Axis` 控制。

对于两个独立物理量，给各自的图层和坐标轴传入对应的尺度。例如 `Lines(xs, ys, y: phase)` 与 `Axis("right", phase, ticks: Ticks())` 共用相位尺度，其他图层仍使用面板的 `x`、`y`。[四边轴示例](examples/four_sides.huak)

对于单位换算或波长与频率这样的对应关系，用 `derived` 指定一对互逆函数。函数须在整个显示范围（含自动留白）内严格单调且有定义。程序只在两端和中点检查往返误差。

下图底轴以纳米为单位，顶轴以太赫兹为单位。竖线按频率每隔 10 THz 绘制，沿波长方向的间距逐渐增大。

```huak
fn reciprocal(x:float) -> float return 299792.458/x end
wavelength := Scale(limits: [1200, 1650])
frequency := derived(wavelength, forward: reciprocal, inverse: reciprocal)
channels := Ticks(step: 10)
a := Panel(x: wavelength)
plotting a do
    +Axis("bottom", wavelength, ticks: Ticks(step: 50))
    +Axis("top", frequency, ticks: channels)
end
fig := Figure(panels: [a], grids: [Grid(x: frequency, ticks: channels, across: [a])])
```

[波长与频率示例](examples/secondary_scale.huak) · [SVG](gallery/secondary_scale.svg)

![波长与频率双横轴](gallery/secondary_scale.svg)

## 图内坐标轴与边框

横轴范围为 `[-10, 10]` 时，下面的纵轴位于 `x = 1`，横轴位于 `y = 0`。

```huak
a := Panel(x: Scale(limits: [-10, 10]), y: Scale(limits: [-3, 3]))
plotting a do
    +Axis("left", a.y, ticks: Ticks(), at: 1)
    +Axis("bottom", a.x, ticks: Ticks(), at: 0)
end
```

`Axis` 的第一项决定轴的方向和标签朝向，`at` 使用面板另一方向的默认尺度。省略 `at` 时，轴贴在相应边缘，同侧的多根轴按添加顺序向外排列。坐标须在可见区间内。轴线、刻度短线和文字分别由 `line_visible`、`ticks_visible`、`labels_visible` 控制。

用 `a.frame = ["left", "right", "top", "bottom"]` 单独指定边框。网格遇到重合的可见轴线会让出该段，保留面板间隙和其余面板中的线段。单独的边框不会截断网格。

轴端的单向刻度短线与轴线连续描边，双向刻度横贯轴线。箭头或断口斜线已标示端点时，保留标签，省去该处重复的短线。

[图内轴源码](examples/interior_axes.huak) · [SVG](gallery/interior_axes.svg)

![纵轴位于 x = 1](gallery/interior_axes.svg)

## 从旧接口迁移

| 原写法 | 当前写法 |
| --- | --- |
| `ax := axis(fig)` | `ax := add_panel(fig)` |
| `link_x(fig, [a, b])` | 构建面板时都传入 `x: time`，纵轴同理 |
| `Axis(scale: "log10", limits: bounds)` | `Scale(kind: "log10", limits: bounds)` |
| `Ruler("left", a.y)` | `Axis("left", a.y, ticks: Ticks())` |
| `ax.x.ticks = xs` | 给轴与网格传入 `ticks: Ticks(values: xs)`，共享时复用同一对象 |
| `axis.step`、`axis.decades`、`axis.minorticks` | `Ticks` 的 `step`、`decades`、`minor` |
| `Grid(x: time, across: [a], ticks: "minor")` | `Grid(x: time, ticks: t, level: "minor", across: [a])`，其中 `t` 含次刻度 |
| `layer.x`、`layer.y` 中的数据列 | `layer.xs`、`layer.ys`。原字段名用于可选的尺度引用 |
| `on_axes x t y u` | `on_scales x t y u` |
| `xlabel typ[Time]` | `+Axis("bottom", ax.x, ticks: Ticks(), label: typ[Time])` |

旧版宿主缺少判断对象身份的 `same_ref`，请使用同一工作区编译的 Huak。

## 图种与组成

- [函数与参数曲线](examples/functions.huak)、[分段函数与整数阶梯](examples/waveforms.huak)、折线、散点、哑铃图、分组／堆叠柱状、直方、误差棒、区间带／面积、箱形、热图、[三维统计图](plot3d.md)和[桑基图](#桑基图)。
- 线性／对数／分类轴、反向轴、等比例坐标、主次刻度、自定义文字／公式刻度。
- 规则网格子图、共享尺度和刻度、图例、色条、参考线和注记。
- 上下左右独立坐标轴、刻度重映射、轴端及折线箭头，以及带透明缺口的线性和对数断轴。
- 共用 Marker：圆、方形、菱形、四向三角形、加号、叉号、星形和自定义路径。

完整参数和数据语义见 [API 文档](docs/plot.md)；示例及真实 SVG/PDF 见 [图集](docs/gallery.md)。实际运行记录及限制见 [验证记录](docs/verification.md)。

如需指定图题与顶轴之间的留白，在渲染前设置 `ax.title_gap = 12pt`。间距从顶轴可见内容的上缘量至图题下缘。无顶轴时从绘图区上边量起，默认 `none` 沿用自动布局。

## 沿曲线取色

[Gaussian chirplet](examples/chirplet.huak) 用 `gradient.source` 按瞬时频率取色。参见[源参数与颜色误差](source-gradient.md)。

## 分段函数与整数阶梯

直接把函数传给 `graph`。上升沿、平台和下降沿都写在函数里。需要支持 `expr.partition` 的 Huak。

```huak
fn gate(x:int) -> float
    if x%3 == 1 then return 1 else return 0 end
end

fn ramp(x:float) -> float
    if x < 1 then return 0
    elseif x < 2 then return x-1
    elseif x < 4 then return 1
    elseif x < 7 then return (7-x)/3
    else return 0 end
end

plotting ax do
    +graph gate over [0, 9]
    +graph ramp over [0, 9]
end
```

`int` 参数表示整数序列。Plot 在每个区间 `[k,k+1)` 保持 `f(k)`，值改变时才补竖线。上例只有 6 次跳变，整条阶梯共 13 段。整数按 Huak 原有的取余规则求值。

`float` 参数表示实数函数。自动范围和绘制共用已确定的分界点。连续的折角共享端点，跳变两侧分开绘制，孤立值画点。上例的斜坡和平台只需 5 段直线。非线性部分在各自区间内按页面容差细分。

也可以直接写 `2*x+1 < c`、`abs(x-a)`、`min`、`max` 或取整函数。[定义域和折角示例](examples/domains.huak)用一个初始段画出三角波，并演示根号的垂直切线和分母含无理数零点的有理函数。已知极点按各视图的纵轴范围裁剪，建议为渐近线指定纵轴范围。

![折角、根号定义域与两个极点](gallery/domains.svg)

可变全局、循环和未知调用会沿用普通采样，仍可能漏掉窄峰。需要确认边界是否已提取时，查看 [`expr.partition` 的返回状态](functions.md)。

## 配色

默认配色取自 `theme.light()`。画布采用白垩底色，添加坐标轴和网格时分别使用石墨色与浅色。图例沿用图表底色，`background: none` 时两者都透明。下面的示例切换到深色主题，并为自动刻度指定文字颜色。

`Figure.palette` 和 `Heatmap.colormap` 都接受原生颜色列表。系列默认循环使用 `palette.huak()` 的群青、朱砂、石绿、粉紫、赭黄和浅石青。热图默认用 `palette.sequential()`，按 `clim` 在色标间插值，并与色条共用取色规则。`palette.diverging()` 从群青经过白垩过渡到朱砂。

```huak
import "../plot.huak".*
import palette
import theme

t := theme.dark()
ink := t.ink
tick_text := typ.module[#let style(body) = text(fill: huak.ink, body)]
fig := Figure(background: t.paper, ink: t.ink, grid_color: t.grid, palette: t.series, tick_style: tick_text)
ax := add_panel(fig)
plotting ax do
    +Axis("bottom", ax.x, ticks: Ticks())
    +Axis("left", ax.y, ticks: Ticks())
    +Heatmap([[0, 2], [1, 3]], colormap: palette.viridis(), clim: [0, 3])
    colorbar "right"
end
default render(fig)
```

迁移热图时，将 `colormap("diverging")` 改为 `palette.diverging()`，将 `colormap("sequential")` 改为 `palette.sequential()`。自定义色标中的每个 `[r, g, b]` 改写成 `color.rgb(r, g, b)`。见[热图示例](examples/heatmap.huak)。

## 面积图与区间带的渐变

[分时走势示例](examples/stock.huak)使用模拟价格，先填充价格曲线下方的区域，再叠加折线和收盘标记。把基线设在纵轴下限，颜色就会在图底淡到完全透明。

![模拟分时走势](gallery/stock.svg)

```huak
import "../plot.huak" as plot
import "../plot.huak".*
import colors.alpha

xs := [0, 1, 2, 3, 4]
ys := [100, 102, 101, 104, 103]
teal := color.hex("#008769")
fig := Figure()
ax := add_panel(fig)
plotting ax do
    +Axis("bottom", ax.x, ticks: Ticks())
    +Axis("left", ax.y, ticks: Ticks())
    ylim [99, 105]
    +area(xs, ys, baseline: 99) filled plot.linear((0, 0), (0, 1), [teal.alpha(0), teal.alpha(0.45)])
    +lines x xs y ys colored teal
end
default render fig
```

`plot.linear(start, finish, colors; offsets)` 的坐标以绘图区左下角为 `(0, 0)`，右上角为 `(1, 1)`。上例从下往上变深，同一高度的透明度相同。改用 `(0, 0)` 到 `(1, 0)` 就从左向右渐变。颜色默认均匀分布，三个颜色时可用 `offsets: [0, 0.3, 1]` 将中间色放在全程的 30% 处。

`area` 和 `band` 都接受 `filled wash` 或 `fill: wash`，其中 `wash` 可以是纯色或 `plot.linear(...)` 的结果。例如两条曲线之间可以写 `+band x xs lower lows upper highs filled wash`。缺测、`where` 和断轴切出的各段共用整个绘图区的渐变，图例色块单独显示完整渐变。

## 哑铃图

每行比较两个观测值，用 `Dumbbell(categories, start, finish)` 一次画出所有配对。下面第二行的数值下降，圆点仍代表第一次观测，菱形仍代表第二次。

```huak
plotting ax do
    +Dumbbell(["A", "B", "C"], [2, 8, 4], [7, 5, 9],
        start_label: typ[Before], finish_label: typ[After])
    legend outside("right")
end
```

也可以写 `+dumbbell categories rows from before to after`。默认横向，`orientation: "vertical"` 改为纵向。用 `marker` 统一两端的标记，或用 `start_marker`、`finish_marker` 分别指定。两端颜色和图例文字也可独立设置。若每行另有阈值，可叠加一层带短竖线标记的散点，见[示例](examples/dumbbell.huak)和[效果图](gallery/dumbbell.svg)。

## 图例位置

`legend` 接受 `Position` 或 `none`（默认隐藏）。用 `inside()` 把图例放在绘图区右上角，用 `outside("right")` 把图例放在右侧居中。图例默认单列，列数由 `Panel.legend_columns` 指定。

| 位置 | 写法 |
|---|---|
| 内部左上 | `legend inside(x: 0)` |
| 内部居中 | `legend inside(x: 0.5, y: 0.5)` |
| 右侧靠下 | `legend outside("right", at: 0)` |
| 下方居中，间距 8pt | `legend outside("bottom", gap: 8pt)` |

`x`、`y` 和 `at` 都是 0 到 1 的比例，沿扣除图例尺寸后的可用空间从左向右、从下向上计算。内置图例的 `gap` 是四边内缩量，外置图例的 `gap` 是图例与所选侧已有内容的距离，默认均为 5pt。

## 标记与线条之间留白

在 `plotting` 块中给标记设置 `gap`，折线就会在标记外缘前断开。下面的实心圆和折线之间留出 1pt，间隙里可以看到网格和下方的图层。

```huak
+lines x [0, 1, 2] y [1, 2, 1] marked marker("circle", size: 6pt, gap: 1pt)
```

`gap` 从描边外缘量起，默认 `0pt`，也适用于 `custom_marker`、哑铃图、误差棒和图例中的线条。见[标记示例](examples/markers.huak)和[效果图](gallery/markers.svg)。

## 柱上标签

在 `plotting` 块里写 `+Bar(xs, ys, labels: BarLabels())` 即可显示每根柱的数值。`label` 为图例文字，`labels` 控制柱上标签。下面的柱高为 24、42、34，柱内显示各自相对于 20 的倍数。

```huak
captions := BarLabels(
    position: "center",
    values: ["1.2×", "2.1×", "1.7×"],
    font_size: 11pt,
    color: color.rgb(1, 1, 1),
)
plotting ax do
    +bar categories ["A", "B", "C"] values [24, 42, 34] with labels captions
end
```

位置可选 `"outside"`（末端外侧）、`"inside"`（末端内侧）、`"center"`（中央）或默认的 `"auto"`。也可用 `formatter` 按行生成字符串，或用 `texts` 传入排好版的公式。见[柱状图示例](examples/bar_labels.huak)和[效果图](gallery/bar_labels.svg)。

## 柱体入场动画

`Bar.enter` 默认是 `none`，输出静态图。指定 `GrowFromBaseline()` 后，同一层的柱体从 `baseline` 沿数值轴同时伸展，坐标轴、图例和参考线保持不动。柱上标签在最后 20% 的时间内按原大小淡入。下例显式写出默认时长和缓动曲线。

```huak
import animating.ease_out

growth := GrowFromBaseline(duration: 0.45, easing: ease_out)
plotting ax do
    +Bar(["A", "B", "C"], [3, -4, 5], baseline: 1, enter: growth, labels: BarLabels())
    +HLine(1)
end
export chart := render fig
export final := animation.snapshot(chart, growth.duration)
```

`duration` 以秒为单位，必须大于零。`easing` 沿用 `animation.animate` 的缓动参数。堆叠柱的各层共用零基线，给它们指定相同的 `growth` 即可在伸展时保持各段相接。

将 [示例](examples/bar_entrance.huak) 的 `chart` 导出为 SVG，动画只播放一次。关闭动效时显示完整柱体和标签。PDF 使用静态终帧 `final`，同一次运行可指定 `--output=chart=target/growth.svg --output=final=target/growth.pdf`。

## 断轴

将纵向尺度设为 `Scale(limits: [0, 100], breaks: [[8, 88]], break_gap: 13pt)` 可省略开区间 (8, 88)。轴线与网格直接分段绘制，8 和 88 两个端点之间恰好相隔 13pt。更多写法见 [断轴示例](examples/broken_axes.huak) 和 [四边轴示例](examples/four_sides.huak)。

## 运行与验收

在包目录运行，传入已构建的 Huak 和 libtypst：

```sh
../../target/plot-host/bin/huak run examples/basic.huak \
  --libtypst ../../libtypst/target/release/libtypst.dylib \
  --output=target/basic.svg --output=target/basic.pdf

zig run -OReleaseSafe tests/acceptance.zig -- \
  ../../target/plot-host/bin/huak ../../libtypst/target/release/libtypst.dylib
```

验收使用 Zig、`rsvg-convert` 和 Poppler 的 `pdftotext`／`pdftoppm`，不使用 Node 或 Python。包本身只需 Huak；这些工具仅用于测试。

从仓库根目录构建隔离的 ReleaseSafe 宿主：

```sh
zig build -Doptimize=ReleaseSafe \
  -Dlibtypst=libtypst/target/release/libtypst.dylib --prefix target/plot-host
```

性能基准在根目录运行：

```sh
zig build bench -Dbench=plot -p target/plot-host -Doptimize=ReleaseSafe \
  -Dlibtypst=libtypst/target/release/libtypst.dylib
```

每项负载执行三次独立进程，原始记录保存在 `target/benchmark.jsonl`（相对于本包）。构图包含数据生成、VM、统计、布局和文字排版；导出包含原生场景输出及结果哈希，不包含磁盘写入。RSS 为整个子进程的峰值驻留内存。基准不修改生产执行预算、不自动降采样，也不宣称跨库速度优势。

## 目录

`plot.huak` 为入口；`plot/` 为描述模型、尺度、统计、Marker、文字与渲染模块；`examples/` 为图集；`tests/` 为数值及真实 CLI 验收；`bench/` 为独立基准。根构建中的 `zig build bench -Dbench=plot` 是显式基准目标，普通 Huak 构建不会嵌入本包。

## 桑基图

`sankey` 接受一组有向流，直接返回可组合的 `picture`，无需坐标轴。每条流把两个节点名和一个正数写在一起，适合逐行读取或手写。可用 `color:` 单独指定流带颜色。

```huak
import "../plot.huak".*

default sankey([
    Flow("Solar", "Grid", 60),
    Flow("Wind", "Grid", 40),
    Flow("Grid", "Homes", 75),
    Flow("Grid", "Industry", 25)
], width: 320pt, height: 160pt)
```

![能源流向](gallery/sankey.svg)

[完整示例](examples/sankey.huak)中，Grid 收到 90 单位，分出的四条流带合计也为 90。所有列共用同一个宽度比例。节点高度取流入与流出总量的较大值，较小的一侧居中排列。相同起终点的多条流分别保留。

- 节点名是非空字符串，也是全图唯一标识。按最长上游路径分列，终点统一靠右。同列从上到下按首次出现排序。流带在节点两侧按另一端的位置排序。可调整输入顺序减少交叉。暂不支持环路和自环。
- `width: 400pt` 和 `height: 220pt` 指节点与流带的布局区域。节点宽 `node_width: 10pt`，同列间距 `gap: 16pt`。标签计入最终图片边界。长标签或密集节点可增大宽度和间距，或设 `labels: false` 隐藏文字。默认 `font_size: 10pt`。
- `colors: palette.huak()` 按节点首次出现的顺序循环取色。流带默认沿用来源颜色，`opacity: 0.36` 乘在流带颜色的透明度上。

单独绘制流带时，`ribbon(a, b, thickness)` 返回闭合的 `path`。两点指定上边界的起点和终点，下边界向下平移一个正的厚度。例如 `ribbon((0pt, 30pt), (60pt, 10pt), 6pt)` 生成一条向右下方弯曲的流带，可直接交给 `fill`。
