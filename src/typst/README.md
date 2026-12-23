# typst

面向通用 Rust 动态库 `libtypst` 的 Zig 绑定层与生命周期包装（对应构建模块 `typst_binding` 与 `libtypst`）。

## 依赖边界

- **允许依赖**：`typst_c`（由 `libtypst/include/libtypst.h` 自动翻译的 C ABI 声明）与 `shared_library`（动态库加载）。
- **设计约束**：保持与 Huak 领域概念解耦，只做 ABI 版本握手、错误码/诊断转换、对象句柄 RAII 管理与批量原生数据提交。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `binding.zig` | `typst_binding` 模块入口：C 符号表解析、ABI 版本校验与函数指针加载 |
| `library.zig` | `libtypst` 模块入口：动态库句柄管理、能力查询（`supports`）与通用调用包装 |
| `Engine.zig` | 排版引擎上下文（字体、虚拟文件系统与缓存复用） |
| `Module.zig` | Typst 源码模块编译与符号读取 |
| `layout.zig` | 排版结果帧（`FrameRef`）、尺寸度量与轮廓抽取调用 |
| `syntax.zig` | Typst 语法块边界扫描绑定 |
| `diagnostic.zig`、`types.zig` | 诊断消息解码与通用 C/Zig 值类型封装 |
