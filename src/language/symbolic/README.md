# language/symbolic

通用的字节码前向符号解释器与基本块控制流分析引擎，不依赖颜色或几何绘制概念。

## 依赖边界

- 依赖 `../bytecode.zig`、`../builtin.zig`、`../numeric.zig` 与 `@import("drawing").expr` / `units`。
- **禁止反向依赖 `../color/`**；颜色函数与二维颜色场专用管线位于 [../color/](../color/README.md) 并单向依赖本目录。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `interpreter.zig` | 参数化策略驱动的字节码前向符号解释器（同时支持一维区间分段与二维条件基本块） |
| `analysis.zig` | 1D 区间策略（`Intervals`）与 2D 条件公式策略（`Formula(dim, mode)`） |
| `Parameters.zig`、`bindings.zig` | 形式参数槽位绑定与编译期/冻结期符号存储预算 |
| `scalar.zig` | 标量算术、比较与极值指令到 `drawing.expr.Builder` 的符号转译 |
| `boolean.zig` | 符号布尔谓词（`Predicate`）、条件选择（`Select`）与逻辑组合 |
| `blocks.zig`、`block_frame.zig`、`block_parameters.zig` | 2D 前向基本块 DAG 构建、栈帧汇合合并与按前驱列存储的块参数表 |

## 测试

对应单元测试与测试 VM 辅助位于 [../tests/symbolic/](../tests/symbolic/)，随 `backend` 套件运行。
