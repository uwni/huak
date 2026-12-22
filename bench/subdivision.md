# 参数细分和二维颜色函数

在 Huak 根目录用同一份 libtypst 构建。

```sh
zig build bench -p "$(mktemp -d)" -Doptimize=ReleaseFast \
  -Dlibtypst=libtypst/target/release/libtypst.dylib \
  -Dbench=subdivision -Dbench=colors -Dbench=color_function
```

## 既有负载

基线取自本次重构前的工作树，含 5b47df4 之上的未提交改动。用相同的 [subdivision.zig](subdivision.zig) 分别测两份源码。Zig 0.17.1、macOS arm64、ReleaseFast，串行运行 12 对，每对交换先后顺序。每轮在进程内取七批的中位数。下表给出各版中位数和配对变化的中位数，时间单位为 ns，内存单位为字节。

| 负载 | 输出数 | 原耗时 | 现耗时 | 配对变化 | 分配次数 | 累计申请 | 同时存活峰值 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| lines | 64 | 6025 | 3844 | −35.93% | 1 | 43456 | 43456 |
| lines_split | 682 | 111432 | 83419 | −25.31% | 1 | 366464 | 366464 |
| compose | 64 | 8557 | 8576 | −0.27% | 4 | 39616 | 39616 |
| compose_split | 384 | 197463 | 197115 | −0.02% | 4 | 197824 | 197824 |
| triangles | 128 | 42530 | 42240 | −1.07% | 20 | 86600 | 62056 |
| triangles_split | 256 | 164503 | 140661 | −14.53% | 33 | 46788 | 30364 |

每对的输出数量、完整输出哈希和三列堆统计相同。两版进程最终 RSS 高水位的中位数均为 3891200 字节。堆统计不含栈。两个方向都要试切时，单次比较在栈上保留 25 个样本和一个位图。9×5 和 5×9 两个采样格共享 5×5 交集，非退化时总采样次数由 100 降至 65。每个子矩形仍用自己的三角平面估计误差。根和单向试切不使用这份缓存。

同样对照 [colors.zig](colors.zig) 的十组负载，配对耗时变化在 −0.71% 至 +1.24% 之间。一维非线性色标复合生成 28 个停点，耗时 120192 → 119485 ns，累计分配 3440 字节，存活峰值 2720 字节，两版相同。1024 张色标各采样 2049 点，共 9924 个停点，观察到的最大误差均为 0.001951322951。

## 查询复测

保留追加二维负载前的查询驱动，避免改变查询批次和源程序。31 对独立串行复测中，逐批输出哈希、工作量、未决数量、分配次数、累计申请、存活峰值均相同。函数大小仍为一维 120 B、二维 208 B。另在相同构建路径下依次替换源码重新编译，两个可执行文件的机器码段分别与各自第一次构建一致。

| 每批 256 次查询 | 原 ns | 现 ns | 配对变化 | 原 RSS B | 现 RSS B |
| --- | ---: | ---: | ---: | ---: | ---: |
| query_flat | 73302 | 73465 | +0.34% | 7127040 | 7127040 |
| query_grid | 83524 | 83041 | −0.07% | 7192576 | 7192576 |
| query_diagonal | 28527 | 29104 | +2.16% | 7258112 | 7225344 |
| query_palette | 895125 | 893396 | −0.21% | 7356416 | 7323648 |
| query_points | 11326 | 11276 | −0.05% | 7405568 | 7372800 |
| query_cover_grid | 113472 | 113420 | +0.57% | 7454720 | 7438336 |
| query_cover_diagonal | 229420 | 229468 | +0.23% | 7487488 | 7471104 |

单路径对角线负载的 256 个盒都返回 `Subdivide`。原先 12 对中耗时增加 1.97%，同路径重编译后另测 21 对增加 1.64%（后者有并发编译）。检查两版 `otool -tv` 输出，该批处理函数的指令数相同，差异是 18 条地址加法和两条调用的目标偏移。该结果无法单独确定耗时增加的原因。新增二维线性化不会由这条查询路径调用。

### 归因与结构性修正

逐符号核对 `reference` 与 `post` 全部 2592 个文本符号，对角线查询完整调用链（`batch`、`Blocks.run`、`Pass.compare`、`Pass.visit`、`Polynomial.combine`、`Program.sameFormula`、`Comparison.matches`、`Query.deinit`、`Wyhash.final`）的地址与指令全部一致；整个二进制仅有 7 个未进入查询路径的 1D 线性化与补丁细分函数尺寸改变，合计使尾部的 `_compiler_rt.memcpy.memcpyFast` 地址前移 12 字节（`0x10038d2fc → 0x10038d2f0`）。在未调用的 `ColorFunction(1).linearize` 中插入三条 `nop` 将 `memcpyFast` 移至 `0x10038d3a8` 后，15 对受控复测显示多个二维查询随之波动 −3.17% 至 +6.23%。

进一步反汇编发现，该路径之所以对 `memcpyFast` 地址极度敏感，是因为 `Pass(2, Bound(2)).compare` 每次比较调用约 10 次 `memcpyFast`：`Net(2, 6)`（392 B）默认 `@splat(0)` 清零全部 49 个系数，且 `visit`、`operand`、`compareModels`、`Polynomial.combine` 与 `Bound` 算子均按值复制 416–440 B 结构体。

按通用数据导向设计重构 [bernstein_net.zig](../src/drawing/algebra/bernstein_net.zig)、[bernstein.zig](../src/drawing/algebra/bernstein.zig)、[memo.zig](../src/drawing/expr/memo.zig)、[scalar_bound.zig](../src/drawing/expr/scalar_bound.zig) 与 [evaluation.zig](../src/drawing/expr/evaluation.zig)：`Net` 不再默认清零非活跃系数，按维度与次数仅复制活跃项；`Polynomial.combine` 与 `Bound` 算子改为按只读指针借用操作数；`Pass` 对包络路径增加 `ensure` 就地写入缓存并让 `compare` 直接借用缓存指针。改动后 `Pass(2, Bound(2)).compare` 中不再出现任何 `memcpyFast` 调用。

保持原查询驱动与 `reference`（重构前）和 `post`（9a97204）分别做 31 对串行交替复测，全部输出哈希、工作量、未决数与堆分配统计逐项一致；同时以 `9a97204` 为基线复测完整 `color_function`（21 对）及 `scalar`、`conditions`、`color_graph`、`colors`、`algebra`（各 15 对）。

| 负载（同驱动 31 对） | `reference` ns | `post` ns | 现 ns | 相对 `reference` | 相对 `post` |
| --- | ---: | ---: | ---: | ---: | ---: |
| query_flat | 72211 | 72506 | 64156 | −11.14% | −11.42% |
| query_grid | 85083 | 84777 | 61989 | −27.14% | −26.95% |
| query_diagonal | 28211 | 28666 | 11902 | −57.83% | −58.47% |
| query_palette | 883604 | 882000 | 849979 | −3.81% | −3.54% |
| query_points | 11134 | 11156 | 11105 | −0.25% | −0.70% |
| query_cover_grid | 113593 | 113635 | 89527 | −21.12% | −21.12% |
| query_cover_diagonal | 222857 | 234548 | 186941 | −16.11% | −20.04% |

相对 `9a97204` 的其余各组主要变化：新增二维线性化 `field_plane` −13.68%（767 ns）、`field_strips` −18.04%（9.60 µs）、`field_surface` −23.17%（77.2 µs）、`field_seam` −17.75%（4.31 ms）；`scalar` 的 `box1` −28.57%、`box1_deep` −18.68%、`box2` −23.15%；`conditions` 的 `compare_box1` −27.66%、`compare_box2` −44.92%；`color_graph` 的 `graph_single` −2.16%、`graph_crossing` −12.47%、`graph_mixed` −1.40%；`colors` 的 `quadratic` −11.55%、`composed` −6.63%、`oscillating` −7.33%。`algebra` 组中 `join1_2` −8.33%、`join2_512` −0.04%、`tensor` +1.02%，仅 `bernstein` 短负载由 98 ns 增至 104 ns（+6.12%，因调用端改传 `&offset` 后 Zig 为 `error!Polynomial(1, 12)` 生成了一段额外栈搬运）。

验收通过 ReleaseFast 四组 1621/1621（`backend` 1443、`language_native` 87、`standard_library` 69、`drawing` 22）、针对性 Debug 155/155、`hygiene` 7/7、`zig build lint` 与 `git diff --check`。

## 二维线性化

[color_function.zig](color_function.zig) 的 `field_*` 负载在绑定后计时，包含查询状态、产物分配、散列和释放。单位正方形上各通道绝对误差容限为 0.005，禁止估计。平面、单轴二次式、双轴二次式和对角折痕分别测试直接接受、单轴二分、四分、跨分支细分。这里是新增能力，没有旧版耗时。

下表列出七次独立运行的中位数。RSS 是截至该行的进程高水位，包含此前的查询负载和动态库。

| 负载 | 块数 | 耗时 ns | 分配次数 | 累计申请 B | 存活峰值 B | RSS B |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| field_plane | 1 | 920 | 1 | 320 | 320 | 7585792 |
| field_strips | 8 | 12222 | 2 | 2520 | 2520 | 7651328 |
| field_surface | 64 | 101204 | 3 | 13608 | 13608 | 7782400 |
| field_seam | 1132 | 5313625 | 6 | 203332 | 203332 | 8339456 |

[端到端测试](../src/language/symbolic/field_test.zig)验证各块位于定义域内、内部互不重叠、面积和覆盖全域，并在每块的 9×9 点阵上核对报告的最大误差。误差证明来自每个可达分支相对同一双线性插值的包络。点采样可以否定候选，不能证明全域误差。相邻块可独立满足误差界，共边的插值未必逐位相同。

## 二维分支边界、约束证明与分段场（第三阶段）

按高内聚、单向依赖原则分三层实现二维连续折痕与不连续分支边界处理：

1. **约束感知盒证明（第一层）**：[constrained.zig](../src/drawing/algebra/constrained.zig) 实现 Bernstein Projected Polyhedron 盒收缩与 1D 凸极小极大 Lagrangian 标量证书，结合 [evaluation.zig](../src/drawing/expr/evaluation.zig) 的 IEEE 754 减法/除法单调性与 [box_guards.zig](../src/language/symbolic/box_guards.zig) 的按需延迟物化守卫，消除跨折痕的 4 倍保守放大并支持受约束通道合法性（如 `if x < y then rgb(y - x, 0, 0)`、块合并、平方根与非线性守卫）。7.4 KB 的 `Materialized` 缓冲区仅在罕见的受约束重试/超差冷路径 `noinline` 帧上分配，避免膨胀热路径结构体。
2. **可复用二维隐式边界提取器（第二层）**：独立置于 `drawing` 层（零 `language` 依赖，供未来隐函数绘图直接复用），包含前向区间梯度 AD [gradient.zig](../src/drawing/expr/gradient.zig)、精确仿射分类与半平面裁切 [affine.zig](../src/drawing/implicit/affine.zig)、Lin–Yap `Cxy` + 2:1 平衡四叉树 [contour.zig](../src/drawing/implicit/contour.zig)、带控制多边形凸包 Hausdorff 误差认证的 Schneider 三次 Bézier 拟合 [fit.zig](../src/drawing/implicit/fit.zig) 以及共享反向控制点的水密闭环组装 [assemble.zig](../src/drawing/implicit/assemble.zig)。
3. **谓词驱动区域分解与统一分段场（第三层）**：[Field.zig](../src/drawing/style/linearize/Field.zig) 与 [region_fill.zig](../src/drawing/style/linearize/region_fill.zig) 采用连续平铺 `patches` + 可选裁剪 `regions`（`solid` 零补丁或 `PatchSlice` 索引）统一布局，平滑场零裁剪开销；[field_regions.zig](../src/language/symbolic/field_regions.zig)、[leaf_query.zig](../src/language/symbolic/leaf_query.zig) 与 [thin_zero.zig](../src/language/symbolic/thin_zero.zig) 按全局谓词缓存 + `region.combine` 精确组合多分支区域（含 `and`/`or`/`not` 块参数追溯、区域外极点子盒跳过、严格 `<` vs 非严格 `<=` 边界归属、零测度异色线 `error.UnrepresentablePoint` 显式拒绝、正测度零平台与奇点 `error.UncertifiedBoundary` 契约）。

保持未修改的 [color_function.zig](color_function.zig) 驱动，与 `9a97204` 基线做 15 对串行交替复测（ReleaseFast，macOS arm64，Zig 0.17.1）：

| 负载（同驱动 15 对） | `9a97204` ns | 现 ns | 配对变化 | 输出/内存说明 |
| --- | ---: | ---: | ---: | --- |
| query_solid | 3746 | 3761 | +0.40% | 哈希/分配一致 |
| query_endpoint | 3983 | 3956 | −0.65% | 哈希/分配一致 |
| query_table | 75985 | 75984 | −0.06% | 哈希/分配一致 |
| query_flat | 73204 | 68194 | −6.80% | 哈希/分配一致 |
| query_grid | 82475 | 65131 | −21.16% | 哈希/分配一致 |
| query_diagonal | 28791 | 12208 | −57.50% | 哈希/分配一致 |
| query_palette | 881271 | 840583 | −4.55% | 哈希/分配一致 |
| query_points | 11777 | 12199 | +3.67% | 哈希/分配一致（微幅波动） |
| query_cover_grid | 111184 | 95756 | −13.93% | 哈希一致；复用关系表 +276 B |
| query_cover_diagonal | 206656 | 201392 | −2.44% | 哈希一致；复用关系表 +276 B |
| field_plane | 885 | 843 | −4.71% | 1 块，320 B，0 区域 |
| field_strips | 11843 | 9937 | −16.10% | 8 块，2520 B，0 区域 |
| field_surface | 101690 | 80267 | −21.09% | 64 块，13608 B，0 区域 |
| field_seam | 5172146 | 19458 | −99.62% | 1132 块 / 203332 B → 仅第一层 190 块 / 45352 B → 完整三层 2 块 / 15468 B（0 误差，0 边界误差） |

最终验收通过 ReleaseFast 五组 1649/1649（`backend` 1464、`language_native` 87、`standard_library` 69、`drawing` 22、`hygiene` 7）、`zig build lint`（0 警告）与 `git diff --check`，新增综合测试覆盖 [constrained_test.zig](../src/drawing/algebra/constrained_test.zig)、[gradient_test.zig](../src/drawing/expr/gradient_test.zig)、[implicit/test.zig](../src/drawing/implicit/test.zig)、[field_test.zig](../src/language/symbolic/field_test.zig) 与 [field_regions_test.zig](../src/language/symbolic/field_regions_test.zig)（含全路径 OOM 零泄漏检查）。
