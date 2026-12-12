# DeskFuse 官网介绍片

全片 54 秒。Three.js 负责三屏和运镜，Canvas 逐帧绘制窗口、图标、壁纸和文字，NumPy 合成立体声音乐及操作音。渲染时两个独立的浏览器页面并行生成相邻帧，按帧号顺序送入 FFmpeg。无外部图片、录屏、聊天记录或音频素材，不需要运行 DeskFuse 或微信。

| 秒 | 画面和动作 |
| --- | --- |
| 0–14 | 按 DeskFuse 图标排布三屏，镜头跟随光标从左上写代码到左下打牌，再到右侧边看视频边写文档。 |
| 14–23 | 在 Mac 上复制海报，在 Windows 上粘贴，从剪贴板历史选回图片。 |
| 23–31 | 左侧放入暂存抽屉，右侧取出文件。 |
| 31–39 | 33.45 秒点开 Mac mini 上的微信，窗口在 MacBook 文档旁展开。35.4 秒点入输入框，37.05 秒发出模拟回复。头像、对话和海报均为虚构演示。 |
| 39–46 | 麦克风波形从 MacBook Pro 传到 Mac mini。 |
| 46–54 | 拉远到三屏连接全景，最后显示品牌与下载提示。 |

在仓库根目录执行以下命令。构建环境为 macOS、PingFang SC、Chrome、Node.js 20+、Python 3（NumPy）、FFmpeg（含 libx264）、ffprobe 和 cwebp。

```sh
npm ci --prefix scripts/film
node scripts/film/render.mjs 3.8 8.9 12.8 18.6 21.9 26.8 32.8 34.8 36.8 38.3 43 52
scripts/film/build.sh
```

- 指定秒数只输出对应 PNG 到 `artifacts/film/`。在 `film.js` 的 `draw(t)` 改镜头，`work` 和 `shelf` 改屏幕内容。
- 完整构建输出 `artifacts/film/DeskFuse-1080p60.mp4`，并更新 `web/public/assets/deskfuse-intro-v3.{mp4,jpg}`。已有 silent.mp4、score.wav 时可加 `--encode-only` 重新压制。构建结尾用 ffprobe 校验编码、时长、帧数、音轨和快速播放头。
- `scripts/film/preview.sh` 从无声母版生成 960×540 和 640×360 两档静音视频，以及首屏 WebP 封面。封面先加载，静音版进入视口后才播放。点击放大时才请求带音轨的 1080p 版。
- 官网素材使用长期缓存。已上线后更换视频时同步递增脚本、web/index.html 和 IntroFilm.vue 内的文件版本号。
- 在 web 依赖已安装的情况下，执行以下命令检查构建产物中的播放器。测试用 Chrome 隔离页面，不访问线上站点。

```sh
DESKFUSE_SKIP_FEED_FETCH=1 npm --prefix web run build
node scripts/film/test-player.mjs
```
