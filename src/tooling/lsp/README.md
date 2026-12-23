# tooling/lsp

Language Server Protocol 核心协议状态与处理逻辑（由 `apps/language-server` 承载传输层），对外通过 [../lsp.zig](../lsp.zig) 暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `documents.zig` | 已打开文档的内存副本（overlay）与增量同步管理 |
| `navigation.zig` | 跳转定义、悬停、补全、语义高亮与内联提示请求处理 |
| `presentation.zig`、`publish.zig` | 诊断/提示的 LSP 结构化编码与发布载荷生成 |
