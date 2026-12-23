# tooling/packages

Huak 外部包管理逻辑（支撑 `huak add` / `huak fetch` 与依赖解析），对外通过 [../packages.zig](../packages.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `RegistryEntry.zig`、`urls.zig`、`paths.zig` | 包注册表条目解析、版本 URL 规范化与本地缓存目录定位 |
| `archive.zig`、`hash.zig` | 归档解包与内容哈希锁定校验 |
| `operations.zig` | 拉取、校验并更新 `huak.zon` 依赖清单的高层操作 |

## 测试

对应单元测试位于 [../tests/packages.zig](../tests/packages.zig)，随 `tools` 套件运行。
