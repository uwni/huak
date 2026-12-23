# language/optimizer

字节码级静态优化管线：对编译器产出的基本块执行不可变常量传播、常量折叠与死分支消除，对外通过 [../optimizer.zig](../optimizer.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `../optimizer.zig` | 优化管线编排入口 |
| `value.zig` | 优化期抽象常量值与不可变性规则 |
| `folding.zig` | 算术、比较、逻辑与内建纯表达式常量折叠 |
| `propagation.zig`、`propagation/` | 基于控制流基本块的常量事实传播、别名追踪与死代码消除 |

## 测试

对应单元测试位于 [../tests/optimizer/](../tests/optimizer/)，随 `tools` 与 `backend` 套件运行。
