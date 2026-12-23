# drawing

独立 Zig 子模块（`@import("drawing")`），承载 Huak 的全部纯数学、几何、样式、代数、隐函数、路径、笔尖、区域布尔、透明拍平与三维投影核心。

## 依赖边界

- **允许依赖**：Zig 标准库、`workers`、`space_c`（OCCT 投影 C 头文件翻译）、`shared_library`。
- **编译期禁止**：禁止依赖 `language`、`render`、`libtypst`、`huak_std`、`csvzero`、`xml_parser`。
- **对外唯一入口**：[root.zig](root.zig)（即 `huak.core`）。外部模块不得通过相对路径直接导入本目录内部文件。

## 子模块分工

| 入口 / 目录 | 职责 |
| --- | --- |
| `geometry.zig`、`predicates.zig`、`units.zig`、`subdivision.zig` | 基础平面几何、稳健谓词、量纲单位与参数域细分原语 |
| [algebra/](algebra/README.md)（`algebra.zig`） | 精确有理数、双倍浮点、区间界、Bernstein 多项式与实根隔离 |
| [expr/](expr/README.md)（`expr.zig`） | 有量纲标量表达式图、点值/包络/梯度求值与区间条件求解 |
| [implicit/](implicit/README.md)（`implicit.zig`） | 二维隐函数等值线抽取、自适配四叉树与三次 Bézier 拟合认证 |
| [path/](path/README.md) | 路径存储（`Path`/`Segments`/`Source`）、圆弧/三次曲线求交、Hobby 曲线、裁剪与高度提升 |
| [pen/](pen/README.md) | 凸笔尖包络、笔迹扫掠、虚线、分段、带面（`Ribbon`）与路径渐变解析 |
| [region/](region/README.md) | 曲线区域布尔、偏移、描边轮廓与覆盖区域 |
| [style/](style/README.md)（`style.zig`） | 颜色空间、`Paint`/`Pen`/`Gradient`（含 `ColorPatches`/`ColorField`）、样式池与自适应线性化 |
| [transform/](transform/README.md) | 二维/三维仿射变换与非线性曲线弯曲映射 |
| [transparency/](transparency/README.md)（`transparency.zig`） | 透明图层与半透明渐变的无损/有界精度拍平 |
| [visibility/](visibility/README.md)（`Visibility.zig`） | 上包络与二维可见区域原生认证求解器（`weave`/`visible`） |
| [space/](space/README.md) | 三维模型、OCCT C++ 投影适配、线稿排布与表面光照着色 |
| `Scene.zig`、`DisplayList.zig`、`Storage.zig`、`outline.zig`、`solver.zig`、`patches.zig`、`color_patches.zig`、`conic.zig`、`field.zig`、`enclosure.zig` | 持久场景图、渲染命令表、几何/样式共享存储、线性约束求解器与通用补丁网格工具 |

## 测试

本模块的单元测试与测试辅助文件统一镜像存放在 `tests/` 目录下，通过根测试入口运行：

```sh
zig build test -p "$(mktemp -d)" -Dsuite=geometry
```
