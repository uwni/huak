# language/precedence

自定义运算符优先级层级、结合性与 mixfix 词形模板的绑定解析，对外通过 [../precedence.zig](../precedence.zig) 暴露。

## 文件分工

- `../precedence.zig`：优先级偏序图构建、冲突检测与比较查询。
- `binding.zig`：mixfix 模板词素拆分、操作数槽位验证与绑定规则。

## 测试

对应单元测试位于 [../tests/precedence/](../tests/precedence/)，随 `tools` 与 `backend` 套件运行。
