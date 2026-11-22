# ui-v2 素材

## empty-devices.png

- 用途：设备页在没有已配对设备时的空状态插图（`06-empty.html`）。
- 生成方式：Atelier `images generate`，模型 `gpt-image-2.5-flare`，尺寸 1536×1024，quality high。
- 版本页：https://tools.godd.site:6443/studio/37a7d567-366f-4149-88e2-914ce46537e7?generation=490de672-4d85-4363-a280-50878b055e7f
- 提示词：

```
Minimal flat vector illustration for a macOS app empty state, 3:2 landscape.
Two laptops side by side, slight three-quarter top-down angle, thin 1.5px
graphite (#33353B) outlines, warm off-white background #F4F4F2. Left laptop
lid open with screen filled in signal orange (#F2582A) flat color; right
laptop screen warm white. Between them a short dashed hairline path in orange
with a small orange cursor arrow at its end, suggesting a pointer and
clipboard travelling between two computers. Very simple geometric shapes,
rounded corners, large negative space, no text, no letters, no UI chrome, no
gradients, no glow, one very soft contact shadow only. Calm, precise,
technical, Apple-like product illustration.
```

重新生成时保持「无文字、单一橙色、暖白背景」三条，否则会与 `app.css` 的浅色背景和品牌色不一致。
