# language/types

Huak 语言的静态类型表示、运行时值句柄标签与紧凑列表存储，对外通过 [../types.zig](../types.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `builtin.zig` | 内建类型枚举（`color`、`gradient`、`pen`、`path`、`picture`、`object`、`vec2`、`vec3`、`text` 等） |
| `kind.zig` | 类型代数（标量、内建、名义记录与单层可选类型 `T?`）及子类型兼容判定 |
| `ListStorage.zig` | 运行时异构/定型列表的紧凑内存布局与扩容管理 |

## 测试

对应单元测试位于 [../tests/types/](../tests/types/)，随 `tools` 与 `backend` 套件运行。
