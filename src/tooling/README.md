# tooling

独立 Zig 模块 `huak_tooling`（根为 [../tooling.zig](../tooling.zig)），为 CLI、代码格式化器（`huak-fmt`）、语言服务器（`huak-lsp`）和 VS Code 扩展提供无宿主编辑与包管理服务。

## 依赖边界

- **允许依赖**：`@import("drawing")`、`huak_std`、`csvzero`、`build_options` 以及 `../language/` 中不依赖 `Runtime` 的纯前端模块（词法、语法、模块图、编译器、优化器与无宿主 `Machine`）。
- **编译期禁止**：不依赖 `libtypst`、`Runtime`、`render`、`workers` 与 `space_c`；应用层负责 I/O 策略与进程入口。

## 子模块与核心文件

| 模块 / 文件 | 职责 |
| --- | --- |
| `Frontend.zig`、`SourceLoader.zig`、[source_loader/](source_loader/README.md) | 多文件前端编译入口、内存覆盖层（overlay）与 `huak.zon` 清单读取 |
| [definition/](definition/README.md)（`definition.zig`） | 光标定位、跳转定义、悬停提示（hover）与补全查询 |
| [format/](format/README.md)（`format.zig`） | 基于 AST/词法结构的源码格式化器 |
| [lsp/](lsp/README.md)（`lsp.zig`） | LSP 文档状态管理、导航请求与诊断发布 |
| [packages/](packages/README.md)（`packages.zig`） | 外部包拉取、校验哈希、归档解包与注册表条目管理 |
| `diagnostics.zig`、`inlay_hints.zig`、`semantic_tokens.zig`、`outputs.zig`、`position.zig`、`TextEdit.zig`、`editor_grammar.zig` | 诊断映射、内联提示、语义高亮、导出扫描、行列换算与 VS Code TextMate 语法生成 |

## 测试

单元测试统一镜像存放在 `tests/` 目录下，通过 `tools` 套件运行：

```sh
zig build test -p "$(mktemp -d)" -Dsuite=tools
```
