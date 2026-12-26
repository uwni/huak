# language/machine

无宿主依赖的 Huak 字节码虚拟机执行内核，对外通过 [../Machine.zig](../Machine.zig) 暴露。

## 依赖边界

- 通过 `Host.zig` 抽象宿主回调接口（与 `Runtime.zig` 解耦），因此纯字节码执行测试不依赖 `libtypst`，可供 `huak_tooling` 复用。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `Host.zig` | VM 到宿主运行时的 VTable 接口定义（内建调用、Typst 批量请求与错误处理） |
| `RegisterFile.zig` | 连续的 `Value` 帧、逐槽初始化标记和限于当前帧的读写窗口 |
| `interpreter.zig` | 按帧执行已分配寄存器的指令，维护指令预算、来源位置、任务边界与返回目的 |
| `operators.zig`、`aggregates.zig`、`lists.zig`、`iteration.zig` | 算术/比较运算、列表/字典/记录聚合操作与范围/集合迭代 |
| `function_calls.zig`、`builtin_calls.zig` | 用户函数、默认参数表达式、偏应用（`.with`）与内建函数调用分派 |
| `templates.zig` | 将程序常量和宿主返回的集合转为本次执行拥有的对象，保留别名和环 |
| `typst_requests.zig` | 捕获 Typst 绑定，组装并执行单次与批量排版请求 |
| `partition.zig` | 供一维符号分段使用的 VM 适配入口 |
| `validation.zig`、`failures.zig` | 运行时类型校验与带源位置的诊断错误构造 |

## 帧与重入

每次调用从同一寄存器区划出 `frame_len` 个槽，形参和其余局部变量占前缀。表达式写入临时槽，只有形参绑定和 `store_local` 能改写局部变量。每条指令按实际读取的槽检查初始化，按写入范围检查边界。局部直读指令仍在自己的源码位置检查初始化并计步。

调用帧只记录基址、恢复位置、调用点和返回目的。返回值直接写入调用方的目的槽。表达式默认值逐个执行，等待绑定的函数在默认值求完后才进入调用链。宿主回调与默认值都可能使底层数组扩容，跨调用只保留索引。

并行任务在独立 VM 中执行到末尾的 `store_global`，在该指令处计步并检查待赋值的实际类型。工作线程将检查后的值交给协调者，由协调者按源码顺序接管并写入全局变量。任务入口帧禁用批量排版，避免跨过提交边界。

## 测试

对应单元测试位于 [../tests/machine/](../tests/machine/)，随 `backend` 套件运行。
