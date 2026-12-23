# tooling/format

Huak 源码格式化器（由 `huak-fmt` 与 `huak-lsp` 共享），对外通过 [../format.zig](../format.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `structure.zig` | 词法与块结构规范化、注释与空行归属分析 |
| `Indentation.zig` | 块头（`fn`/`if`/`for`/`while`/`drawing`/`precedence`）缩进规则（同源供给编辑器语法生成） |
| `render.zig` | 按统一排版规则输出规范化源码文本 |

## 测试

对应单元测试位于 [../tests/format/](../tests/format/)，随 `tools` 套件运行。
