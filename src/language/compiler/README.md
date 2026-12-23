# language/compiler

AST 到优化前字节码的编译前端：负责名称解析、类型推断与检查、运算符/mixfix 消解、模块导入连接与字节码发射，对外通过 [../compiler.zig](../compiler.zig) 暴露。

## 依赖边界

- 依赖 `ast`、`parser`、`module_graph`、`precedence`、`types`、`builtin`、`bytecode`、`optimizer` 与 `@import("drawing").units`。
- **不依赖 `Runtime` 或 `libtypst`**，可供 `huak_tooling` 独立运行静态检查。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `Compiler.zig`、`Context.zig`、`TypeEnv.zig`、`symbols.zig` | 编译器主体状态、作用域符号表与类型环境 |
| `modules.zig`、`blocks.zig`、`groups.zig` | 多模块编译、块作用域与导出/参数处理 |
| `expressions.zig`、`statements.zig`、`control.zig` | 表达式、语句与控制流（`if`/`for`/`while`/`return`）检查与编译 |
| `calls.zig`、`operators.zig`、`inference.zig`、`evaluation.zig`、`lowering.zig` | 函数/内建/命名参数调用解析、运算符与类型推断、编译期常量求值及指令降级 |
| `typst.zig` | `typ[...]` 与 `typ.module[...]` 文本块及插值绑定编译 |

## 测试

对应单元测试位于 [../tests/compiler/](../tests/compiler/)，随 `tools` 与 `backend` 套件运行。
