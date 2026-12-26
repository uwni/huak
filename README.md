# Huak

Huak 是一门独立的绘图语言，与 Typst 的关系类似于 MetaPost 与 LaTeX。在 Huak 脚本中，可以用点、曲线和方程描述图形，用 Typst 编写文字和公式，最后导出 SVG 或 PDF。

## 快速上手

你可以在 [huak playground](https://uwni.github.io/huak/) 打开 Playground，在浏览器里直接编辑和运行 Huak。

将下面的代码保存为 `circle.huak`。把 `r` 从 `15mm` 改为 `20mm`，圆和半径一起变大，标注仍在半径中点上方。

```huak
import paint.*

r := 15mm
default drawing picture() do
    +draw circle((0mm, 0mm), r)
    +draw (0mm, 0mm) -- (r, 0mm)
    +typ[$r$] at (r / 2, 1mm)
end
```

## 构建与运行

可以分别下载 [Huak nightly](https://github.com/uwni/huak/releases?q=huak-nightly) 和 [libtypst nightly](https://github.com/uwni/huak/releases?q=libtypst-nightly)。两个组件按各自的变更发布，标签包含对应的提交哈希。选择相同平台的压缩包（Linux x86_64、macOS arm64 或 Windows x86_64）并解压到同一目录，即可运行：

```sh
./huak run circle.huak --libtypst ./libtypst.dylib --output circle.svg
```

Linux 上将库名换为 `./libtypst.so`，Windows 上换为 `typst.dll`（与 `huak.exe` 放在同一目录时可直接省略 `--libtypst`）。

在 macOS、Linux 或 Windows 上准备 Zig 0.17.1 和 Rust 1.92，在仓库根目录构建并导出上面的图。

```sh
zig build install
zig-out/bin/huak run circle.huak --output circle.svg --output circle.pdf
```

动态库安装在 `zig-out/lib/`。单独构建它用 `zig build libtypst`。将 `run` 换成 `watch`，保存脚本时就会重新生成图形。

运行 `zig build vscode-install` 在默认配置文件中安装或更新 [VS Code 扩展](editors/vscode/README.md)。它为本机单独构建 ReleaseFast 引擎，将命令行工具、语言服务器、格式化器和 libtypst 一起装进扩展。指定已有配置文件可用 `zig build vscode-install -Dvscode-profile="Work"`。手动设置的工具路径优先，清空这些设置即可使用内置版本。

PDF 的生成工具信息写作 `huak <版本> (Typst <版本>)`，同时记录在 `Creator` 和 XMP `CreatorTool` 中；Typst 版本来自实际加载的 libtypst。

## 诊断级别

`huak run` 和 `huak watch` 对每种透明度展开近似默认警告一次。同一次执行有多幅图或多种输出时也只报告一次。用 `huak --help` 查看可配置的代码和默认级别。

在入口脚本所在目录或上级目录最近的 `huak.zon` 中加入 `.diagnostics`。例如，允许渐变近似，但在相邻色标无法区分时阻止导出。

```zig
.{
    .diagnostics = .{
        .flatten_gradient_approximation = .info,
        .flatten_stop_precision = .@"error",
        .flatten_mesh_approximation = .warning,
    },
}
```

| 级别 | 行为 |
| --- | --- |
| `.off` | 隐藏这条诊断 |
| `.info` | 输出提示，继续导出 |
| `.warning` | 输出警告，默认继续导出 |
| `.@"error"` | 报告本次执行的全部可见诊断，停止导出，保留已有文件 |

逐条按命令行、入口项目、用户清单、内置默认值的优先级取值。用户清单通常是 `~/.config/huak/huak.zon`，也可用 `HUAK_CONFIG_DIR` 指定目录，或使用 `$XDG_CONFIG_HOME/huak/`。依赖包的配置不改变入口策略。命令行可以重复使用 `--diagnostic` 指定不同代码。`--warnings-as-errors` 最后将仍为警告的诊断提升为错误。

```sh
huak run figure.huak --diagnostic flatten_gradient_approximation=info --output figure.svg
huak watch figure.huak --warnings-as-errors --output figure.pdf
```

`check` 检查清单和脚本，不运行绘图代码。语法错误、类型错误和运行失败始终中止构建。配置只影响报告与导出，计算精度保持不变。

终端在标准错误流上用青色、黄色、红色标出提示、警告、错误。管道和文件默认无色。`NO_COLOR=1` 禁用颜色，优先于强制着色的 `CLICOLOR_FORCE=1`。`watch --json` 保持纯文本，在 `success` 和 `error` 事件的 `diagnostics` 数组里列出每条可见诊断的 `code`、`severity` 和 `message`。修改清单会触发重建。

## 三维投影

二维和三维路径共用 `--`、`&` 和 Bézier 构造器。用 `space` 拉伸、旋转、扫掠或放样轮廓，再将模型投影成二维路径。棱线、曲面轮廓和模型交线可分别设置线型。画半透明表面时按 `projection.layers` 从远到近填色、描边。[同一条圆弧生成曲面和实体](examples/space/profiles.huak) · [圆柱穿过透明球](examples/space/solids.huak) · [圆环与贴面螺旋](examples/space/torus.huak)

桌面版 `huak` 直接静态链接三维投影适配层与 OCCT 8.0.2 建模工具包（由 `zig build` 从 `build.zig.zon` 锁定的源码编译），无需安装 CMake、系统 OCCT 运行库或额外的投影动态库。[OCCT 8.0.2](https://github.com/Open-Cascade-SAS/OCCT/releases/tag/V8_0_2) · [许可证与声明](src/drawing/space/licenses/) · [三维接口与构建说明](src/drawing/space/README.md)

```sh
zig build install
zig-out/bin/huak run examples/space/torus.huak --output torus.svg --output torus.pdf
```

## 从交织路径取得空间坐标

`weave.lift` 按交点的上下关系为二维中心线计算高度，按查询顺序返回带长度单位的三维点。每个查询为 `[路径下标, 轮廓下标, 源路径参数]`。两个下标从 0 开始，参数与 `geometry.path_crossings` 一致，每经过一段原生曲线加 1，抬笔后继续计数。

```huak
import weave.lift
import assertions.assert

a := path((0pt, 5pt), (10pt, 5pt))
b := path((5pt, 0pt), (5pt, 10pt))
p := lift([a, b], [[0, 0, 0.5], [1, 0, 0.5]], crossings: [[1], []], height: 4pt)
assert(p[0].z - p[1].z == 4pt)
```

`crossings` 沿用 `weave` 的有符号编号，每条路径对应一个列表。正号上穿，负号下穿，空列表采用另一支的指定或默认的后经过在上。默认高度差下限为 1pt，可用 `height` 指定。高度差可以大于下限。

XY 直接在原曲线上求值。高度按测得的弧长平滑插值，闭合轮廓首尾周期衔接。开放轮廓在最外两次经过之外按端点斜率延伸。没有交点的轮廓高度为零。`tolerance` 默认为 0.001pt，用于查找交点和路径测量。

[闭合双圆与开放自交曲线的高度图](examples/language/lift.huak)

### 有限宽材料面（Zig 几何接口）

[`drawing.pen.Ribbon`](src/drawing/pen/Ribbon.zig) 在 `Lift.Layout` 上构造材料面。`Ribbon.init` 只接受固定居中圆笔，`Ribbon.fromStrokes` 还支持其他固定凸笔尖。两者都不支持运动笔。直线、三次曲线和仿射圆弧保留原生局部参数，虚线沿用源路径时钟。采样点保留面片、局部坐标和源路径位置，同一个投影点可以有多个原像。调整穿插顺序后，可以复用材料面和投影范围。

```zig
// layout 已持有经过配对，lift 是该布局的一份高度解。每条路径对应一支笔。
var ribbon = try drawing.pen.Ribbon.init(allocator, &layout, pens, gap, .{});
defer ribbon.deinit();
for (ribbon.patches, 0..) |_, i| {
    const ink = (try ribbon.tile(i, .ink)).?;
    const section = try ribbon.section(&lift, i, ink.t.low);
    const center = try section.at(0);
    const box = try ribbon.bounds(&lift, ink);
    std.debug.assert(box.xy.contains(center.point));
}
```

圆笔主体的横坐标 `u` 是沿左法向的有符号距离。端帽和连接按半径参数生成，方帽与斜接处的外圈沿相同笔形放大，平帽止于端点。投影雅可比范围含零或为 `null` 时，不能据此排除折叠。可用 `zig build bench -Dbench=ribbon -Doptimize=ReleaseFast` 复测。

### 上包络与二维可见区域

`weave()` 与 `weave.visible` 按交点声明求出高度，用 `Ribbon.fromStrokes` 构造材料面，在联合参数域求解上包络与深度留白。前者对每条原始笔迹裁剪一次，后者返回可直接用于布尔运算的可见区域。无法认证时报告错误。详见[示例、留白、权限与精度](src/drawing/visibility/README.md)。

## 本地 Playground

本地构建 Playground 需要 Rust 的 Wasm 目标。

```sh
rustup target add wasm32-wasip1
zig build playground
```

将静态 HTTP 服务器的根目录设为 `zig-out/playground/`，在浏览器打开服务地址。从 **Examples** 下拉列表选择示例即可编辑并渲染，选回 **Scratchpad** 可继续编辑原稿。构建时会自动收录 `examples/`（含 `space/` 三维示例）与 `packages/*/examples/` 下的 `.huak` 示例及 `@uwni/*` 包源码。

## 颜色、色板与主题

用 `theme.light()`、`theme.dark()` 或 `theme.monochrome()` 为一幅图选择背景、墨色、主体色、辅助色和强调色。每次调用都返回独立的主题，可以在同一个脚本里并排绘制。见[三种主题和常用色板](examples/language/palettes.huak)。

`palette.huak()` 默认依次使用群青、朱砂、石绿、粉紫、赭黄和浅石青。粉紫由朱砂和群青调入白垩，赭黄由黄赭石调入雌黄，浅石青由石青调入白云母粉。深色主题将同一组六色调亮，保留系列顺序。浅色主题的 `primary`、`secondary`、`accent` 分别是群青、石绿和朱砂。

这些色值是矿物颜料的 sRGB 近似色。可直接使用 `colors.ultramarine`、`colors.cinnabar`、`colors.malachite`、`colors.azurite`、`colors.orpiment`、`colors.ochre`、`colors.graphite`、`colors.muscovite` 和 `colors.chalk`。例如 `color.mix(colors.azurite, colors.muscovite, 0.5)` 可以得到不透明的浅蓝色。

```huak
import paint.*
import palette
import theme
import colors.alpha

t := theme.light()
values := [-2, -1, 0, 2, 4, 6, 8]
error_color := palette.sample.with([t.primary, t.grid, t.accent], levels: [-2, 0, 8])
default drawing picture(80mm, 24mm) do
    +rectangle((0mm, 0mm), 80mm, 24mm) filled t.paper
    for i in 0:len(values)-1 do
        +circle((10mm + i*10mm, 12mm), 4mm) filled error_color(values[i]).alpha(0.9)
    end
end
```

| 需要 | 写法 |
|---|---|
| 构造颜色 | `color.rgb(r,g,b[,a])`、`color.hex("#3366cc")`、`color.hsl(210deg,0.8,0.5)`、`color.hsv`、`color.oklab`、`color.oklch` |
| 命名颜色与明暗调整 | `import colors.*` 后使用 `blue.lighten(0.2)`、`red.darken(0.4)`、`teal.alpha(0.5)`。也可以 `import colors as color` 后写 `color.blue` |
| 循环取色 | `palette.pick(t.series, i)` 从下标 0 开始，超过末尾后从头再取 |
| 按值取色 | `palette.sample(stops, x)` 默认按 0 到 1 均匀分布。指定 `levels:` 后按严格递增的实际数值插值，越界取端色 |
| 离散化和反转 | `palette.steps(stops, 7)` 含两个端点，取一个颜色时取中点。`palette.reversed(stops)` 返回新列表 |
| 空间渐变 | `gradient.linear(a, b, colors)`、`gradient.radial(center, radius, colors)` |
| 路径渐变 | `pen(gradient.arclength(colors), 2pt)`、`brush.round(gradient.source(colors), 2pt)` |
| 二维颜色场 | `gradient.field(a, b, f)`，其中 `f(x, y)` 返回颜色 |

`stops` 是普通颜色列表。分类可选 `palette.huak()`、`tableau10()`、`okabe_ito()`、`set1()`、`pastel()`。连续配色可选 `grayscale()`、`sequential()`、`diverging()`、`viridis()`、`plasma()`、`inferno()`、`magma()`、`cividis()`、`coolwarm()`、`rd_bu()`、`twilight()`、`turbo()`、`rainbow()`。这些函数都在 `palette` 模块内，每次返回一份新列表。

`colors` 可以是颜色列表或[一元颜色函数](src/language/color/README.md)。空间渐变用 `offsets` 指定列表中各色的位置，路径渐变用 `levels`。函数直接接收取色坐标，`tolerance` 控制线性化的通道误差。用 `color.sample(g, q)` 可以按标量坐标读取已构造的一维渐变。

`color.mix(a, b, t)`、`palette.sample`、`palette.steps` 和渐变色标默认在 sRGB 通道上插值，可选 `space: "oklab"`。透明度始终独立线性插值。Oklab 和 OKLCH 颜色转回 sRGB 后逐通道截到 0 至 1。

路径渐变用于描边。`gradient.arclength(stops)` 沿整条路径的弧长均匀变色。要在每个子路径上重新开始，传入 `scope: "contour"`，或直接使用 `brush.spectrum(curve, 2pt, stops)`。要按原始参数着色，先给线段设置 `gradient.source`，再用 `transform.mapped` 映射描边对象。见 [Gaussian chirplet 的瞬时频率配色](examples/language/gaussian_chirplet.huak)。

## 让线端贴合另一条描边

`paint.connect(a, b, …)` 接收至少两个静态路径对象，按参数顺序返回一张新 `picture`，原对象保持不变。下面的线段左端恰好碰到圆环外缘，右端伸到了另一个圆环的中心线上。两端分别延伸和裁切，沿圆弧收口。

```huak
import paint.*

radius := 6pt
width := 4pt
distance := 40pt
rim := pen(rgb(0.2, 0.3, 0.6), width)
wire := pen(rgb(0, 0, 0), 2pt)
left := draw(circle((0pt, 0pt), radius), rim)
right := draw(circle((distance, 0pt), radius), rim)
link := draw(path((radius+width/2, 0pt), (distance-radius, 0pt)), wire)
default connect(left, link, right)
```

只有开路径的平头端面参与调整。函数检查各对象原有的墨迹轮廓，保留线条中途的交叉与两端原有的间隙。圆头、方头或无法横跨整个端面的边界保持原样。若多个目标同时符合条件，按传入顺序取第一个能完成调整的目标。调整后的描边以原画笔的颜料填充。

## 沿路径改变笔尖

`moving()` 中的 `t` 从 0 到 1，表示当前子路径的弧长比例。下例使用同一支笔绘制曲线和擦除指定对象。方笔的横向尺寸随 `t²` 增长，纵向尺寸减半，同时旋转 135°。

```huak
import paint.*
import pen_motion.*
import pen.pensquare

turn := moving() do
    (scaling x (1 + t * t) y (1 - t / 2)) followed by (rotation by (135deg * t))
end
brush := pen(rgb(0.10,0.25,0.26), nib:pensquare(8pt), motion:turn, tolerance:0.01pt)
```

`t` 是无量纲的符号变量，可以传给参数类型为 `expr` 的函数，也可以用局部变量复用同一段计算。每条轨道支持加减、乘法、取负和除以非零常数，最高 12 次。缩放量无量纲，旋转量可用角度或无量纲的弧度数。分段线性变化仍可写成 `varying from 1 to 2` 或一列 `[进度, 值]` 关键帧。

需要在块外构造表达式时，可用 `x := expr.symbol()` 创建独立变量，用 `expr.equal(x * x, 1)` 保存关系。`moving()` 和 `solving s` 块内的 `==` 对已知值返回布尔值，遇到符号表达式则生成关系。`solving s` 中含求解器未知量的等式会加入方程组。求解器未知量和符号表达式不能混用。

在 `drawing` 块内，`+draw guide with brush` 用这支笔绘制轨迹。`eraser` 返回一个可反复调用的函数，只擦掉指定对象的内容，夹在它们中间的网格也能保留。

```huak
page := picture(100pt, 44pt)
band := rectangle((0pt, 0pt), 100pt, 44pt) filled rgb(0.8, 0.9, 0.85)
grid := draw((0pt, 12pt) -- (100pt, 12pt), pen(rgb(0.7, 0.3, 0.2), 1pt))
curve := draw((7pt, 22pt) ~~ (50pt, 32pt) ~~ (91pt, 22pt), brush)
drawing page do
    +band
    +grid
    +curve
    erase := eraser([curve, band], brush)
    erase((25pt, 0pt) -- (25pt, 44pt))
    erase((75pt, 0pt) -- (75pt, 44pt))
end
default page
```

块外写 `erase := eraser(page, [curve, band], brush)`。省略笔时，传给返回函数的路径表示要擦掉的闭合区域。比如 `punch := eraser(page, [band])` 后调用 `punch(circle((15pt, 8pt), 3pt))`，只给色带挖一个透明圆孔。

`followed by` 按书写顺序应用变换。参数可使用加减乘和常数除法，最高支持 12 次多项式。缩放要求 Bernstein 控制值非负。需要折点时可写 `rotation by [[0,0deg],[0.4,90deg],[1,30deg]]`。完整一圈可直接写 `360deg * t`。

`path_frame()` 把笔尖的局部 x 轴对准原曲线切线，y 轴对准左法线。标准库函数 `along_normal()` 先旋转 90° 再应用这个坐标系，让原本沿 x 轴的长轴始终垂直于路径。沿用上例的导入，可以这样绘制一条曲线：

```huak
turn := (scaling x 4 y 1) followed by along_normal()
ink := pen(rgb(0.2,0.4,0.7), nib:pensquare(2pt), motion:turn, tolerance:0.05pt)
guide := bezier((5pt,8pt),(18pt,30pt),(32pt,2pt),(45pt,20pt))
export page := drawing picture(50pt,32pt) do +draw guide with ink end
```

段内方向由原始 Bézier 导数求得，`tolerance` 控制输出轮廓的空间误差。`~~` 和 `smooth(...)` 构造的 Hobby 光滑接点只保存一份求解切向，包括闭合接缝。编辑一侧决定切向的控制柄后，该侧改用当前曲线的导数。移动接点会使两侧的旧切向同时失效。手写 Bézier 的接点按两侧实际切向判断，可消去的停点使用极限切向。每个子路径独立定向，整条子路径静止时无法确定方向。

在相邻路径段的尖角处，`along_normal` 和 `path_frame` 均接受 `corner` 参数：

- `along_normal(corner:"rotate")` 把笔尖中心固定在接点，沿最短转角连续扫到出射方向。恰好折返 180° 时取路径坐标系的正转角。
- `along_normal(corner:"overlap")` 取入射与出射笔迹的并集。重叠区域只着色一次，角外只在旋转途中才会经过的区域保持空白。
- 省略参数或传 `"strict"` 时，两侧有向切线不一致会报错。

两种转角处理都保留同一条路径和连续的弧长进度，转角本身不占弧长。缩放、宽度和其它按进度变化的参数在转动时保持接点值。闭合接缝使用相同的策略，仍要求其它运动在首尾给出兼容的笔尖位置。

`tolerance` 指路径坐标系里的物理长度，默认 0.001 pt。引擎按误差预算细分中心线、椭圆笔尖和运动，在每个区间内连续构造边界。绘制和擦除共用可输出至 SVG 和 PDF 的轮廓，两种格式的坐标精度按较严者检查。精度或工作量超限会报错。闭合子路径要求笔尖首尾位置在接缝预算内一致。动态笔的端部和拐角由笔尖本身形成，目前仅支持实线。

`profile:[[0,1pt],[0.5,14pt],[1,1pt]]` 是圆笔沿弧长变宽的简写，使用相同的扫掠算法。已有脚本如需横截面宽度、平头或斜接的旧几何，可显式调用 `pen.profile_outline`。[可运行的绘制与擦除示例](examples/language/erase.huak) · [几何基准](bench/README.md)

## 更多示例

- [绘图脚本](examples/language/)涵盖平滑曲线、笔触和路径交织。
- [三叶结](examples/language/trefoil.huak)用 `ab & bc & ca` 把三段首尾相接的 Bézier 曲线拼成一条路径。
- [矩阵标注](examples/language/anchors.huak)用 Typst 标签标记矩阵元素，`m.anchors["a"]` 读出 Typst 排出的位置，再在元素之间画箭头。
- [Huak 标志](examples/huak-logo.huak)用 `import regions.{union, minus}` 引入区域运算，再用 `a union b` 合并字形轮廓。需要交集或对称差时，可从同一模块导入 `inter` 或 `xor`。
- [选择性擦除](examples/language/erase.huak)对照展示点划线、异形笔尖、变宽圆笔和旋转笔尖。
- Plot 提供折线图、误差棒和热图的 [SVG 图集](packages/plot/gallery/) 和[绘图脚本](packages/plot/examples/)。
- [Nodegraph](packages/nodegraph/README.md) 用节点和箭头绘制关系图。
- [Circuit](packages/circuit/README.md) 用具名端口连接电子元件，附[元件图集](packages/circuit/gallery/catalog.svg)和 [RC 滤波器示例](packages/circuit/examples/filter.huak)。
- [画笔包](packages/brushes/README.md) 的随机篆刻刀支持朱文与白文，可分别调节缺口大小和密度。
