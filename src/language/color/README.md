# language/color

颜色函数（1D/2D `ColorFunction`）、颜色表达式图、跨分支盒证明与二维颜色场区域分解子系统。

## 依赖边界

- **单向依赖**：`../symbolic/`（通用符号解释器与前向基本块控制流）、`@import("drawing")`（`style`、`expr`、`implicit`、`region`、`algebra.constrained`）及语言运行时值读取。
- [../root.zig](../root.zig) 导出 `ColorFunction` 与 `ColorGraph`。[../runtime/paints.zig](../runtime/paints.zig) 为 `gradient.linear`、`radial`、`arclength`、`source` 绑定一元颜色函数，为 `gradient.field` 绑定二元颜色函数。

## 一维渐变

```huak
fn ink(q:float) -> color
    return color.rgb(1-q, 0.2, q*q)
end
wash := gradient.linear((0pt,0pt), (80pt,0pt), ink)
glow := gradient.radial((40pt,40pt), 40pt, ink)
along := gradient.arclength(ink)
timed := gradient.source(ink, domain:[0,1])
```

前三个构造器的取色坐标都在 `[0,1]` 上，分别表示轴向投影、相对半径和相对弧长。`source` 使用原始路径参数，可以通过 `domain` 指定函数区间，或用 `from` 和 `to` 指定仿射映射。空间渐变可填充或描边，路径渐变只用于描边。

四个构造器都可直接传入颜色列表。空间渐变用 `offsets` 指定从 0 到 1 的位置，路径渐变用 `levels` 指定取色坐标中的位置。`space` 可选 `"rgb"` 或 `"oklab"`。这些参数属于列表，函数内部可以用 `color.sample` 复合色标。

默认按 `tolerance` 验证各 RGBA 通道的线性插值误差。无法证明时会报错，显式选择 `allow_estimates:true` 才允许估计。`color.sample(g,q)` 按标量坐标读取已构造的一维渐变。空间渐变和函数渐变保存线性化后的 RGB 色表，复用时不会重新执行原函数。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `function.zig` | `ColorFunction(dim)` 主接口：`bind`、`sample`、`bounds`、1D/2D `linearize` 与显式色标直通优化 |
| `graph.zig` | `ColorGraph(dim)` 颜色表达式 DAG：固定色、通道构造、混色与色标采样的点求值与受约束包络 |
| `expressions.zig`、`program.zig` | 颜色指令解释、捕获绑定与冻结后的 1D/2D 执行计划（`Program`） |
| `IntervalPlan.zig`、`intervals.zig`、`partition.zig` | 一维有序分段计划、色标原像求解与单侧极限合法性校验 |
| `BoxCover.zig`、`box_guards.zig` | 二维跨分支 DAG 包络遍历与按需延迟物化的约束守卫集合 |
| `field_regions.zig`、`leaf_query.zig`、`thin_zero.zig` | 谓词驱动的二维区域分解（复用 `drawing.implicit` 抽取曲线边界）、叶区域查询与零测度集合检查 |

## 测试

对应单元测试位于 [../tests/color/](../tests/color/)，随 `backend` 套件运行。
