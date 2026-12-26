# DeskFuse 鼠标示意图

四张 SVG 由 DeskFuse 为按键设置页绘制。控件编号和位置使用
[MouseButtonLayout.swift](../../DeskFuseAppSupport/MouseButtonLayout.swift)
中的坐标，G502 画布比例为 1000 × 750，MX 系列为 1000 × 859。
MX Master 4 与 MX Master 3 共享示意图。图形不含厂商照片、徽标或商标图案。
设备名称仅用于说明兼容性，商标归各自权利人所有。

在 macOS 上运行 `./scripts/render-device-assets.sh`，将各视图渲染到
`DeskFuseApp/Resources/Mice/`。不要在源码目录另存一份 PNG。
同一脚本还会将项目绘制的 [电脑图标](../windows-pc.svg) 输出到两个客户端。

旧提交曾使用厂商产品照片。项目许可不覆盖那些照片，发布请使用当前源文件和构建产物。
