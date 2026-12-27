# 寄存器 VM 验收

对照版本为栈式 VM `9b36257` 和寄存器 VM `61fa4df`。两者用各自工作树的 [VM 基准](vm.md)编译相同源文件。历史布局和中间实验见[数据流调查](vm-dataflow.md)。这里按执行入口、可观察行为和最终负载核对。

## 一段循环的三种计数

运行 `huak disassemble bench/vm/pi.huak`。在 `61fa4df`，[这个脚本](vm/pi.huak)编译成 31 条指令，帧长 9 个槽。局部槽 `r0` 与 `r1` 保存 `i` 与 `x`，`r2..r4` 保存游标、终点和步长。4 个临时槽由表达式复用。

| 指令地址 | 执行效果 |
| --- | --- |
| 6、7 | 检查范围，非空时将当前值绑定到 `r0` |
| 12、13 | 先将除法结果写入 `r5`，再赋给 `r1`。第二条仍可因预算耗尽而停下 |
| 17、18、19 | 在两个源码位置分别检查 `r1` 已初始化，乘法直接读两次 `r1`，写 `r8` |
| 24 | 推进游标。成功时写入下一项并回到 7，结束时转入 25 丢弃退出值 |

一次正常循环经过 7 到 24 共 18 个 PC。允许合并分派时，12 与 13、24 与下一轮的 7 各共用一次分派。除推进外的 17 条指令各付一步，成功推进付 12 步，最后一次付 5 步。入口 14 步，退出 6 步。默认输入的预算为 `14 + 199999 × 29 + 22 + 6 = 5800013`，与旧版一致。[迭代边](vm-registers.md#iteration-and-branches)和[分段取指](vm-budget.md)分别说明额外计步和耗尽时的定位。

## 执行与验证入口

[编译流水线](../src/language/README.md)只发布一份字节码，每条指令 16 字节。执行时没有栈式解释器或切换后端的开关。关闭优化的编译也经过寄存器分配。`unallocated` 仅供编译期间使用，`dead` 保留不可达指令及其位置，执行器拒绝两者。符号分析和任务证明按逻辑求值顺序维护自己的中间值，依赖编译器生成的指令序列。手写或改写寄存器程序应清空 `task_regions`，执行器不会重做跨函数的副作用证明。

| 边界 | 可复核的用例 |
| --- | --- |
| 指令与布局 | [指令](../src/language/tests/instruction.zig)遍历每个操作码，核对未分配状态、输入、写入和更新范围。[分配器](../src/language/tests/registers.zig)检查大于 16 位的槽号、循环汇合、跨写入快照、活跃前缀、无效控制流和分配失败 |
| 初始化、参数与全局变量 | [参数](../src/language/tests/machine/parameters.zig)检查 `prepareParameters`、`execute`、按名字读取和并发共享 Program。[预算用例](../src/language/tests/machine/budget.zig)按编号读取已提交的值。[失败路径](../src/language/tests/machine/failures.zig)覆盖创建、销毁及诊断分配失败 |
| 运算与集合 | [数值模式](../src/language/tests/machine/scalars.zig)、[迭代](../src/language/tests/machine/ranges.zig)、[相等比较](../src/language/tests/machine/equality.zig)、[集合](../src/language/tests/machine/collections.zig)检查标签、量纲、溢出、引用和容量提示。[字面量追加](../src/language/tests/machine/literal_append.zig)还从预置帧调用 `run` |
| 函数与回调 | [调用移交](../src/language/tests/machine/transfer.zig)、[重入](../src/language/tests/machine/registers.zig)和[回调](../src/language/tests/machine/callbacks.zig)检查 `invokeFunction`、`Callback.init`、`withFunction`、`invoke`，覆盖跨扩容借用、默认值、递归与外部值校验 |
| 计步与错误 | [预算](../src/language/tests/machine/budget.zig)和[合并分派](../src/language/tests/machine/fusion.zig)检查剩余步数、额外扣费、首个未付步骤、调用点及已写入的值。[文字批次](../src/language/tests/machine/text_batch.zig)覆盖跨模块来源、普通失败前缀和原生致命失败 |
| 构图任务 | [规划](../src/language/tasks/plan.zig)覆盖分析预算的最后一单位。[worker 测试](../tests/workers/)检查 `inherit`、`executeTask`、末端赋值、诊断复制、分配失败、宿主替换、预算回退和提交顺序 |
| 其它消费者 | [优化流水线](../src/language/tests/optimizer/pipeline.zig)、[分段](../tests/standard_library/partition.zig)、[颜色](../src/language/tests/color/)、[默认输出别名](../src/tooling/outputs.zig)和 [CLI 反汇编](../tests/cli/optimization.zig)分别检查传播、逻辑操作数、控制流和最终代码 |

在仓库根目录用独立前缀构建。全套桌面测试包含后端、原生运行时、标准库、CLI、格式化器和语言服务器。VS Code 打包测试与 Playground 测试需单独指定。

```sh
prefix=$(mktemp -d)
zig build test examples install lint -p "$prefix" --summary all
zig build test -p "$prefix" -Dsuite=vscode
zig build playground test -p "$prefix" -Dsuite=playground -Dtarget=wasm32-wasi
"$prefix/bin/huak" disassemble bench/vm/pi.huak
```

在 `packages/arrows`、`packages/circuit`、`packages/nodegraph`、`packages/plot` 目录分别运行 `zig run -OReleaseSafe tests/acceptance.zig -- HUAK LIBTYPST`，两个参数换成同一构建的 CLI 和动态库绝对路径。画笔包从仓库根目录运行 `huak run packages/brushes/tests/seal_knife.huak`。各包驱动所需的外部渲染和文件检查工具见对应源码。

## 优化阶段的局部退化

单独比较寄存器版本 `4158b0e` 与 `d940464`。12 轮双基线复测中，`pi`、`mat` 各有 10 轮慢于两个对照，耗时变化中位数分别为 +1.22% 和 +0.75%，两份相同基线的差异中位数分别为 0.28% 和 0.30%。`fib` 和 `record` 分别为 +1.01% 和 +0.21%，慢于两个对照的轮数为 7 和 4。合并局部赋值的检查进入标量路径，但实验未分离出单一原因。矩阵程序编译峰值从 257,094 增至 258,050 字节。优化时语法分析与程序各自分配的内存仍同时存活。详见[优化器对照](vm-optimizer.md#whole-pass)及[编译内存](vm-optimizer.md#compile-time-work-and-ownership)。
