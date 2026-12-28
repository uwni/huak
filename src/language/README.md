# language

Huak 绘图脚本语言的完整前端、优化器、虚拟机、并行构图调度与运行时桥接层。

## 依赖边界

- **允许依赖**：`@import("drawing")`、`huak_std`、`csvzero`、`workers`、`libtypst`、`space_c`、`build_options`、`../render/`、`../animation/`、`../text/`、`../diagnostics.zig`。
- **前端隔离**：词法、语法、模块图、类型检查、编译器、优化器与纯字节码 VM 不依赖 `Runtime` 与 `libtypst`，供 `huak_tooling` 独立复用。
- **对外入口**：[root.zig](root.zig)（即 `huak.language`）。

## 管线与子模块

```text
parseModules → lowerGraph → [optimizer] → [effects]
                                             ↓
每个函数   Layout.init → [planner.add] → layout.publish
                                             ↓
Program ← [planner.finish] ←─────────────────┘
  ├→ Machine ↔ Host
  └→ symbolic → 分段与颜色分析
```

方括号内的步骤按需运行。静态检查在 `lowerGraph` 后结束。编译可执行程序时，优化器和分配器共用 [Instruction](Instruction.zig) 格式。`Layout.init` 按 `arity` 和控制流后继检查各路径在汇合处的待用值数。关闭优化也要分配寄存器，每个函数的定长帧由固定的局部槽和可复用的临时槽组成。

任务规划器在逻辑指令上划分区间，借用的基本块起点和待用值数只在处理该函数时有效。`layout.publish` 合并可直接寻址的读写，重定位跳转。`Function.locations` 按逻辑事件保留源码位置，`extra_pcs` 为每个附加事件记录所属的物理 PC。`planner.finish` 用同一索引将已证明的任务区间转换为物理指令区间。`Program` 只保留已分配的代码，执行器无需选择字节码版本。

[操作定义](opcodes.zig)同时给出布局和[类型约束](TypeContract.zig)。`Op.info()` 供分派和控制流分析使用，`Op.contract()` 列出各逻辑输入和输出由固定类型、声明、实参或动态操作决定的规则。复合指令通过 `Instruction.event` 按求值顺序访问各步，数值输入的表示与写回时的转换各有自己的模式。调用签名取自函数描述符和内建注册表，量纲与数值规则仍由 [numeric.zig](numeric.zig) 处理。

`Machine` 从指令中读取实际寄存器编号，用同一套执行循环处理入口、用户函数、宿主回调和构图任务。符号分析只接受编译器产生的指令序列，按逻辑操作重建表达式。详见[执行内核](machine/README.md)与[验收记录](../../bench/vm-acceptance.md)。

| 子模块 / 入口 | 职责 |
| --- | --- |
| `Lexer.zig`、`ast.zig`、[parser/](parser/README.md) | 词法与语法解析（含 `typ[...]` 块与声明头扫描） |
| [module_graph/](module_graph/README.md)、[precedence/](precedence/README.md)、[types/](types/README.md) | 模块导入图、自定义运算符/mixfix 优先级与语言类型系统 |
| [builtin/](builtin/README.md)（`builtin.zig`） | 按命名空间声明的内建函数静态签名表 |
| [compiler/](compiler/README.md)（`compiler.zig`）、[optimizer/](optimizer/README.md)（`optimizer.zig`） | 名称与类型检查、字节码降级及常量折叠/传播/死分支消除 |
| [opcodes.zig](opcodes.zig)、[Instruction.zig](Instruction.zig)、[Function.zig](Function.zig)、`bytecode.zig` | 操作数与类型约束、效果和控制流、寄存器读写窗口、程序与逻辑位置表 |
| [registers.zig](registers.zig)、[specialization.zig](specialization.zig) | 寄存器分配与数值操作数表示 |
| [numeric.zig](numeric.zig) | 常量折叠和 VM 共用的整数算术、精确比较及量纲运算入口 |
| `Machine.zig`、[machine/](machine/README.md) | 寄存器式字节码 VM、调用帧、执行预算与运行时诊断 |
| `Runtime.zig`、`OutputBatch.zig`、[runtime/](runtime/README.md)、[tasks/](tasks/README.md) | 宿主资源登记表、内建函数执行实现、副作用分析与并行构图任务调度 |
| [symbolic/](symbolic/README.md) | 通用前向符号解释器、基本块控制流 DAG 与条件谓词分析 |
| [color/](color/README.md) | 颜色函数（1D/2D `ColorFunction`）、颜色表达式图、跨分支包络 `BoxCover` 与二维区域分解 |

## 测试

单元测试见 [tests/](tests/) 和各模块的 Zig 测试块。工具、原生运行时与并行任务另有集成测试。

```sh
zig build test -p "$(mktemp -d)" -Dsuite=backend -Dsuite=tools -Dsuite=language_native -Dsuite=workers -Dsuite=vm_dispatch
```
