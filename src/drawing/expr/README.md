# drawing/expr

有量纲标量表达式图、区间值域、Bernstein 误差包络、自动微分梯度与一维条件求解，对外通过 [../expr.zig](../expr.zig)（即 `drawing.expr`）暴露。

## 依赖边界

- 依赖 `algebra` 与 `units`，不依赖语言 VM、AST 或字节码。
- `Builder` 按拓扑序追加不可变前缀节点，`Program` 只读借用，支持并发读取。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `../expr.zig` | 外观入口：`Builder`、`Program`、`Node`、`Bindings(dim)`、`Comparison`/`Extremum` 与结构相等检查 |
| `evaluation.zig`、`scalar_bound.zig`、`range.zig`、`memo.zig` | 1D/2D 点求值、带舍入界的 Bernstein 标量包络（含 2D 约束感知收紧）、保守值域与每遍局部缓存 |
| `gradient.zig` | 二维前向模式区间自动微分 `(v, dx, dy, continuous, estimated)`，供隐函数边界认证复用 |
| `bernstein.zig`、`roots.zig`、`search.zig`、`Solver.zig` | 单变量多项式编译、Sturm 实根隔离与区间比较求解器 |
| `partition.zig`、`Jet.zig` | 开闭区间分段、单侧极限与一阶/二阶导数 Jet |

## 测试

对应单元测试位于 [../tests/expr/](../tests/expr/)，随 `geometry` 套件运行。
