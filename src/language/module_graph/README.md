# language/module_graph

多文件 Huak 程序的依赖图构建、包路径解析、循环导入检测与导出符号表组装，对外通过 [../ModuleGraph.zig](../ModuleGraph.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `loading.zig` | 按拓扑序加载源码文件、解析相对路径与检测循环依赖 |
| `packages.zig` | `std/` 标准库与外部包（`huak.zon`）命名空间路径映射 |
| `exports.zig`、`symbols.zig` | 模块导出表构建与跨模块符号可见性检查 |
| `MixfixContext.zig` | 跨模块导入的自定义优先级与 mixfix 语法上下文传递 |

## 测试

对应单元测试位于 [../tests/module_graph/](../tests/module_graph/)，随 `tools` 与 `backend` 套件运行。
