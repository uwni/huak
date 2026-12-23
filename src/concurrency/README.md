# concurrency

独立 Zig 模块 `workers`（入口为 [Workers.zig](Workers.zig)），提供基于标准 I/O 后端的有界并行任务调度器。

## 职责与契约

- 管理固定上限的工作线程预算，支持串行回退（`.serial`）、均匀索引分块（`chunkCount` / `chunkRange`）与受限并发执行。
- 零外部依赖（仅依赖 Zig 标准库），被 `drawing`、`language` 和 `render` 共同复用（用于补丁合成、SVG 网格栅格化、并行排版与构图任务）。

## 测试

调度与并发单元测试位于 `tests/scheduling.zig`，可独立运行：

```sh
zig build test -p "$(mktemp -d)" -Dsuite=concurrency
```
