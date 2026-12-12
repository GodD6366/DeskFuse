import { chromium } from 'playwright-core'
import { strict as assert } from 'node:assert'
import { fileURLToPath } from 'node:url'
import { stat } from 'node:fs/promises'

const root = new URL('../../web/.cloudflare/output/v1/workers/default/assets/', import.meta.url)
const browser = await chromium.launch({ channel: 'chrome' })

async function check(width, height, mode = 'normal') {
  const page = await browser.newPage({
    viewport: { width, height },
    reducedMotion: mode === 'reduced' ? 'reduce' : 'no-preference',
  })
  page.setDefaultTimeout(8000)
  await page.addInitScript((mode) => {
    Object.defineProperty(navigator, 'connection', {
      value: { saveData: mode === 'save', effectiveType: mode === 'slow' ? '3g' : '4g' },
    })
  }, mode)
  const requests = new Set()
  let offline = false
  await page.route('**/*', async (route) => {
    const url = new URL(route.request().url())
    if (url.hostname !== 'deskfuse.test') return route.abort()
    requests.add(url.pathname)
    if (url.pathname.endsWith('.mp4') && (offline || (mode === 'error' && url.pathname.includes('hero-')))) return route.abort()
    const path = new URL(url.pathname.slice(1) || 'index.html', root)
    if (!path.href.startsWith(root.href)) return route.abort()
    await route.fulfill({ path: fileURLToPath(path) }).catch(() => route.abort())
  })
  await page.goto('https://deskfuse.test/')
  const preview = page.locator('.preview video')
  await preview.waitFor()
  if (width >= 900 && height >= 600) {
    const frame = await preview.boundingBox()
    assert(Math.abs(frame.x + frame.width / 2 - width / 2) < 1, 'center the film')
    assert(frame.y + frame.height <= height, 'keep video controls above the fold')
    assert(frame.width >= Math.min(width * 0.8, height * 1.06), 'use the available desktop space')
  }
  await preview.scrollIntoViewIfNeeded()
  const media = () => [...requests].filter((path) => path.endsWith('.mp4'))
  if (mode === 'reduced' || mode === 'save') {
    const play = page.getByRole('button', { name: '播放静音预览' })
    await play.waitFor()
    await page.waitForLoadState('networkidle')
    assert.equal(media().length, 0)
    assert(await page.locator('.preview img').isVisible())
    await play.click()
  }
  if (mode === 'error') {
    await page.locator('.preview__toggle').waitFor({ state: 'detached' })
    assert(await page.locator('.preview img').isVisible())
  } else {
    await page.waitForFunction(() => document.querySelector('.preview video')?.currentTime > 0.1)
    const pixels = width <= 700 || ['slow', 'save'].includes(mode) ? 640 : 960
    assert(await preview.evaluate((v, w) => v.videoWidth === w && v.muted && v.loop && v.playsInline, pixels))
    await page.getByRole('button', { name: '暂停静音预览' }).click()
    assert(await preview.evaluate((v) => v.paused))
    await page.getByRole('button', { name: '播放静音预览' }).click()
  }
  assert.equal(media().length, 1)
  const bytes = (await stat(new URL(media()[0].slice(1), root))).size
  assert(bytes < (media()[0].includes('-640.') ? 1_300_000 : 2_500_000))
  assert(![...requests].some((path) => path.includes('HeroCross')))
  const trigger = page.getByRole('button', { name: /放大观看/ })
  await trigger.click()
  const video = await page.locator('dialog video').elementHandle()
  await page.waitForFunction(() => document.querySelector('dialog video')?.currentTime > 0.1)
  assert(await preview.evaluate((v) => v.paused))
  assert.equal(await video.evaluate((v) => v.duration), 54)
  assert.equal(await video.evaluate((v) => v.videoWidth), 1920)
  assert.match(await page.locator('.film__bar').innerText(), /00:54/)
  assert.match(await video.getAttribute('aria-label'), /远程打开微信.*麦克风共享/)
  const rect = await page.locator('dialog').boundingBox()
  assert(rect.x >= 0 && rect.y >= 0 && rect.width + rect.x <= width && rect.height + rect.y <= height)
  await page.keyboard.press('Escape')
  await page.locator('dialog video').waitFor({ state: 'detached' })
  assert(await video.evaluate((v) => v.paused))
  assert(await trigger.evaluate((el) => el === document.activeElement))
  if (mode === 'error') {
    assert(await page.locator('.preview img').isVisible())
    assert(await preview.evaluate((v) => v.error !== null))
  } else {
    await page.waitForFunction(() => !document.querySelector('.preview video').paused)
  }
  offline = true
  await trigger.click()
  await page.getByRole('alert').waitFor()
  await page.getByRole('button', { name: '关闭视频' }).click()
  await page.locator('dialog').waitFor({ state: 'hidden' })
  // A tall viewport can show the lab tabs while part of the enlarged video is still visible.
  await page.locator('.hero__actions a[href="#lab"]').click()
  await page.getByRole('tab', { name: '键鼠' }).click()
  await page.locator('#lab-panel-cross .stage').waitFor()
  await page.locator("#lab-panel-cross").evaluate((panel) => panel.scrollIntoView({ block: "start", behavior: "instant" }))
  assert(await preview.evaluate((v) => v.getBoundingClientRect().bottom < 0))
  await page.waitForFunction(() => document.querySelector('.preview video').paused)
  console.log(width + 'x' + height, mode, bytes, 'bytes, preview, HD, fallback, cross-screen lab OK')
  await page.close()
}

try {
  await check(2048, 1070)
  await check(1440, 900)
  await check(1280, 720)
  await check(900, 600)
  await check(390, 844)
  await check(844, 390, 'slow')
  await check(320, 640, 'reduced')
  await check(1440, 900, 'save')
  await check(390, 844, 'error')
} finally {
  await browser.close()
}
