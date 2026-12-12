// 在仓库根目录运行。依赖 playwright-core、Chrome、FFmpeg、Python 3 和 NumPy。
// 预览用 node scripts/sunset/render.cjs preview，输出成片则省略 preview。
const { chromium } = require('playwright-core')
const fs = require('node:fs')
const { execFileSync } = require('node:child_process')
const root = 'artifacts/sunset'
fs.mkdirSync(root, {recursive: true})
const preview = process.argv[2] === 'preview'
const frames = preview ? [1.36,4.98,9.17,14.55,16.56,17.5,18.85,19.35,27.9,31.5,36.65,41.43,46.72,53.4,58.5] : null
const logo = fs.readFileSync('DeskFuseApp/Resources/DeskFuse-icon-1024.png').toString('base64')
async function render() {
  const browser = await chromium.launch({channel:'chrome', args:['--disable-accelerated-2d-canvas']})
  try {
    let next = 0
    await Promise.all(Array.from({length:4}, async () => {
      const page = await browser.newPage()
      await page.addScriptTag({path: __dirname + '/film.js'})
      await page.evaluate(src => window.init(src), 'data:image/png;base64,'+logo)
      while (next < (frames?.length ?? 1800)) {
        const i = next++
        const t = preview ? frames[i] : i / 30
        const uri = await page.evaluate(([t, png]) => window.draw(t, png),[t,preview])
        fs.writeFileSync(root+'/'+(preview?'key'+String(i).padStart(2,'0')+'.png':String(i).padStart(4,'0')+'.jpg'),Buffer.from(uri.split(',')[1],'base64'))
        if (i%300===0) console.log(i)
      }
    }))
  } finally { await browser.close() }
  if (preview) return
  execFileSync('python3',[__dirname+'/score.py',root+'/mix.wav'],{stdio:'inherit'})
  execFileSync('ffmpeg', ['-hide_banner','-loglevel','error','-y','-framerate','30','-i',root+'/%04d.jpg','-i',root+'/mix.wav',
    '-vf','scale=in_range=full:out_range=tv:out_color_matrix=bt709,format=yuv420p','-color_primaries','bt709','-colorspace','bt709','-color_trc','bt709',
    '-c:v','libx264','-crf','16','-preset','fast','-c:a','aac','-b:a','256k','-movflags','+faststart',root+'/DeskFuse.mp4'], {stdio:'inherit'})
  for (let i=0;i<1800;i++) fs.unlinkSync(root+'/'+String(i).padStart(4,'0')+'.jpg')
}
render().catch(e=>{console.error(e);process.exitCode=1})
