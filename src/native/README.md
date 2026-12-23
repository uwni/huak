# native

桌面平台动态库运行时加载抽象（对应构建模块 `shared_library`）。

## 文件分工

- `SharedLibrary.zig`：统一封装 `dlopen` / `dlsym` / `dlclose` 与错误报告（WASI 目标下编译为无动态加载支持的安全桩），供 `src/typst/` 加载 `libtypst` 和 `src/drawing/space/` 加载 `libhuak_space` 复用。
- `dlfcn.h`：供 Zig `translate-c` 翻译的最小 POSIX 动态加载头文件包装。
