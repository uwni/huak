# text

将 `libtypst` 排版产出的文字帧轮廓（字形路径、样式与嵌套变换）转换为独立 `drawing.DisplayList` 的桥接模块。

## 文件分工

- `outline.zig`：实现供 `drawing.outline` 与 `drawing.transparency` 调用的文字轮廓解析器，使文字能够无缝参与路径布尔、透明拍平与描边/裁剪计算。
