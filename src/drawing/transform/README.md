# drawing/transform

二维/三维仿射变换与非线性路径映射模块，对外通过 [root.zig](root.zig)（即 `drawing.transform`）暴露。

## 文件分工

| 文件 | 职责 |
| --- | --- |
| `root.zig` | 对外外观，导出 `Affine3`、`Bend`、`mapping` |
| `Affine3.zig` | 三维仿射矩阵运算（供空间投影与 3D 场景变换） |
| `Bend.zig` | 沿参考曲线弯曲路径的非线性映射 |
| `map.zig` | 通用可微平面映射的自适应采样与源参数区间保留 |
