# language/parser

Huak 源码的递归下降与运算符优先级解析器，将词法流构造成 `ast.zig` 抽象语法树，对外通过 [../Parser.zig](../Parser.zig) 暴露。

## 依赖边界

- 依赖 `Lexer`、`ast`、`precedence` 与 `@import("drawing").units`；Typst 块边界扫描通过回调接口注入，不硬编码 `libtypst`。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `HeaderScanner.zig` | 轻量预扫描文件顶层 `import`、`export`、`precedence` 与 `mixfix` 声明头 |
| `declarations.zig`、`imports.zig` | 顶层声明（`fn`、`expand_block`、`param`、`record`、`precedence`）与导入语法 |
| `statements.zig`、`expressions.zig` | 语句块（`if`/`for`/`while`/`drawing`）与基本表达式解析 |
| `operators.zig`、`calls.zig` | 优先级攀爬、自定义 mixfix 运算符、位置/命名参数调用 |
| `typst.zig` | `typ[...]`、`typ.module[...]` 与 `typ.show` 嵌入语法解析 |

## 测试

对应单元测试位于 [../tests/parser/](../tests/parser/)，随 `tools` 与 `backend` 套件运行。
