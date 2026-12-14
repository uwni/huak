# Arrows for Huak

Arrows 是独立的箭头包，模型照 Typst 的 [tiptoe](https://typst.app/universe/package/tiptoe/)：箭头头（mark）是线条的属性，一次调用画出线条和它的全部 mark。它不属于 huak 标准库，huak 不内嵌它，也不在 `catalog` 里注册。`packages/` 里的 plot 和 nodegraph 的箭头都由它画，以包路径 `"@uwni/arrows"` 导入。

- 入口：`arrows.huak`
- 模块：`arrows/`
- 示例：`examples/`
- 验收：在本目录运行 `zig run -OReleaseSafe tests/acceptance.zig -- ../../zig-out/bin/huak ../../libtypst/target/release/libtypst.dylib`
- 依赖本包：在自己的 `huak.zon` 的 `.dependencies` 里写 `.{ .name = "@uwni/arrows", .path = "<到本目录的相对路径>" }`，再 `import "@uwni/arrows"`。本包的测试和示例用相对路径导入自己。

```huak
import paint.{rgb, picture, append}
import geometry.bezier
import "arrows.huak" as arrows

pic := picture()
curve := bezier((0pt, 0pt), (30pt, 0pt), (40pt, 20pt), (60pt, 30pt))
append(pic, arrows.line(curve, pen(rgb(0.9, 0.4, 0.2), 1.3pt), tip: arrows.stealth, toe: arrows.bar))
append(pic, arrows.line((0pt, -20pt) -- (60pt, -20pt), pen(rgb(0, 0, 0), 1pt), tip: arrows.combine(arrows.stealth, arrows.stealth), marks: [arrows.along(arrows.disk)]))
default pic
```

包里有 `disk`、`square` 这类常见名字，建议像上例那样按名称空间导入，或只选用到的几个。`paint.*` 已导出 `circle`，所以 tiptoe 的 `circle` 在这里叫 `disk`。

## 一次调用

```text
line(curve, pen; tip: none, toe: none, marks: [], strands: [0pt], decoration: none) -> picture
```

- `tip` 画在路径终点，`toe` 画在起点并朝外，两者都取 `none` 或一个 mark。`marks` 放路径中途的 mark，例如 `along(stealth, 0.3)`：mark 的墨迹居中在弧长 30% 处，朝路径前进方向；要反向，用该 mark 的 `rev`。
- 没有 mark 时，`line` 就是用 `pen` 画出的原生描边，多股时每股一条。
- 有 mark 时，箭杆和所有用这支笔颜料（`pen.paint`）画的 mark 合成一条路径，按非零规则只上一次色。重叠处不会重复上色，所以不会出现缝；半透明颜料也不会在重叠处变深，渐变从箭杆连续画进箭头头。
- `strands` 是箭杆各股离路径的距离，正值在路径左侧，默认 `[0pt]` 即路径本身。多股时，路径的每一段沿法线平移（`transform.bent`），相邻两段在转角的角平分线上相接，和 Fletcher 接多股折线的做法一样：转弯内侧两段相交处截断，外侧沿各自末端的切线延长到相交（斜接，交点由 huak 的 solver 求出）。例如 `[-2pt, 2pt]` 画成双线，见下面的“接合”。
- `decoration` 取 `none` 或一个函数，只改两端 mark 之间的箭杆，例如波浪线。`line` 调用它时给出路径、toe 的墨迹在路径上止于多远、tip 的墨迹从多远开始（没有 mark 的一端给 `none`）；它返回改过的路径，mark 所在的那两段必须保持原样。mark 和 neck 始终在原路径上计算，所以碰不到装饰的拐点。多股时每股先从原路径取出，再各自交给 decoration，和 Fletcher 对每条 extrude 线分别加装饰一样。
- 箭杆每股的外形由 `pen.stroke_sections` 取得，虚线相位、连接和笔尖都和这支笔在整股上画出的一样，只是在两端 mark 的 neck 处截断。圆笔截出的是平口。扁笔尖截断处会留下笔尖的印子，所以截断点先往回退，退的距离是印子越过截断点的长度，使墨迹恰好止于 neck。中途的 mark 下面，箭杆不断开。
- 颜料与线不同的部分不并进这条路径，各自单独画：
  - 双色 mark 的填充色（例如 `fill: rgb(1,1,1)`）画在线的路径下面，就像填充在自己的轮廓下面；
  - 其余另一种颜料的部分（例如 `inked` 的 mark）画在线的路径上面。
- mark 的线宽是笔在该处垂直于路径方向的宽度，用 `penoffset` 量出：圆笔就是笔宽，扁笔尖随方向变化。
- 线条有 mark 时必须是单一子路径且长度不为零；只带中途 mark 时可以是闭合路径。

## mark 是函数

mark 是第一个（位置）参数为 `line:Line`、其余配置放在 `;` 后并带默认值的函数，用 `.with(...)` 设置：`stealth.with(inset: 0.2)`、`disk.with(fill: false)`。`Line` 有四个字段：`paint`、`thickness`、整条线的长度 `length`（`line` 总会给出；单独画一个 mark 时取 `none`），以及线的两端有几端带 mark 的 `ends`（默认 1）。mark 返回 `Mark`：

| 字段 | 含义 |
|---|---|
| `pieces` | 局部坐标下的墨迹，尖端固定在原点。每块 `Piece` 指定路径、填充和描边颜料（不画的取 false）、描边宽度、线帽和连接。 |
| `axis` | 可选的第二个定位点，类型为 `vec2?`。箭杆从此点指向原点，两点必须分开。省略时使用局部 +x 方向，刚性放置时沿尖端切线。 |
| `back` | 下一个 mark 从尖端往回多远接上，即 tiptoe 的 `end` |
| `neck` | 通常不给：箭杆在 mark 的墨迹里止于何处由 `line` 算出（见“接合”）。在自己前面留空的 mark（`gap`）才给出箭杆各股从尖端往回多远止住 |
| `bend` | true 时 mark 随曲线弯曲（`transform.bent`），false 时保持形状 |

`line` 把每块路径映射到曲线上，再在那里上色。自定义 mark 遵守同样的约定即可，`line` 不区分预定义的和自定义的。`glyph(mark)` 在尖端坐标下单独画出一个 mark；`neck(mark, line, offset)` 给出离轴线 `offset` 的一股箭杆在这个 mark 里止于尖端后多远；`strand(curve, offset)` 给出离路径 `offset` 的那一股。只在一侧离开线的自定义 mark，用 `stem(at, line)` 留一段一个线宽长的梗，让线止在里面，见 `hooks` 的 `side`。

## 预定义 mark

尺寸和 tiptoe 一样，是固定部分加若干倍线宽（下表 t 为线宽）。

- 尺寸参数取 `none` 时用默认值，给长度则用该长度。
- `fill` 取 true 时用线的颜料填充，取 false 时只画轮廓，给颜料则用它填充、再用线的颜料描边。三种画法下 mark 的外形尺寸相同。

| mark | 参数（默认） |
|---|---|
| `stealth` | `length` 3pt+4.5t，`width` 0.8·length，`inset` 0.4，`fill`，`rev` |
| `triangle` | 同 stealth，没有凹口 |
| `round` | 同 stealth，转角为圆角 |
| `straight` | `length`、`width`、`rev`：开口箭头 |
| `barb` | `width` 3pt+4.5t，`sweep` 180deg，`rev` |
| `hooks` | 同 barb，另有 `side`："both"（默认）、"left" 或 "right" 只画一侧的钩，钩沿一段梗离开线 |
| `tikz` | `width` 3pt+4.5t：TikZ `to` 的弯钩 |
| `asymptote` | `length` 15t（`arrowsize`），`angle` 15deg，`fill`，`rev`：Asymptote 的 DefaultHead，见下 |
| `bar` | `width` 2.4pt+3.6t，`align` "center" 或 "end" |
| `bracket` | `width` 2.4pt+3.6t，`length` 0.3·width，`rev` |
| `disk`、`square` | `length` 4t，`width` = length，`fill`，`align` |
| `diamond` | `length` 4√2·t，`width` = length，`fill`，`align` |
| `rays` | `count` 4，`length` 2.8t，`phase`，`align` |

`disk`、`square`、`diamond`、`rays` 居中在端点上，放置时不弯曲。

`asymptote` 照 Asymptote 3.16 `plain_arrows.asy` 的 DefaultHead：线的末端绕尖端各转 `angle`（arrowangle），由距尖端 `length` 处与线垂直的直线封口，先用线的颜料填充，再用同一支笔描边（FillDraw，圆连接），所以转角被笔圆化，墨迹比 `length` 长一个线宽。默认长度是 Asymptote 的 `arrowsize`，即 arrowfactor 15 倍线宽，包里以 `arrowsize(thickness)` 给出；和 drawarrow、drawarrow2 一样，它最多占所在线长的 arrowsizelimit（一半），两端都带 mark 时最多 arrow2sizelimit（三分之一），所以要用 `Line` 的 `length` 与 `ends`。轮廓整体后移半个线宽，圆化的尖端正好落在线的端点。在曲线上它和其他箭头一样随线弯曲；Asymptote 是把曲线自身的末段绕尖端旋转，两者在直线上相同。

组合子：

- `combine(a, b, …)`：每个 mark 接在前一个的 `back` 处，箭杆止在最后一个 mark 里：它是箭杆从后面最先碰到的墨迹，或者它给出的 neck。
- `gap(distance)`：combine 里的间隔。
- `rigid(mark)` 保持形状，按尖端和 `axis` 确定朝向。三角箭头取底边中心，燕尾箭头取凹口，单侧钩取短梗中点。
- `bending(mark)`：随线弯曲，即 `rigid` 的反面，例如让 `disk` 接多股箭杆。
- `inked(mark, paint)`：mark 改用另一种颜料，线宽不变。

## 接合

- 尖端按弧长定位。弯曲的 mark 由 `transform.bent` 放置，轴线就是路径本身。
- 刚性 mark 从尖端沿路径向箭杆一侧寻找第一个与尖端直线距离等于 `norm(axis)` 的点，令 `axis` 落在该点。找不到时沿尖端切线放置。例如箭尖在原点的三角形取 `axis: (-length, 0pt)`，沿轴线切去半边后仍可保留这个点。`back` 只管排列间距，`neck` 只管箭杆收口。
- `line` 和 `neck` 会先把局部轴线转到 +x 方向。`combine` 在这个坐标系里排列各个 mark，使用最后一个给出 `axis` 的 mark 平移后的定位点。末尾的 `gap` 不改变朝向。`glyph` 直接绘制原局部坐标下的图形。见 [刚性箭头测试](tests/rigid.huak)。
- 每股箭杆都按同一条规则止住：从后往前，找第一段“这股箭杆整个端面都落在 mark 墨迹里”的区间，取它的中点。区间由 huak 的区域运算从 mark 的实际墨迹算出：从这股箭杆所在的横带里减去墨迹，剩下的各块在轴向上的范围之间就是端面放得下的地方，不为每种 mark 手推公式。实心头得到的是凹口与“头部宽度等于箭杆宽度”之处之间的中点，描边的 mark 得到其描边横过这股箭杆的那一小段的中点。所以箭杆不会从尖端或两侧露出来，也不会进入空心 mark 的内部；墨迹接不住某一股（例如三股线比箭头宽）时报错，不凑位置。短于区域运算容差 0.001pt 的区间不算。
- 画在线的路径下面的双色填充不算墨迹，因为箭杆端头会从填充上透出来；`inked` 的 mark 画在上面，整个算数。
- 离开轴线的箭杆只能止在随线弯曲的 mark 里：弯曲的 mark 在尖端坐标里的横带正好映射成曲线旁的那一股，算出的位置是精确的；保持形状的 mark 是直的，而曲线上它旁边的箭杆是弯的，所以 `line` 对它只接轴线上的一股，多股时报错。需要时用 `bending` 让它弯曲。
- 一侧离开线的 mark（单侧的钩）旁边没有墨迹接住线的另一边，它沿一段一个线宽长的梗离开线（`stem`），线止在梗里；梗与线同宽，两者的边重合，合并成一条路径后没有缝。
- 合并路径里每块外形的绕向都是逆时针：描边外形由 `stroke_sections` 规范化，填充块按控制点算出的有向面积确定方向，必要时反转。这样重叠的各块按非零规则相加，不会互相抵消成洞。

`tests/joins.huak` 在直线、曲线和圆弧上，用三种线宽逐个检查每种 mark 的最终墨迹区域；`tests/strands.huak` 对双股、三股的箭杆逐股做同样的检查，另查起点的 mark、无 mark 的多股线、虚线相位和直角转弯处的斜接；`tests/decoration.huak` 检查 decoration 只改两端 mark 之间、mark 仍站在原路径上、箭杆仍止于 mark 内，以及多股各自加装饰：

- 箭杆（每股）端面在 mark 之内；
- 箭杆露在 mark 外的部分每股只有一块；
- 箭杆不会多出独立的一块。

这些检查都以区域运算的容差 0.001pt 为界：单侧的钩的梗与线同宽，边重合处的数值误差在这个量级。

`tests/acceptance.zig` 另外用 Poppler 把 PDF 光栅化，沿每支箭头的轴线检查三件事：

- 实心箭头从箭杆到头部一直是深色；
- 渐变箭头的灰度从箭杆连续过渡到头部，没有跳变；
- 50% 透明的箭头全程灰度一致。

每项检查各配一条对照行，按会失败的方式来画：

- 箭杆与箭头头边对边相接；
- 箭头头用平移过的渐变上色；
- 箭杆与箭头头是两个半透明对象。

对照行证明这三种缺陷确实会在光栅图上显出来，检查能把它们找出来。
