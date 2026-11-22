# 稿件素材

壁纸只用于稿子背景，让玻璃材质有东西可以折射；不打包进 App，实际运行使用系统壁纸。

## wall-mac.png

- 生成方式：Atelier `images generate`，模型 `gpt-image-2.5-flare`，quality high。
- 处理：`sips -Z 1400` 下采样，只保留渲染需要的尺寸。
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

## screen-a / screen-b / screen-c.png

键鼠共享页「屏幕排布」里三块屏幕各自的桌面壁纸，用作真实壁纸而不是纯色块。`sips -Z 900` 下采样。

| 文件 | 用在 | 版本页 |
| --- | --- | --- |
| `screen-b.png` | `godd-MBP-108 · 1512 × 982 pt` | https://tools.godd.site:6443/studio/fc7195c6-f478-4df6-8f55-5973034b5ad7?generation=21fe4d98-a8b8-480c-9b37-72f48cf9b71c |
| `screen-a.png` | `Studio Display · 2560 × 1440 pt` | https://tools.godd.site:6443/studio/ece6f6da-943d-4b6c-a74c-b518c7d153f5?generation=6f536d17-6597-430b-accf-b68540306221 |
| `screen-c.png` | `Mac mini · 1920 × 1080 pt · 对端` | https://tools.godd.site:6443/studio/ff13da7e-5e40-4d04-aa7b-a5a65a62e61d?generation=d416b42d-2dcc-4fc5-8425-34a139e660f5 |

### 横向笔记本（screen-b）

```
Abstract desktop wallpaper in the style of macOS Tahoe: flowing translucent
ribbons folding like soft fabric, warm graphite with sand and pale gold, soft
studio lighting from upper left, smooth 3D render, high-key highlights, no
text, no logos, no UI, 16:10 landscape.
```

### 外接显示器（screen-a）

```
Photorealistic desktop wallpaper in the style of macOS Big Sur: rocky granite
shoreline on a calm alpine lake at sunset, snow-dusted mountains on the
horizon, pink and orange sky with soft clouds, one lone pine tree on a rock at
the right, still water with mirror reflections, tranquil and natural, no text,
no logos, no UI, 16:10 landscape.
```

### 对端屏幕（screen-c）

```
Abstract desktop wallpaper in the style of macOS Tahoe: layered translucent
waves in deep teal, sea green and pale mint, soft light caustics passing
through glass, calm and deep, very subtle grain, no text, no logos, no UI,
16:10 landscape.
```

三张必须彼此可区分：同一张壁纸重复出现会让「这是三块不同的屏幕」这条信息失效。
