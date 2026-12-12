# DeskFuse 官网介绍片

画面使用 Three.js 三维场景、Canvas 绘制的海景壁纸和简化操作演示。三屏按 `web/public/assets/icon.png` 的相对位置排布，左上写代码、左下打牌、右侧同时看视频和写文档。全片 54 秒。重新渲染不需要录屏、访问剪贴板或运行客户端。音乐和操作音由 `score.py` 合成。

`native/` 下的三张 PNG 是从临时构建的 DeskFuse 原生窗口内容视图导出的局部。剪贴板使用示例笔记和原创海景图，远程应用使用预设的系统应用清单，麦克风使用演示电平与示例设备。其余操作由动画演示。替换这些素材时，应在渲染前隔离屏幕预览、应用列表和设备名称，避免直接使用日常桌面或真实剪贴板。

在仓库根目录执行以下命令。构建环境为 macOS、PingFang SC、Chrome、Node.js 20+、Python 3（NumPy）、FFmpeg（含 libx264）和 ffprobe。

```sh
npm ci --prefix scripts/film
node scripts/film/render.mjs 3.8 8.9 13 21.5 33 41 52
scripts/film/build.sh
```

- 指定秒数只输出对应 PNG 到 `artifacts/film/`。在 `film.js` 的 `draw(t)` 改镜头，`work` 和 `shelf` 改屏幕内容。
- 完整构建输出 `artifacts/film/DeskFuse-1080p60.mp4`，并更新 `web/public/assets/deskfuse-intro-v2.{mp4,jpg}`。已有 silent.mp4、score.wav 时可加 `--encode-only` 重新压制。
- 官网素材使用长期缓存。已上线后更换视频时同步递增脚本和 IntroFilm.vue 内的文件版本号。
- 在 web 依赖已安装的情况下，执行以下命令检查构建产物中的播放器。测试用 Chrome 隔离页面，不访问线上站点。

```sh
DESKFUSE_SKIP_FEED_FETCH=1 npm --prefix web run build
node scripts/film/test-player.mjs
```
