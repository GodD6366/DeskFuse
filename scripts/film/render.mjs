import { chromium } from 'playwright-core'
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdir, writeFile } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'

process.chdir(fileURLToPath(new URL('.', import.meta.url)))
const out = '../../artifacts/film'
await mkdir(out, { recursive: true })
const browser = await chromium.launch({ channel: 'chrome', args: ['--enable-gpu'] })
try {
  const times = process.argv.slice(2).map(Number)
  async function createStage() {
    const page = await browser.newPage()
    page.on('pageerror', console.error)
    page.on('console', (m) => console.log(m.text()))
    const files = {
      'film.js': 'film.js',
      'three.js': 'node_modules/three/build/three.module.js',
      'three.core.js': 'node_modules/three/build/three.core.js',
    }
    await page.route('**/*', (route) => {
      const name = new URL(route.request().url()).pathname.slice(1)
      if (!name)
        return route.fulfill({ contentType: 'text/html', body: '<!doctype html><meta charset=utf-8>' })
      return Object.hasOwn(files, name) ? route.fulfill({ path: files[name] }) : route.abort()
    })
    await page.goto('https://film.local/')
    await page.evaluate(async () => {
      window.draw = (await import('/film.js')).draw
    })
    return page
  }
  const page = await createStage()
  if (times.length) {
    for (const t of times) {
      const data = await page.evaluate((t) => draw(t).toDataURL('image/png'), t)
      await writeFile(out + '/shot-' + t + '.png', Buffer.from(data.split(',')[1], 'base64'))
    }
  } else {
    const enc = spawn(
      'ffmpeg',
      [
        '-v',
        'warning',
        '-y',
        '-f',
        'image2pipe',
        '-framerate',
        '60',
        '-vcodec',
        'mjpeg',
        '-i',
        '-',
        '-vf',
        'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p',
        '-colorspace',
        'bt709',
        '-color_primaries',
        'bt709',
        '-color_trc',
        'bt709',
        '-c:v',
        'libx264',
        '-preset',
        'veryfast',
        '-crf',
        '14',
        out + '/silent.mp4',
      ],
      { stdio: ['pipe', 'ignore', 'inherit'] },
    )
    const done = once(enc, 'close')
    try {
      // Render successive pairs concurrently, preserving frame order at the encoder.
      const pages = [page, await createStage()]
      for (let frame = 0; frame < 3240; frame += pages.length) {
        const pair = await Promise.all(
          pages.map((stage, index) =>
            stage.evaluate(
              (i) =>
                draw(i / 60)
                  .toDataURL('image/jpeg', 0.97)
                  .split(',')[1],
              frame + index,
            ),
          ),
        )
        for (const jpg of pair) {
          if (!enc.stdin.write(Buffer.from(jpg, 'base64'))) await once(enc.stdin, 'drain')
        }
        if (frame % 300 === 0) console.log(frame / 60 + 's rendered')
      }
    } finally {
      enc.stdin.end()
    }
    if ((await done)[0]) throw Error('Encoder failed')
  }
} finally {
  await browser.close()
}
