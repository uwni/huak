# 沿曲线取色

[Gaussian chirplet](examples/chirplet.huak) 的相位以周为单位，写成 $20t+16t^2$。求导得到瞬时频率 $20+32t$ Hz。时间从 $-0.5$ 秒变到 $0.5$ 秒时，频率从 4 Hz 增至 36 Hz。顶部频率轴通过 `derived` 与底部时间轴共用同一个映射。

```huak
fn hz(t:float) -> float return 20+32*t end
interval := [-0.5, 0.5]
band := [hz(interval[0]), hz(interval[1])]
fn spectrum(f:float) -> color
    return color.sample([color.hex("bc3023"), color.hex("9850a4"), color.hex("0045ea")], f, levels: [4, 20, 36], space: "oklab")
end

ink := pen(gradient.source(spectrum, from: interval, to: band), 1.55pt)
```

在 `Graph(f, [a,b], pen: ink)` 中，源参数是传给 `f` 的横坐标。在 `Parametric(c, [a,b], pen: ink)` 中，它是传给 `c` 的参数。反向轴可以让参数沿绘制方向递减。阶梯的竖边上横坐标保持不变，断轴和虚线都不重新计时。

上例的频率随时间线性变化，因此可以用两对端点精确表达换算。如果颜色依赖参数的非线性运算，可以直接写成 `fn ink_at(t:float) -> color`，然后用 `gradient.source(ink_at, domain: interval)`。目前符号解释器只能分析受支持的运算，在函数体内再调用另一个自定义函数会报告 `Unsupported`。

## 色标和函数

- `gradient.source(colors, levels: xs, space: "oklab")` 直接用原参数查表。省略 `levels` 时色标均布于 $[0,1]$。可以用 `from: [a,b], to: [c,d]` 给出仿射换算，两个区间均可反向。原参数必须落在 `from` 内。
- `gradient.source(f, domain: [a,b], tolerance: 0.001)` 在声明的闭区间上分析一元颜色函数。默认区间为 $[0,1]$。使用仿射换算时由 `to` 决定函数区间，省略 `domain`。函数形式的颜色空间和色标位置由函数内部的运算决定。生成的色标在范围外延续端点颜色，误差保证只适用于声明的区间。
- `gradient.arclength(f)` 和 `gradient.arclength(colors)` 按归一化距离取色。默认按整条路径归一化，`scope: "contour"` 按轮廓分别归一化。
- `color.sample(ink.paint, t)` 读取路径渐变在指定输入处的颜色。弧长渐变传归一化距离。普通区域填充没有路径参数。

`palette.sample` 和 `color.sample` 共用同一个函数。对颜色列表指定的 `levels` 必须严格递增。要在某个值处跳变，可以把同一位置的两种颜色写进渐变，再将渐变交给取色函数。下面的 `step(t)` 在 $t<0$ 时返回黑色，从 $t=0$ 开始返回白色。

```huak
edge := gradient.source([color.hex("000"), color.hex("fff")], levels: [0, 0])
step := color.sample.with(edge)
```

渐变自己保存色标和颜色空间，取色时不能再次传入 `levels` 或 `space`。在符号颜色函数里复用渐变时，取色输入必须已经是色标坐标。带 `from` 和 `to` 的渐变可以直接求值，符号分析暂不支持嵌套这层换算。

## 曲线和误差

`draw(path(points), ink, parameters: ts)` 为每条路径命令指定终点参数，移动命令给出新轮廓的起点参数。若闭合命令没有增加边，其参数必须和前一个终点相同。未指定参数的原生路径默认每条可绘段用一个单位。

`mapped(draw(grid, ink), project, context, parameter: argument)` 先用 `argument(p, context)` 把采样网格上的点换成标量 $t$，再用 `project(t, context)` 算页面位置。两者也可以省略上下文。每条网格边上的换算须连续并严格单调。细分点取自网格，每条输出三次曲线按该段真实参数区间插值。这样在根号端点附近仍可用平方换元安排采样。精度耗尽或超过工作预算时报告错误。

颜色函数在构造渐变时完成绑定和分段，输出逐通道有误差界的 RGB 色标。只能估计误差的表达式会报 `Uncertified`。路径渐变的 `tolerance` 约束归一化 RGBA 通道。图层的 `tolerance` 是页面长度，约束自适应拟合在检查点的几何偏差。二者都不保证导出后的抗锯齿像素逐字节等于函数值。
