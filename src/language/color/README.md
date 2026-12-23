# language/color

颜色函数（1D/2D `ColorFunction`）、颜色表达式图、跨分支盒证明与二维颜色场区域分解子系统。

## 依赖边界

- **单向依赖**：`../symbolic/`（通用符号解释器与前向基本块控制流）、`@import("drawing")`（`style`、`expr`、`implicit`、`region`、`algebra.constrained`）及语言运行时值读取。
- **对外入口**：经 [../root.zig](../root.zig) 导出 `ColorFunction` 与 `ColorGraph`，由 `runtime/paints.zig` 的 `gradient.source`、`gradient.arclength`、`gradient.field` 消费。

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
