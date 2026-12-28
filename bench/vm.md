# Huak 编译器与虚拟机基准

在仓库根目录运行。第一条基准命令在同一进程内测量全部负载。第二条只测矩阵乘法，可单独读取该进程的 RSS 峰值。已有的 libtypst 可通过 `-Dlibtypst=路径` 复用。

```sh
prefix=$(mktemp -d)
zig build bench -Dbench=vm -Doptimize=ReleaseFast -p "$prefix" > "$prefix/vm.jsonl"
zig build bench -Dbench=vm -Doptimize=ReleaseFast -p "$prefix" -- mat
```

[驱动](vm.zig)把[输入文件](vm/)编入可执行文件。每个程序用默认的 `n` 运行，将结果写进全局变量 `result`。程序不打印、排版或导出图形。运行时使用串行宿主，`math` 和 `str` 沿用正式的内建函数。

| 名称 | 输入与核验 |
| --- | --- |
| `pi` | 200000 个中点求积 |
| `fib`、`rec` | 循环计算 2200 次 F₉₀，递归计算一次 F₃₀ |
| `poly`、`call` | 相同的 200000 点三次多项式累加，分别内联和调用函数 |
| `trig` | 200000 点正弦与余弦乘积之和 |
| `mandel` | 144 × 144 像素，最多迭代 100 次，逐点核对逃逸次数及总和 |
| `mat` | 64 × 64 矩阵，按行存储，三重循环。用整数等差数列和平方和独立核对每个元素及总和 |
| `string` | 100000 次十进制格式化、UTF-8 拼接和码点计数，核对末条标签和总长度 |
| `list` | 列表推导构造 100000 个整数，经别名逐项写回，隔项切片求和 |
| `dict` | 插入 20000 个字符串键，取键快照，按键更新并读回求和 |
| `record` | 构造 50000 个带位置和具名字段的结构体，经别名改写字段，再读原对象 |
| `units` | 100000 次角度比、长度和面积运算，核对总长度的量纲和毫米数 |

[参考结果](vm/cases.zig)在计时前和每次执行后核对。数值按类型和值精确比较。浮点数取固定输入和运算顺序下的舍入结果，跨平台数学库差异也可能触发失败。预热与各轮的字节码大小和 VM 步数在同一构建内必须一致。跨版本比较时应先核对 `source_sha256`、`n`、`result`、Zig 版本、构建选项和目标架构，按负载交替运行两个版本，保留各自的原始数据。

完整对照、适用范围及复验入口见[寄存器 VM 验收](vm-acceptance.md)。
第一轮生成代码的类型、复制和消费者见[寄存器操作数审查](vm-operands.md)。下一轮的编码、位置与验收例子见[直接寻址设计](vm-addressing.md)。
集合负载的索引次数、元素表示、容量估计与对照结果见[集合执行说明](vm-collections.md)。
执行预算的逻辑步数、调用栈和分段取指对照见[预算与诊断](vm-budget.md)。
常量传播、局部变量转发、参数绑定及分配对照见[优化器与分发实验](vm-optimizer.md)。

## JSON Lines 字段

每个负载输出一行。首轮编译和执行只用于预热、核对结果和测分配。随后 7 轮使用普通分配器，用单调时钟取耗时。

- `compile_ns` 每轮记录 16 次优化编译的平均纳秒数，计入解析、检查、优化、寄存器分配与任务规划，释放程序在计时外。用该轮最后一份程序创建新的 Runtime 和 Machine。
- `execute_ns` 每轮记录一次 `Machine.execute` 的纳秒数，包括参数准备。宿主和 VM 的初始化、结果核对及销毁均在计时外。`compile_median_ns` 和 `execute_median_ns` 分别取这 7 个样本的中位数。
- `layout` 记录当前目标上各类型的字节大小和对齐。`code.globals` 和 `code.locals` 分别统计全局槽和各函数局部槽的总数，另列类型恰为 `int`、`number`、`boolean` 和 `any` 的数量。局部槽包含参数与编译器临时变量，每个函数只计一次。详见 [VM 数据流与布局测量](vm-dataflow.md)、[寄存器执行与帧开销](vm-registers.md)。
- `code` 汇总全部函数的静态指令条数、指令数组与量纲计划的合计字节数、源码位置及其索引的合计字节数，分别列为 `static_instructions`、`bytecode_bytes` 和 `source_map_bytes`。`vm_steps` 为执行预算实际扣除的步数，包括切片等额外工作。
- `code.frame_slots` 是每个函数的帧长之和，含局部槽和复用后的临时槽。`max_frame_slots` 是最大的单帧长度，两者均不计递归深度。`local_loads` 只统计可达的独立 `load_local` 指令，不含其他指令直接寻址的局部读。其中 `coalesced_loads` 条只需检查初始化，后续指令可直接读取该局部槽。这些都是静态计数。
- `compile_memory` 和 `execute_memory` 分开用 [Counter](support/Counter.zig) 统计编译与整次执行的分配请求。执行包括 Runtime 和 Machine 的创建及销毁，借用编译好的程序。两者各自释放后存活字节必须归零。`allocations` 计成功分配次数，`allocated_bytes` 累计请求容量和扩容量，`peak_live_bytes` 计同时存活的请求容量峰值。`program_live_bytes` 为编译完成后程序持有的容量，含绑定声明等元数据和分配器余量。
- `process_peak_rss_bytes` 为当前进程至此的常驻内存高水位，包含动态库和先前运行的负载。读数为零时基准报错。比较单项 RSS 时分别用 `-- 名称` 启动独立进程。

## 动态指令与分派

[独立基准](vm_dispatch.zig)使用同一组输入、优化编译和结果核验，各执行一次。只有该基准和它的测试在编译时打开探针。计时、分配量和 RSS 仍用上面的 `vm` 入口测量。

```sh
prefix=$(mktemp -d)
zig build test -Dsuite=vm_dispatch -p "$prefix"
zig build bench -Dbench=vm_dispatch -Doptimize=ReleaseFast -p "$prefix" > "$prefix/dispatch.jsonl"
zig build bench -Dbench=vm_dispatch -Doptimize=ReleaseFast -p "$prefix" -- --check > "$prefix/check.jsonl"
```

每行的 `total` 和 `functions[].pcs[].work` 分别列出整次执行和各 PC 的计数。每个 PC 还列出操作码、模式、操作数和源码字节区间。

- `dispatches` 统计进入[主取指循环](../src/language/machine/interpreter.zig)的次数。
- `instructions` 统计实际执行的字节码指令。共用分派的后继只有在匹配并付费后才计入。一次分派可以执行两条指令，失效的合并提示不影响计数。
- `absorbed` 统计由内联计划或数值归约代替执行的逻辑 PC 次数，不重复计为实际取指。
- `vm_steps` 统计逻辑预算。相邻两次探针事件前的累计步数之差归给前一个 PC，最后一个 PC 结算到执行结束。迭代边的额外扣费不增加指令数。

测量范围限于现有串行工作负载。基准拒绝启用任务调度的宿主和含批量排版路径的程序。13 项都从脚本 PC 0 开始，逐条核对同函数内的[合法后继](../src/language/Instruction.zig)和合并提示。直接调用必须进入目标函数 PC 0，返回时逐层核对调用方和恢复地址，包括递归。脚本在所有调用返回后执行 `halt` 才算完整。测试还会截断预算并检查最后付费的事件，这种失败前缀不能作为完整样本。

没有额外扣费的 PC 须恰付 `address.steps()` 步，包含直接读写。特化相等比较再付一步，通用相等比较至少再付一步，切片的下限为指令本身的步数。迭代指令另按 `Instruction.Iteration` 和实际出边核对扣费。入口测试付 8 步，推进后继续循环付 12 步，推进后退出付 5 步。若漏掉整轮及其中的调用，即使下一个 PC 仍是合法后继，多出的步数也会触发错误。

[循环统计](vm/Loop.zig)在五项单函数输入中用源码起点及字节码控制流查找回边，按实际事件核对轮数。一次正常迭代从回边目的 PC 算到回边指令，包含最后一次范围推进。提前退出单独统计。全程不按平均值折算。

普通模式和 `--check` 都逐轮检查 `pi`、`poly` 和 `mat` 的最内层范围循环。推进后跳回循环头的轮次必须有 `absorbed` 事件且没有实际执行指令。推进后退出的末轮必须有实际执行指令且没有 `absorbed` 事件。前两项各有 199999 次回跳和一次退出，矩阵的 4096 个内积各有 63 次回跳和一次退出。两种事件混在同一轮或走错出边均无法通过检查。该要求针对这三项固定输入，通用解释器仍允许[归约失败时逐条执行](vm-layout.md)。

下表是 `f1ca3b0` 的执行逻辑在 macOS arm64、Zig 0.17.1 ReleaseFast 下的测量。PC 区间含两端，实际跳过的 PC 不计。五项均未达到原目标。

| 负载 | PC | 正常迭代数 | 每轮主分派 | 每轮执行指令 | 每轮逻辑步 | 目标区间 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| pi | 7–24 | 200000 | 16 | 18 | 22–29 | 8–12 |
| fib | 17–26 | 198000 | 8 | 10 | 14–21 | 4–6 |
| poly | 7–28 | 200000 | 20 | 22 | 26–33 | 9–13 |
| mat | 103–120 | 262144 | 17 | 18 | 22–29 | 9–14 |
| mandel | 44–81 | 434478 | 30 | 37 | 37 | 14–20 |

`mandel` 正常路径跳过 PC 62。另有 17170 次经 PC 62 逃逸，每次 15 次分派、19 条指令。3566 次在 PC 47 达到上限，每次 3 次分派、4 条指令。退出次数由逐像素核验后的结果独立检查。

`loop.normal`、`loop.escaped` 和 `loop.capped` 分别列出轮数与四项计数的最小值、最大值。正常轮的主分派和执行指令分别按最大值标记为 `above`、`within` 或 `below`。低于下限也通过。加上 `--check` 时，任一项超过上限会在写完全部结果后报 `InstructionTargetExceeded`。缺失回边、漏记 PC、轮数或结果不符在两种模式下都报错。
