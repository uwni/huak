# language/optimizer

静态优化由 [../optimizer.zig](../optimizer.zig) 编排。在链接后沿可达边传播不可变常量，在块内折叠表达式并删除死分支。寄存器分配随后处理局部变量转发。各阶段的证明条件和实测代价见[优化器与分发实验](../../../bench/vm-optimizer.md)。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `../optimizer.zig` | 优化管线编排入口 |
| `value.zig` | 优化期抽象常量值与不可变性规则 |
| `folding.zig` | 块内常量折叠、字面列表追加、静态分支化简、可达性与跳转目标重编号 |
| `propagation.zig`、`propagation/` | 沿可执行的控制流边传播不可变值，合并循环与分支事实，在宿主可能重入时撤销绑定事实 |

## 测试

对应单元测试位于 [../tests/optimizer/](../tests/optimizer/)，随 `tools` 与 `backend` 套件运行。
