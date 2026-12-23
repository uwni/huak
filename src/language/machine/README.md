# language/machine

无宿主依赖的 Huak 字节码虚拟机执行内核，对外通过 [../Machine.zig](../Machine.zig) 暴露。

## 依赖边界

- 通过 `Host.zig` 抽象宿主回调接口（与 `Runtime.zig` 解耦），因此纯字节码执行测试不依赖 `libtypst`，可供 `huak_tooling` 复用。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `Host.zig` | VM 到宿主运行时的 VTable 接口定义（内建调用、Typst 批量请求与错误处理） |
| `interpreter.zig` | 字节码主分派循环与调用栈帧管理 |
| `operators.zig`、`aggregates.zig`、`lists.zig`、`iteration.zig` | 算术/比较运算、列表/字典/记录聚合操作与范围/集合迭代 |
| `function_calls.zig`、`builtin_calls.zig` | 用户函数、闭包、偏应用（`.with`）与内建函数调用分派 |
| `templates.zig`、`typst_requests.zig` | `typ[...]` 模板展开与排版批请求组装 |
| `partition.zig` | 供一维符号分段使用的 VM 适配入口 |
| `validation.zig`、`failures.zig` | 运行时类型校验与带源位置的诊断错误构造 |

## 测试

对应单元测试位于 [../tests/machine/](../tests/machine/)，随 `backend` 套件运行。
