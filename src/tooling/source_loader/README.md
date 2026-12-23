# tooling/source_loader

源码加载与项目清单解析部件，支撑 [../SourceLoader.zig](../SourceLoader.zig)。

## 文件分工

- `Manifest.zig`：解析并校验 `huak.zon` 包清单（包名、版本、依赖与入口配置），为编译器、LSP 与包管理器提供单一事实来源。

## 测试

对应单元测试位于 [../tests/source_loader/](../tests/source_loader/)，随 `tools` 套件运行。
