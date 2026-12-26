# language/tasks

纯函数构图任务的静态副作用证明、依赖规划与有界并发执行器，对外通过 [../tasks.zig](../tasks.zig) 暴露。

## 文件分工

| 文件 / 目录 | 职责 |
| --- | --- |
| `effects.zig`、`effects/` | 字节码级效果分析（`Analysis.zig`、`builtins.zig`、`calls.zig`、`values.zig`），证明函数是否线程安全、是否创建独占所有权及是否使用 Typst |
| `plan.zig` | 从已证明可并行的构图调用序列生成任务区间与依赖计划 |
| `Executor.zig` | 基于 `workers` 并发执行只读快照任务并按源码顺序提交结果 |

## 测试

对应单元测试位于 [../tests/tasks/](../tests/tasks/)，随 `backend` 套件运行。
