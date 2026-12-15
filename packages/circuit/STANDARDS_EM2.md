# 同轴、天线、波导调谐、发生器与扩展 RF 网络 IEC 核对表

本表延续 [STANDARDS.md](STANDARDS.md) 与 [STANDARDS_EM.md](STANDARDS_EM.md)，记录 **IEC 60617:2020-12 DS** 中第二批 97 项带点阵网格的电磁/射频条目（全库共 194 项支持 `standard: "iec"`）。`tests/acceptance.zig` 会合并三份核对表校验全部条目与注记页码。

这些构造函数在 `schematic` 与 `ansi` 模式下复用同一 `M` 网格几何，线端与转角按各样式规则处理。未落在整数 `M` 格点的内部细节标为“*近似*”，仅按快照位图像素比例取值，不等同于 IEC 原始 CAD 实体。另注：S01281 p.1053（单边带解调器）在 2020-12 快照 PDF 中缺失符号图形，故未纳入 `iec` 预设。

## 同轴传输、铁氧体与延迟线（`transmission.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `coaxial_pair` | S00011 p.14、A00011 p.1621 | 轴线 (±6, 0)，外导体圆半径 1，底切线宽 2。 |
| `coaxial_terminals` | S00012 p.15、A00011 p.1621 | 主线 (−6..6, 0)，左半切线至 (0, −1) 折至 (6, −2)，端圆半径 0.22（*近似*）。 |
| `coaxial_screened` | S00013 p.16 | 同 S00011，外加半径 2 的六段 30° 屏蔽虚弧（*近似*）。 |
| `coaxial_connector` | S00042 p.45、A00010 p.1620 | 总跨 ±7，左右同轴环中心 (±4, 0)；插座半圆半径 0.5，插头实心块 1×0.44（*近似*）。 |
| `coaxial_choke` | S00591 p.528 | 总跨 ±6，两同轴环中心 (±4, 0)，上下 4 匝绕组弦长 1，顶磁芯线 x = ±2、y = 1。 |
| `ferrite_bead` | S00592 p.529 | 轴线 (±3, 0)，U 形铁氧体套宽 2、高 1.05（底端 y = −0.55，*近似*）。 |
| `delay_line_magnetostrictive` | S00604 p.534 | 延迟杠 x = ±4、y = 1.5；三组 2 匝绕组中心 x = −3/0/3，配长 2 双向箭（*近似*）。 |
| `delay_line_detached` | S00605 p.535 | 三行分立延迟杠（宽 8，间隔 6），配旋转 2 匝绕组与双向箭；默认标 `50 μs`、`100 μs`（可由 `first_delay`/`second_delay` 覆写）。 |
| `delay_line_coaxial` | S00606 p.536 | 轴线 (±6, 0)，两环中心 (±4, 0) 内侧单边切线，上方延迟杠 y = 2。 |
| `delay_line_solid` | S00607 p.537 | 延迟杠 x = ±4、y = 1，上方 2×1 剖面块（*近似*）；下配两组 1×3 压电换能器及极板引线。 |
| `delay_line_tapped` | S00609 p.539 | 8×6 框，端口 `in`(−5, 0)、`out0/1`(5, ±2)；内含磁致伸缩单元，默认标 `50 μs`、`100 μs`（可由 `first_delay`/`second_delay` 覆写）。 |
| `delay_line_coaxial_block` | S00610 p.540 | 4×4 框配 1M 引线，内含延迟杠 y = 1 与小同轴环（半径 0.36，*近似*）。 |
| `delay_line_mercury` | S00611 p.541 | 4×4 框配 1M 引线，上延迟杠、中 `Hg`、下 2×0.8 压电换能器（*近似*）。 |
| `delay_line_artificial` | S00612 p.542 | 4×4 框配 1M 引线，上延迟杠、下工字形人工线记号（高 1.65，*近似*）。 |

## 天线限定符与通用天线（`antenna.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `polarization_plane`、`polarization_circular` | S01094 p.892、S01095 p.893 | 水平箭长 3（箭首 0.75）；圆极化加中心 (−0.4, 0)、半径 0.35 圆（*近似*）。 |
| `radiation_azimuth`、`radiation_azimuth_variable` | S01096 p.894、S01097 p.895 | 水平线长 3；可变型加斜贯箭头（*近似*）。 |
| `radiation_elevation`、`radiation_elevation_variable` | S01098 p.896、S01099 p.897 | 45° 斜线 (−1, −1)→(1, 1)；可变型加竖向贯箭（长 2.8，*近似*）。 |
| `radiation_azimuth_elevation`、`direction_finder_mark` | S01100 p.898、S01101 p.899 | 方位加 45° 仰角折线；测向叉线宽 3、高 1。 |
| `antenna` | S01102 p.900 | 竖杆高 4，端口 (0, −2)，顶 V 形两翼 (±1, 2)→(0, 0)。 |
| `antenna_circular`、`antenna_azimuth_variable`、`antenna_azimuth_horizontal`、`antenna_elevation_variable`、`direction_finding_antenna` | S01103 p.901、S01104 p.902、S01105 p.903、S01106 p.904、S01107 p.905 | S01102 组合相应极化/方向/测向限定符（箭长与偏移按位图*近似*）。 |
| `directional_antenna` | S01108 p.906 | S01102 加水平瓣线、直线相切圆弧拼接的水滴形方向瓣（圆心距 0.95、半径 0.36）、竖箭与斜体 `H`（*近似*）。 |
| `radar_antenna` | S01109 p.907、S00098 p.96 | S01102 加方位与 45° 仰角线，复用同一水滴形方向瓣，仰角线末端加旋转 −45° 的 S00098 往复振荡波（复用 `filter_wave`，*近似*）；默认按 ISO 80000 排版 `(1 s⁻¹ 0° ... 57° ... 0°)` 与 `4 min⁻¹`（快照原图缺窄空格，可由 `elevation`/`azimuth` 覆写）。 |
| `turnstile_antenna` | S01110 p.908 | S01102 配右侧默认 `TURNSTILE` 标识（快照同时印法文 `TOURNIQET` 与英文，本库保留英文，可由 `label` 覆写）。 |

## 专用天线（`antenna_types.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `loop_antenna` | S01111 p.909 | 菱形框高 5、宽 6，双引出端 (±1, −3.5)。 |
| `rhombic_antenna` | S01112 p.910 | 菱形宽 10、高 5，左馈端 (−5, ±0.5)，右端接 1×2 终端电阻。 |
| `ferrite_antenna` | S01114 p.911、A00237 p.1836 | S01102 下加宽 4 磁棒与 4 匝绕组（弦长 0.5，端口 (±1, −3.5)，*近似*）。 |
| `dipole`、`folded_dipole` | S01115 p.912、S01116 p.913 | 翼展宽 7，馈口间隙 1（端口 (±0.5, −0.5) / (±0.5, −1)）；折合型框高 1。 |
| `folded_dipole_balun` | S01119 p.914 | 顶折合振子宽 6、高 1，下接 S01418 巴伦（半径 0.5，*近似*）与竖向同轴馈线（圆半径 1，右切线）。 |
| `slot_antenna` | S01120 p.915 | 顶 5×1 缝隙阵框含 4 条竖缝（长 0.5，*近似*），竖馈线带 1.5×0.8 矩形波导记号。 |
| `horn_antenna`、`cheese_antenna` | S01121 p.916、S01122 p.917 | 喇叭张角宽 2、高 2；奶酪反射器加 1×1.7 波导框（*近似*）与 4×2 抛物槽反射面。 |
| `parabolic_antenna`、`horn_reflector_antenna` | S01123 p.918、S01124 p.919 | 抛物面高 8（三次 Bézier，*近似*）配矩形波导；喇叭反射器配半径 0.5 圆波导与 Bézier 反射面（*近似*）。 |

## 波导不连续性、调谐器、过渡段与谐振腔（`waveguide_parts.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `discontinuity`、`terminal_discontinuity` | S01156 p.941、S01166 p.951 | 顶点 (0, 3)、(±3, −2) 的三角形框，端口 (±4, 0)（单口型仅留左侧 `A`）。 |
| `matching_device`、`slide_screw_tuner`、`eh_tuner`、`multi_stub_tuner` | S01157 p.942、S01158 p.943、S01159 p.944、S01160 p.945 | S01156 加 45° 调节箭；滑螺型顶加 y = 4 双向箭；E-H 型标 `E`/`H`；多枝节型箭尾加短斜杠（`iec` 锁定 3 根，*近似*）。 |
| `shunt_discontinuity`、`series_discontinuity` | S01161 p.946、A00223 p.1824、S01162 p.947、A00224 p.1825 | S01156 框内分别标斜体 `Y`、`Z`。 |
| `capacitive_discontinuity`、`series_resonant_discontinuity`、`parallel_resonant_discontinuity` | S01163 p.948、S01164 p.949、S01165 p.950 | S01156 框内分别置并联电容、串联 LC（3 匝绕组与电容）及并联 LC（*近似*）。 |
| `waveguide_transition`、`circular_rectangular_transition`、`taper_transition` | S01169 p.952、S01170 p.953、S01171 p.954 | 通用过渡 T 形宽 4、高 4；圆—矩过渡跨 ±6.5，含半径 1 圆与 1×2 矩形；渐变型顶加斜线 (−1.5, 3)→(2.5, 4)。 |
| `cavity_resonator` | S01172 p.955 | 半径 2 的 290° 开口圆弧，两端实心点半径 0.35（*近似*）。 |
| `gas_discharge_filter` | S01173 p.956 | 快照以 2× 粗位图存储；4×6 双腔框，上腔 4×4 带通三波，下腔 4×2 气体放电电极（左圆下延 1M 至端口 `ctrl`，右加粗环，*近似*）。 |
| `mode_filter` | S01174 p.957 | 4×4 框配 1M 引线，内含 M 形模抑制折线（*近似*）与默认 `*`（可由 `label` 覆写）。 |

## 波导耦合器与馈源（`waveguide_couplers.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `coupler` | S01203 p.986 | 竖线段长 6，端口 (0, ±3)。 |
| `cavity_coupler` | S01204 p.987 | 开口朝左的 S01172 谐振腔（圆心 (−2, 0)），右接馈线 (−1..5, 0)。 |
| `waveguide_feed_coupler` | S01205 p.988 | 水平波导 (±6.5, −1) 含两处 1×2 矩形记号，竖馈线 (0.5, −3..3)。 |
| `aperture_coupler`、`junction_aperture_coupler`、`e_plane_aperture_coupler` | S01206 p.989、S01207 p.990、S01208 p.991 | 耦合窗圆半径 1；结耦合器加主线 (±6, −4) 与上支线 (0, −2..4)；E 面型加 (±6, 0) 轴线与 `E`。 |
| `loop_coupler`、`probe_coupler`、`sliding_probe` | S01209 p.992、S01210 p.993、S01211 p.994 | 环耦合器竖杆高 4 接半径 1 半圆与端圆（半径 0.35，*近似*）；探针竖杆长 6 带端圆；滑动探针配 (±6, −3.5) 传输线与双向箭。 |

## 信号发生器与频率/脉冲变换器（`rf_sources.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `signal_generator`、`sine_generator`、`sawtooth_generator`、`pulse_generator`、`variable_sine_generator` | S01225 p.1008、A00013 p.1623、S01226 p.1009、S01227 p.1010、S01228 p.1011、S01229 p.1012 | 4×4 框配 2M 输出引线 `out`(4, 0)（S01226/S01229 快照为 2× 位图）；内含 `G` 与波形记号（*近似*），S01226/S01227 默认 `500 Hz`（可由 `frequency` 覆写），S01229 加斜调箭与 `f`。 |
| `frequency_converter`、`frequency_multiplier`、`frequency_divider` | S01232 p.1013、A00143 p.1747、S01233 p.1014、A00142 p.1746、S01234 p.1015、A00140 p.1744 | 4×4 对角分格框配 2M 引线 (±4, 0)；默认标 `f₁`/`f₂`、`f`/`nf`、`f` 与 `f/n`（均由 Typst 数学公式排版，可由 `from`/`to` 覆写）。 |
| `pulse_inverter`、`code_converter`、`clock_code_converter`、`pulse_regenerator` | S01235 p.1016、S01236 p.1017、S01237 p.1018、S01238 p.1019 | 同上 4×4 对角框；正/负脉冲、时钟表盘、钟形输入脉冲按位图*近似*，S01236 默认 `2⁵`/`2⁷`（`from`/`to` 可覆写），S01237 默认 `2⁵`（`code` 可覆写）。 |

## 扩展 RF 网络、限幅器与调制器（`rf_networks.huak`）

| 构造函数 | 条目与页码 | 网格约束（单位 M）与位图近似 |
| --- | --- | --- |
| `pre_emphasis`、`de_emphasis`、`compressor`、`expander` | S01251 p.1029、S01252 p.1030、S01253 p.1031、S01254 p.1032 | 4×4 框配 1M 引线，底边加开口流向箭（*近似*）；内含 Bézier 预加重/去加重曲线或压缩/扩展斜线（*近似*）。 |
| `artificial_line` | S01255 p.1033 | 4×4 框配 1M 引线，内含高 2 工字形人工线记号（横端宽 0.84，*近似*）。 |
| `distortion_corrector`、`attenuation_equalizer`、`phase_equalizer`、`delay_equalizer` | S01257 p.1035、S01258 p.1036、S01259 p.1037、A00244 p.1843、S01260 p.1038 | 4×4 框配 1M 引线，内含斜/陡阶跃波形（*近似*），后三者分别标 `A`、`φ`、`Δt`。 |
| `amplitude_limiter`、`chopper` | S01261 p.1039、S01263 p.1041 | 4×4 框配 1M 引线；无失真限幅折线与二极管加方波斩波记号按位图*近似*。 |
| `clipper`、`preset_base_limiter`、`positive_peak_clipper`、`negative_peak_clipper` | S01267 p.1045、S01269 p.1047、S01270 p.1048、S01271 p.1049 | 4×4 框配 1M 引线，内含各类削波/预置基限特性折线（*近似*）。 |
| `dsb_modulator` | S01279 p.1051 | 2× 粗位图；8×4 调制框配 1M 输入与 4M 输出引线，内含 2+3 正弦波及底边流向箭，输出线上方标载波与外陡双边带谱（*近似*）。 |
| `pcm_modulator` | S01280 p.1052 | 2× 粗位图；上 8×4 调制框与下 4×4 脉冲发生器通过 2M 竖线相连（整体纵向居中于 y = ±5，输入/输出在 y = 3），输出线上方标脉冲与默认 `2⁷`（可由 `code` 覆写，*近似*）。 |
