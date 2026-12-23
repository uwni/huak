# tooling/definition

面向编辑器与 LSP 的符号索引、跳转定义、悬停信息与自动补全查询模块，对外通过 [../definition.zig](../definition.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `Query.zig`、`cursor.zig` | 依据文档行列位置定位 AST/词法节点与作用域上下文 |
| `targets.zig`、`records.zig` | 跨模块符号、记录字段与内建函数定义目标解析 |
| `hover.zig`、`completion.zig` | 类型签名/文档悬停展示与上下文补全候选项生成 |

## 测试

对应单元测试位于 [../tests/definition/](../tests/definition/)，随 `tools` 套件运行。
