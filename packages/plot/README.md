# Plot for Huak

Plot 是独立的二维绘图包。主要接口使用 Huak 的块、mixfix 和图层组合，几何和文字通过 Huak 引擎输出 SVG/PDF。

```huak
import "../plot.huak".*

fig := figure with width 14cm height 9cm
ax := axis of fig at (0, 0)
point := marker "circle" sized 5pt

plotting ax do
    title typ[Measurement and model]
    xlabel typ[Time $t$]
    ylabel typ[Amplitude]
    +lines x [0,1,2] y [0,1,0.6] named typ[Model]
    +scatter x [0,1,2] y [0.1,0.9,0.7] marked point named typ[Measured]
    legend "top-left"
end

default render fig
```

以上脚本放在 `examples/` 下。`in` 是 Huak 的保留词，轴构造使用 `axis of … at …`。图层构造及属性组合不加入坐标区，`+` 才执行加入；区块结束不隐式渲染。

其他项目在自己的 `huak.zon` 的 `.dependencies` 里写 `.{ .name = "@uwni/plot", .path = "<到本目录的相对路径>" }`，再 `import "@uwni/plot".*`。plot 画箭头用的 arrows 已在本目录的 `huak.zon` 里声明，使用方不必再写。

## 图种与组成

- 折线、散点、哑铃图、分组／堆叠柱状、直方、误差棒、区间带／面积、箱形和热图。
- 线性／对数／分类轴、反向轴、等比例坐标、主次刻度、自定义文字／公式刻度。
- 规则网格子图、共用坐标轴、图例、色条、参考线和注记。
- 上下左右独立坐标轴、刻度重映射、轴端及折线箭头，以及带透明缺口的线性和对数断轴。
- 共用 Marker：圆、方形、菱形、四向三角形、加号、叉号、星形和自定义路径。

完整参数和数据语义见 [API 文档](docs/plot.md)；示例及真实 SVG/PDF 见 [图集](docs/gallery.md)。实际运行记录及限制见 [验证记录](docs/verification.md)。

## 配色

默认图表使用 `theme.light()` 的白垩底色、石墨轴线和浅色网格。图例沿用图表底色，`background: none` 时两者都透明。下面的示例切换到深色主题，并为自动刻度指定文字颜色。

`Figure.palette` 和 `Heatmap.colormap` 都接受原生颜色列表。系列默认循环使用 `palette.huak()` 的群青、朱砂、石绿、粉紫、赭黄和浅石青。热图默认用 `palette.sequential()`，按 `clim` 在色标间插值，并与色条共用取色规则。`palette.diverging()` 从群青经过白垩过渡到朱砂。

```huak
import "../plot.huak".*
import palette
import theme

t := theme.dark()
ink := t.ink
ticks := typ.module[#let style(body) = text(fill: huak.ink, body)]
fig := Figure(background: t.paper, ink: t.ink, grid_color: t.grid, palette: t.series, tick_style: ticks)
ax := axis(fig)
plotting ax do
    +Heatmap([[0, 2], [1, 3]], colormap: palette.viridis(), clim: [0, 3])
    colorbar "right"
end
default render(fig)
```

迁移热图时，将 `colormap("diverging")` 改为 `palette.diverging()`，将 `colormap("sequential")` 改为 `palette.sequential()`。自定义色标中的每个 `[r, g, b]` 改写成 `color.rgb(r, g, b)`。见[热图示例](examples/heatmap.huak)。

## 哑铃图

每行比较两个观测值，用 `Dumbbell(categories, start, finish)` 一次画出所有配对。下面第二行的数值下降，圆点仍代表第一次观测，菱形仍代表第二次。

```huak
plotting ax do
    +Dumbbell(["A", "B", "C"], [2, 8, 4], [7, 5, 9],
        start_label: typ[Before], finish_label: typ[After])
    legend "outside-right"
end
```

也可以写 `+dumbbell categories rows from before to after`。默认横向，`orientation: "vertical"` 改为纵向。用 `marker` 统一两端的标记，或用 `start_marker`、`finish_marker` 分别指定。两端颜色和图例文字也可独立设置。若每行另有阈值，可叠加一层带短竖线标记的散点，见[示例](examples/dumbbell.huak)和[效果图](gallery/dumbbell.svg)。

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

## 断轴

在 `plotting` 块中，`breaks "left" over [[8,88]] gap 13pt` 省略左轴上的开区间 (8, 88)。轴线与网格直接分段绘制，8 和 88 两个端点之间恰好相隔 13pt。更多写法见 [断轴示例](examples/broken_axes.huak) 和 [四边轴示例](examples/four_sides.huak)。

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
zig build bench -Dbench=plot -Doptimize=ReleaseSafe \
  -Dlibtypst=libtypst/target/release/libtypst.dylib
```

每项负载执行三次独立进程，原始记录保存在 `target/benchmark.jsonl`（相对于本包）。构图包含数据生成、VM、统计、布局和文字排版；导出包含原生场景输出及结果哈希，不包含磁盘写入。RSS 为整个子进程的峰值驻留内存。基准不修改生产执行预算、不自动降采样，也不宣称跨库速度优势。

## 目录

`plot.huak` 为入口；`plot/` 为描述模型、尺度、统计、Marker、文字与渲染模块；`examples/` 为图集；`tests/` 为数值及真实 CLI 验收；`bench/` 为独立基准。根构建中的 `zig build bench -Dbench=plot` 是显式基准目标，普通 Huak 构建不会嵌入本包。
