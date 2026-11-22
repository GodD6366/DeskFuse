# 稿件素材

壁纸只用于稿子背景，让玻璃材质有东西可以折射；不打包进 App，实际运行使用系统壁纸。

## wall-mac.png / wall-ios.png

- 生成方式：Atelier `images generate`，模型 `gpt-image-2.5-flare`，quality high。
- 处理：`sips -Z 1400` / `sips -Z 900` 下采样，只保留渲染需要的尺寸。
- 重新生成时保持三条：高调（亮）、低饱和粉彩、无文字无物体；否则玻璃上的墨色对比度会掉。

### 桌面（16:10）

版本页：https://tools.godd.site:6443/studio/885b1f2d-a315-4972-8295-bbb48f4f0234?generation=64ade76e-540e-4950-9337-ee508a8b9c5c

```
Abstract desktop wallpaper in the style of macOS Tahoe Liquid Glass: soft
translucent ribbons of light flowing diagonally, high-key pastel palette
(pale sky blue, lavender, warm peach, mint), gentle depth of field, glassy
refraction and light caustics, very subtle film grain, bright and airy so
dark text stays readable on top, no text, no logos, no objects, no UI,
16:10 landscape.
```

### iPhone（9:19.5）

版本页：https://tools.godd.site:6443/studio/20f6a680-6e40-4d5d-bb84-484ca6160a73?generation=0608d5d4-6aef-4f00-8ae3-01f6b8be2f83

```
Abstract iPhone wallpaper in the style of iOS 26 Liquid Glass: soft
translucent ribbons of light flowing vertically, high-key pastel palette
(pale sky blue, lavender, warm peach, mint), glassy refraction, gentle
bokeh, very subtle grain, bright and airy so dark text stays readable,
no text, no logos, no objects, no UI, 9:19.5 portrait.
```
