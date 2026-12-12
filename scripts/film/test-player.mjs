import { chromium } from 'playwright-core'
import { strict as assert } from 'node:assert'
import { fileURLToPath } from 'node:url'

const root = new URL('../../web/.cloudflare/output/v1/workers/default/assets/', import.meta.url)
const browser = await chromium.launch({ channel: 'chrome' })
try {
  for (const [width, height] of [
    [1440, 900],
    [390, 844],
    [844, 390],
    [320, 640],
  ]) {
    const page = await browser.newPage({ viewport: { width, height } })
    page.setDefaultTimeout(8000)
    let requests = 0
    let offline = false
    await page.route('**/*', async (route) => {
      const url = new URL(route.request().url())
      if (url.hostname !== 'deskfuse.test') return route.abort()
      if (url.pathname.endsWith('.mp4')) {
        requests++
        if (offline) return route.abort()
      }
      const path = new URL(url.pathname.slice(1) || 'index.html', root)
      if (!path.href.startsWith(root.href)) return route.abort()
      await route.fulfill({ path: fileURLToPath(path) }).catch(() => route.abort())
    })
    await page.goto('https://deskfuse.test/')
    const trigger = page.getByRole('button', { name: '观看介绍视频' })
    await trigger.waitFor()
    assert.equal(requests, 0)
    await trigger.click()
    await page.waitForFunction(() => document.querySelector('video')?.currentTime > 0.1)
    const video = await page.locator('video').elementHandle()
    assert.equal(await video.evaluate((v) => v.duration), 54)
    assert.equal(await video.evaluate((v) => v.videoWidth), 1920)
    assert.match(await page.locator('.film__bar').innerText(), /00:54/)
    assert.match(await video.getAttribute('aria-label'), /远程打开微信.*麦克风共享/)
    const rect = await page.locator('dialog').boundingBox()
    assert(rect.x >= 0 && rect.y >= 0 && rect.width + rect.x <= width && rect.height + rect.y <= height)
    await page.keyboard.press('Escape')
    await page.locator('video').waitFor({ state: 'detached' })
    assert(await video.evaluate((v) => v.paused))
    assert(await trigger.evaluate((el) => el === document.activeElement))
    offline = true
    await trigger.click()
    await page.getByRole('alert').waitFor()
    await page.getByRole('button', { name: '关闭视频' }).click()
    await page.locator('dialog').waitFor({ state: 'hidden' })
    console.log(width + 'x' + height + ' lazy load, playback, layout, Escape, focus, fallback, close OK')
    await page.close()
  }
} finally {
  await browser.close()
}
