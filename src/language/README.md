# language

Huak 绘图脚本语言的完整前端、优化器、虚拟机、并行构图调度与运行时桥接层。

## 依赖边界

- **允许依赖**：`@import("drawing")`、`huak_std`、`csvzero`、`workers`、`libtypst`、`space_c`、`build_options`、`../render/`、`../animation/`、`../text/`、`../diagnostics.zig`。
- **前端隔离**：词法、语法、模块图、类型检查、编译器、优化器与纯字节码 VM 不依赖 `Runtime` 与 `libtypst`，供 `huak_tooling` 独立复用。
- **对外入口**：[root.zig](root.zig)（即 `huak.language`）。

## 管线与子模块

```text
源码 ─▶ Lexer / parser ─▶ module_graph / precedence ─▶ compiler (types) ─▶ optimizer ─▶ bytecode
                                                                                          │
                       ┌──────────────────────────────────────────────────────────────────┤
                       ▼                                                                  ▼
                Machine (machine/) ◀──▶ Runtime (runtime/ + builtin/ + tasks/)     symbolic/ ─▶ color/
```

| 子模块 / 入口 | 职责 |
| --- | --- |
| `Lexer.zig`、`ast.zig`、[parser/](parser/README.md) | 词法与语法解析（含 `typ[...]` 块与声明头扫描） |
| [module_graph/](module_graph/README.md)、[precedence/](precedence/README.md)、[types/](types/README.md) | 模块导入图、自定义运算符/mixfix 优先级与语言类型系统 |
| [builtin/](builtin/README.md)（`builtin.zig`） | 按命名空间声明的内建函数静态签名表 |
| [compiler/](compiler/README.md)（`compiler.zig`）、[optimizer/](optimizer/README.md)（`optimizer.zig`） | 名称与类型检查、字节码降级及常量折叠/传播/死分支消除 |
| [Instruction.zig](Instruction.zig)、[registers.zig](registers.zig)、[specialization.zig](specialization.zig)、`bytecode.zig` | 指令效果、控制流与寄存器分配、数值操作数表示、程序与源码位置表 |
| [numeric.zig](numeric.zig) | 常量折叠和 VM 共用的整数算术、精确比较及量纲运算入口 |
| `Machine.zig`、[machine/](machine/README.md) | 寄存器式字节码 VM、调用帧、执行预算与运行时诊断 |
| `Runtime.zig`、`OutputBatch.zig`、[runtime/](runtime/README.md)、[tasks/](tasks/README.md) | 宿主资源登记表、内建函数执行实现、副作用分析与并行构图任务调度 |
| [symbolic/](symbolic/README.md) | 通用前向符号解释器、基本块控制流 DAG 与条件谓词分析 |
| [color/](color/README.md) | 颜色函数（1D/2D `ColorFunction`）、颜色表达式图、跨分支包络 `BoxCover` 与二维区域分解 |

## 测试

本模块的单元测试统一镜像存放在 `tests/` 目录下（前端测试由 `tooling` 与 `backend` 运行，运行时与符号/颜色测试由 `backend` 运行）：

```sh
zig build test -p "$(mktemp -d)" -Dsuite=backend -Dsuite=language_native
```
