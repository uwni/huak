# language/compiler

AST 到优化前字节码的编译前端：负责名称解析、类型推断与检查、运算符/mixfix 消解、模块导入连接与字节码发射，对外通过 [../compiler.zig](../compiler.zig) 暴露。

## 依赖边界

- 依赖 `ast`、`parser`、`module_graph`、`precedence`、`types`、`builtin`、`bytecode`、`optimizer` 与 `@import("drawing").units`。
- **不依赖 `Runtime` 或 `libtypst`**，可供 `huak_tooling` 独立运行静态检查。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `Compiler.zig`、`Context.zig` | 模块编译状态、函数局部槽、指令发射与表达式结果 |
| `symbols.zig`、`assignments.zig`、`TypeEnv.zig` | 绑定和声明依赖、首次写入时推断类型、跟踪可空值的控制流缩窄 |
| `Forward.zig`、`ValueUses.zig`、`TypeQuery.zig` | 按实际存储顺序编号，沿控制流追踪可达写入，按读取顺序调度声明类型查询并保留循环诊断 |
| `lowering.zig`、`declarations.zig` | 模块依赖顺序、函数和结构体编号、按需解析签名和返回类型、发布函数体 |
| `modules.zig`、`blocks.zig`、`groups.zig` | 模块导入与导出、块展开、优先级组和 mixfix 目标检查 |
| `expressions.zig`、`statements.zig`、`control.zig` | 表达式、语句与控制流（`if`/`for`/`while`/`return`）检查与编译 |
| `calls.zig`、`function_values.zig`、`operators.zig`、`inference.zig` | 调用与参数绑定、运算符、用实参的静态类型推导内建函数结果 |
| `template_calls.zig`、`specialize.zig` | 模板参数可见性与实例化、`type(expr)` 查询、共用的函数体编译 |
| `evaluation.zig`、`template_defaults.zig`、`Pool.zig` | 常量求值、模板默认值适用性、在发布函数体时接管常量与实参表 |
| `typst.zig` | `typ[...]` 与 `typ.module[...]` 文本块及插值绑定编译 |

## 测试

对应单元测试位于 [../tests/compiler/](../tests/compiler/)，随 `tools` 与 `backend` 套件运行。
