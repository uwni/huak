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
集合负载的索引次数、元素表示、容量估计与对照结果见[集合执行说明](vm-collections.md)。
执行预算的逻辑步数、调用栈和分段取指对照见[预算与诊断](vm-budget.md)。
常量传播、局部变量转发、参数绑定及分配对照见[优化器与分发实验](vm-optimizer.md)。

## JSON Lines 字段

每个负载输出一行。首轮编译和执行只用于预热、核对结果和测分配。随后 7 轮使用普通分配器，用单调时钟取耗时。

- `compile_ns` 每轮记录 16 次优化编译的平均纳秒数，计入解析、检查、优化、寄存器分配与任务规划，释放程序在计时外。用该轮最后一份程序创建新的 Runtime 和 Machine。
- `execute_ns` 每轮记录一次 `Machine.execute` 的纳秒数，包括参数准备。宿主和 VM 的初始化、结果核对及销毁均在计时外。`compile_median_ns` 和 `execute_median_ns` 分别取这 7 个样本的中位数。
- `layout` 记录当前目标上各类型的字节大小和对齐。`code.globals` 和 `code.locals` 分别统计全局槽和各函数局部槽的总数，另列类型恰为 `int`、`number`、`boolean` 和 `any` 的数量。局部槽包含参数与编译器临时变量，每个函数只计一次。详见 [VM 数据流与布局测量](vm-dataflow.md)、[寄存器执行与帧开销](vm-registers.md)。
- `code` 汇总全部函数的静态指令条数、指令数组和源码位置表的有效字节数，分别列为 `static_instructions`、`bytecode_bytes` 和 `source_map_bytes`。`vm_steps` 为执行预算实际扣除的步数，包括切片等额外工作。
- `code.frame_slots` 是每个函数的帧长之和，含局部槽和复用后的临时槽。`max_frame_slots` 是最大的单帧长度，两者均不计递归深度。`local_loads` 统计可达的局部读取指令，其中 `coalesced_loads` 条只需检查初始化，后续指令可直接读取该局部槽。这些都是静态计数。
- `compile_memory` 和 `execute_memory` 分开用 [Counter](support/Counter.zig) 统计编译与整次执行的分配请求。执行包括 Runtime 和 Machine 的创建及销毁，借用编译好的程序。两者各自释放后存活字节必须归零。`allocations` 计成功分配次数，`allocated_bytes` 累计请求容量和扩容量，`peak_live_bytes` 计同时存活的请求容量峰值。`program_live_bytes` 为编译完成后程序持有的容量，含元数据和分配器余量。
- `process_peak_rss_bytes` 为当前进程至此的常驻内存高水位，包含动态库和先前运行的负载。读数为零时基准报错。比较单项 RSS 时分别用 `-- 名称` 启动独立进程。
