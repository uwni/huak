# drawing/implicit

可复用的二维隐函数等值线抽取与区域边界认证器，对外通过 [../implicit.zig](../implicit.zig)（即 `drawing.implicit`）暴露。

## 依赖边界

- 依赖 `geometry`、`path`、`region`、`algebra`、`expr`（区间自动微分 `expr.gradient`）与 `subdivision`。
- 零 `language` 依赖，可直接服务于二维颜色场分支边界与后续隐函数绘图。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `../implicit.zig` | 公开入口与参数/返回契约（`Options`、`Partition`、`negative`/`positive`/`zero` 闭合水密区域） |
| `affine.zig` | 仿射半平面精确切割快路径（零几何边界误差） |
| `contour.zig` | Lin–Yap `Cxy` 梯度单调性判定、2:1 平衡四叉树细分、二进台阶内部复检与奇点检测（无 `allow_estimates` 时返回 `error.UncertifiedBoundary`） |
| `emit.zig` | 四叉树叶子边界求根加密与共享有向折线段发射 |
| `fit.zig` | Schneider 三次 Bézier 拟合与控制多边形凸包 Hausdorff 误差认证 |
| `assemble.zig` | 正/负/正测度零区域的闭合多轮廓与孔洞水密装配（共享严格反向三次曲线） |

## 测试

对应单元测试位于 [../tests/implicit.zig](../tests/implicit.zig)，随 `geometry` 套件运行。
