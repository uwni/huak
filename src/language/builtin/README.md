# language/builtin

按命名空间组织的 Huak 内建函数静态签名表，对外通过 [../builtin.zig](../builtin.zig) 汇总并生成类型化的编译期参数结构体（`builtin.Arguments(id)`）。

## 文件分工

| 文件 | 命名空间与范围 |
| --- | --- |
| `values.zig` | 核心值与数学：`math`、`color`、`solver`、`expr`、类型转换、集合与随机函数 |
| `geometry.zig` | 平面与空间几何：`geometry`、`transform`、`weave` 与三维模型/投影构造 |
| `drawing.zig` | 绘图与动画：`pen`、`gradient`（含 `gradient.field`）、`picture`、`object`、`text`、`animation` |

## 约束

- 新增或修改内建函数名称/参数后，需检查 `language/runtime/builtin_calls.zig` 的穷举路由与 `language/tasks/effects/builtins.zig` 的并发效果分类，并运行 `zig build editor-grammar` 核对编辑器语法。
