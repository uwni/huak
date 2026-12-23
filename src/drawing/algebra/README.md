# drawing/algebra

独立于几何、单位和语言运行时的基础代数与高精度算术层，对外通过 [../algebra.zig](../algebra.zig)（即 `drawing.algebra`）暴露。

## 依赖边界

- 仅依赖 Zig 标准库与本目录内模块，无几何或路径概念。
- 所有工作预算与分配上限由调用方显式传入（`Budget`、`takeWork`）。

## 模块分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `DoubleDouble.zig`、`Ball.zig` | 双倍精度浮点（error-free transformation）与严格误差球算术 |
| `Rational.zig`、`Bounds.zig`、`Budget.zig` | 精确有理数、向外取整的区间界与同时存活内存预算 |
| `bernstein/`（`root.zig`、`net.zig`、`constrained.zig`） | 1D/2D 编译期特化 Bernstein 系数网、带余项多项式算术，以及 Projected Polyhedron 盒收缩与 1D 凸极小极大约束证书 |
| `power.zig`、`sturm.zig`、`descartes.zig`、`filtered_roots.zig` | 幂基多项式、Sturm 序列与 Descartes 符号法则实根隔离、过滤求根 |
| `bezout.zig`、`RootValue.zig`、`quadratic.zig` | Bézout 结式/子结式、隔离实代数根比较与嵌套二次扩域 $a + b\sqrt{d}$ |

## 测试

对应单元测试位于 [../tests/algebra/](../tests/algebra/)，随 `geometry` 套件运行。
