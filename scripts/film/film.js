// All times are absolute seconds. Scene units match output pixels at the reference distance.
import * as T from './three.js'
const W = 1920,
  H = 1080,
  blue = '#286df3',
  ink = '#101724',
  white = '#fff'
const mix = (a, b, k) => a + (b - a) * k
const ramp = (t, a, b) => Math.max(0, Math.min(1, (t - a) / (b - a)))
function ease(t, a, b) {
  const x = ramp(t, a, b)
  return x * x * (3 - 2 * x)
}
function track(t, points) {
  for (let i = 1; i < points.length; i++) {
    const [a, x] = points[i - 1],
      [b, y] = points[i]
    if (t < b) return mix(x, y, ease(t, a, b))
  }
  return points.at(-1)[1]
}
function canvas(w = W, h = H) {
  const c = document.createElement('canvas')
  c.width = w
  c.height = h
  return c.getContext('2d')
}
const icon = new Image()
icon.src = 'icon.png'
await icon.decode()
function box(c, x, y, w, h, r, color) {
  c.fillStyle = color
  c.beginPath()
  c.roundRect(x, y, w, h, r)
  c.fill()
}
function dot(c, x, y, r, color) {
  c.fillStyle = color
  c.beginPath()
  c.arc(x, y, r, 0, Math.PI * 2)
  c.fill()
}
function label(c, s, x, y, size, color = white, weight = 600, align = 'center') {
  c.font = weight + ' ' + size + 'px -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif'
  c.textAlign = align
  c.textBaseline = 'middle'
  c.fillStyle = color
  c.fillText(s, x, y)
}
function gradient(c, x, y, X, Y, ...colors) {
  const g = c.createLinearGradient(x, y, X, Y)
  colors.forEach((color, i) => g.addColorStop(i / (colors.length - 1), color))
  return g
}
function shadow(c, strength = 0.24, blur = 50) {
  c.shadowColor = 'rgba(0,15,40,' + strength + ')'
  c.shadowBlur = blur
  c.shadowOffsetY = blur * 0.36
}
function pointer(c, x, y, s = 1, press = 0) {
  c.save()
  c.translate(x, y)
  c.scale(s, s)
  if (press > 0) {
    c.strokeStyle = 'rgba(54,169,255,' + (1 - press) + ')'
    c.lineWidth = 6
    c.beginPath()
    c.arc(0, 0, 18 + 60 * press, 0, 7)
    c.stroke()
  }
  shadow(c, 0.45, 8)
  c.fillStyle = '#0d121a'
  c.strokeStyle = white
  c.lineWidth = 3.8
  c.lineJoin = 'round'
  const arrow = new Path2D('M0 0L3 47L15 35L25 56L34 52L24 31L41 30Z')
  c.stroke(arrow)
  c.fill(arrow)
  c.restore()
}
// Original layered seascape. The same artwork travels through all four demonstrations.
function seascape(i) {
  const c = canvas(1600, 1000)
  const palette = [
    ['#07142f', '#1e68bc', '#a3eeff'],
    ['#12204b', '#386de2', '#b8dbff'],
    ['#06203c', '#007da5', '#86f9f7'],
  ]
  box(c, 0, 0, 1600, 1000, 0, gradient(c, 0, 0, 700, 900, ...palette[i]))
  const sun = 1060 - 220 * i
  const glow = c.createRadialGradient(sun, 360, 10, sun, 360, 460)
  glow.addColorStop(0, '#d2faffaa')
  glow.addColorStop(1, '#bdefff00')
  box(c, 0, 0, 1600, 950, 0, glow)
  dot(c, sun, 360, 127, '#f1fbff')
  for (let j = 0; j < 9; j++) {
    const y = 410 + j * 65
    c.beginPath()
    c.moveTo(-20, 1050)
    for (let x = -10; x < 1620; x += 4) {
      const v = y + Math.sin(x * 0.003 + j * 0.73 + i * 2) * 108 + Math.cos(x * 0.007 - j * 0.24) * 27
      c.lineTo(x, v)
    }
    c.lineTo(1620, 1040)
    c.closePath()
    c.fillStyle = gradient(
      c,
      0,
      y - 125,
      300,
      y + 185,
      ...[
        ['#9ae6ff', '#237fca', '#254f99'],
        ['#75cbff', '#1352c7', '#031454'],
        ['#64f6ed', '#036c92', '#002950'],
      ][i],
    )
    c.fill()
    c.fillStyle = 'rgba(1,14,44,' + j * 0.085 + ')'
    c.fill()
    c.strokeStyle = '#bef4ff6b'
    c.lineWidth = 1.5
    c.stroke()
  }
  return c.canvas
}
const art = [0, 1, 2].map(seascape)
const renderer = new T.WebGLRenderer({ antialias: true, alpha: true, preserveDrawingBuffer: true })
renderer.setSize(W, H)
const scene = new T.Scene(),
  camera = new T.PerspectiveCamera((2 * Math.atan(540 / 2100) * 180) / Math.PI, 16 / 9, 10, 12000)
scene.add(new T.HemisphereLight(0xf3faff, 0x97acd3, 1.8))
for (const [x, y, z, intensity] of [
  [-2600, 1800, 1000, 2],
  [2200, 600, -800, 3],
  [0, 400, 1600, 1],
]) {
  const light = new T.DirectionalLight(0xf1f7ff, intensity)
  light.position.set(x, y, z)
  scene.add(light)
}
function shape(w, h, r) {
  const a = w / 2,
    b = h / 2,
    p = new T.Shape()
  p.moveTo(-a + r, -b)
  p.lineTo(a - r, -b)
  p.quadraticCurveTo(a, -b, a, -b + r)
  p.lineTo(a, b - r)
  p.quadraticCurveTo(a, b, a - r, b)
  p.lineTo(-a + r, b)
  p.quadraticCurveTo(-a, b, -a, b - r)
  p.lineTo(-a, -b + r)
  p.quadraticCurveTo(-a, -b, -a + r, -b)
  return p
}
function solid(parent, w, h, r, d, color, x, y, z, flat = false) {
  const geo = new T.ExtrudeGeometry(shape(w, h, r), {
    depth: d,
    bevelThickness: 2,
    bevelSize: 2,
    bevelSegments: 3,
  })
  geo.translate(0, 0, -d / 2)
  const mesh = new T.Mesh(geo, new T.MeshPhongMaterial({ color, shininess: 70, specular: 0x606776 }))
  mesh.position.set(x, y, z)
  if (flat) mesh.rotation.x = -Math.PI / 2
  parent.add(mesh)
  return mesh
}
function device(i) {
  const g = new T.Group()
  scene.add(g)
  const laptop = i === 0,
    w = laptop ? 1088 : 1168,
    h = laptop ? 680 : 657
  const base = laptop ? -145 : 0
  solid(g, w + 44, h + 44, 34, 34, 0xa6afbd, 0, base, -22)
  solid(g, w + 36, h + 36, 30, 4, 0x040509, 0, base, -4)
  const c = canvas(1600, laptop ? 1000 : 900)
  const texture = new T.CanvasTexture(c.canvas)
  texture.colorSpace = T.SRGBColorSpace
  texture.minFilter = T.LinearFilter
  texture.generateMipmaps = false
  const surface = new T.ShapeGeometry(shape(w, h, 17))
  const uv = surface.attributes.uv
  for (let j = 0; j < uv.count; j++) uv.setXY(j, uv.getX(j) / w + 0.5, uv.getY(j) / h + 0.5)
  const screen = new T.Mesh(surface, new T.MeshBasicMaterial({ map: texture }))
  screen.position.set(0, base, 3)
  g.add(screen)
  if (laptop) {
    solid(g, w + 64, 690, 38, 25, 0xa7b0c0, 0, -500, 320, true)
    solid(g, 420, 228, 16, 2, 0x8892a1, 0, -482, 532, true)
    solid(g, 414, 222, 14, 2, 0xa3abbb, 0, -479, 532, true)
    solid(g, 1000, 330, 15, 3, 0x232832, 0, -481, 202, true)
    const keys = new T.InstancedMesh(
      new T.BoxGeometry(61, 7, 48),
      new T.MeshPhongMaterial({ color: 0x080c12 }),
      90,
    )
    for (let j = 0; j < 90; j++)
      keys.setMatrixAt(
        j,
        new T.Matrix4().makeTranslation(((j % 15) - 7) * 66, -473, 65 + Math.floor(j / 15) * 55),
      )
    g.add(keys)
  } else {
    solid(g, 184, 280, 16, 36, 0x8a94a6, 0, -365, -62)
    solid(g, 413, 316, 28, 18, 0xb6bdca, 0, -503, -15, true)
  }
  const shade = canvas(512, 128),
    grad = shade.createRadialGradient(256, 64, 0, 256, 64, 255)
  grad.addColorStop(0, '#020923aa')
  grad.addColorStop(1, '#02092300')
  shade.scale(1, 0.25)
  shade.translate(0, 192)
  box(shade, 0, -192, 512, 512, 0, grad)
  const contact = new T.Mesh(
    new T.PlaneGeometry(laptop ? 1700 : 1200, laptop ? 1300 : 780),
    new T.MeshBasicMaterial({
      map: new T.CanvasTexture(shade.canvas),
      transparent: true,
      depthWrite: false,
    }),
  )
  contact.rotation.x = -Math.PI / 2
  contact.position.set(0, -518, laptop ? 310 : 0)
  g.add(contact)
  return { g, c, texture, screen, base, w, h }
}
const devices = [0, 1, 2].map(device)
const out = canvas()
function panel(c, x, y, w, h, name, win = false) {
  c.save()
  shadow(c, 0.36)
  box(c, x, y, w, h, 26, '#fcfdff')
  c.restore()
  if (!win) ['#ff645d', '#ffbd42', '#2dcc60'].forEach((v, j) => dot(c, x + 36 + j * 32, y + 36, 10, v))
  else label(c, '−     □     ×', x + w - 90, y + 36, 22, ink, 400)
  label(c, name, x + w / 2, y + 36, 24, '#455268')
  box(c, x, y + 70, w, 2, 0, '#e5e8ee')
}
function key(c, text, x, y) {
  c.save()
  shadow(c, 0.3, 24)
  box(c, x - 130, y - 50, 260, 100, 27, '#0c1325ef')
  c.restore()
  label(c, text, x, y, 49)
}
function file(c, x, y, s) {
  c.save()
  c.translate(x, y)
  c.scale(s, s)
  shadow(c, 0.2, 22)
  box(c, -88, -100, 176, 210, 13, white)
  c.shadowColor = 'transparent'
  c.drawImage(art[0], -76, -88, 152, 132)
  label(c, 'TIDAL', 0, 76, 29, ink, 800)
  c.restore()
}
function desktop(c, i, t) {
  const h = c.canvas.height,
    mid = h / 2,
    win = i === 1
  c.drawImage(art[i], 0, 0, 1600, h)
  box(c, 0, win ? h - 54 : 0, 1600, win ? 54 : 42, 0, '#08192b69')
  if (win) {
    for (let k = 0; k < 4; k++)
      box(c, 664 + 16 * (k % 2), h - 42 + 16 * Math.floor(k / 2), 14, 14, 1, '#69ceff')
    box(c, 718, h - 45, 200, 36, 18, '#ffffff45')
    label(c, '搜索', 766, h - 26, 20)
  } else {
    label(c, '访达      文件      编辑      显示      前往      窗口', 40, 23, 21, white, 500, 'left')
  }
  label(c, ['MacBook Pro', 'Windows 11', 'Mac mini'][i], 1550, win ? h - 26 : 23, 22, white, 600, 'right')
  if (t < 17) {
    const u = [5.95, 9.72, 13.18][i],
      a = ease(t, u, u + 0.38)
    if (a > 0) {
      c.save()
      c.globalAlpha = a
      c.translate(0, 50 * (1 - a))
      panel(c, 310, mid - 193, 980, 386, ['项目', '设计稿', '交付'][i], win)
      const s = ['TIDAL', 'Ocean Series', 'Vol. 01'][i]
      const typed = s.slice(0, Math.max(0, Math.floor((t - u - 0.55) * 6)))
      label(c, typed, 390, mid + 20, 88, ink, 700, 'left')
      if (t < u + 3.2 && (typed.length < s.length || t % 1 < 0.54))
        box(c, 396 + c.measureText(typed).width, mid - 30, 6, 100, 2, blue)
      c.restore()
    }
    if (t < 6 && !i) pointer(c, 740 + ease(t, 3.5, 6) * 200, mid + 25, 1.7)
    else if (t >= 6) {
      const pos =
        track(t, [
          [6, 0.59],
          [7.8, 0.65],
          [9.72, 1.42],
          [11.5, 1.58],
          [13.18, 2.38],
          [16.8, 2.76],
        ]) - i
      pointer(c, pos * 1600, mid + 86 + 45 * Math.sin(t * 2), 1.45, ramp(t, u, u + 0.55))
    }
  } else if (t < 28) {
    panel(c, 225, mid - 331, 1150, 662, win ? 'TIDAL  /  海报设计' : '潮汐.png', win)
    if (!win) {
      c.drawImage(art[0], 378, mid - 236, 844, 528)
      if (t > 18.3) key(c, '⌘  C', 800, mid + 200)
    } else {
      box(c, 286, mid - 200, 1028, 464, 12, '#eff3f8')
      label(c, 'TIDAL', 470, mid - 45, 84, ink, 800)
      label(c, 'OCEAN    /    01', 469, mid + 46, 30, '#356cac')
      const a = ease(t, 21.8, 22.26)
      if (a > 0) c.drawImage(art[0], 968 - 280 * a, mid + 32 - 212 * a, 560 * a, 424 * a)
      if (t > 21.6 && t < 23.25) key(c, 'Ctrl  V', 800, mid + 231)
    }
    const p =
      track(t, [
        [17, 0.35],
        [18.3, 0.51],
        [19.3, 0.55],
        [21.6, 1.56],
        [24, 1.72],
      ]) - i
    pointer(c, p * 1600, mid + 54 * Math.sin(t * 2), 1.4, ramp(t, win ? 21.8 : 18.3, win ? 22.3 : 18.8))
  } else if (t < 39) {
    const left = i === 0
    const a = ease(t, 28.7, 29.4),
      b = ease(t, 30, 31.4),
      d = ease(t, 35.15, 36.75)
    const sx = left ? 1170 : 430
    if (a > 0) {
      c.save()
      c.globalAlpha = a
      c.translate(sx, mid)
      c.scale(0.8 + 0.2 * a, 0.8 + 0.2 * a)
      shadow(c, 0.25, 40)
      box(c, -265, -228, 530, 456, 48, '#ffffffbd')
      c.shadowColor = 'transparent'
      box(c, -261, -224, 522, 448, 44, '#e3f1fff0')
      label(c, '暂存抽屉', 0, -164, 39, ink)
      box(c, -224, -107, 448, 288, 26, '#b2cced8c')
      if (t < 31.15 || t > 35.65) label(c, '放入文件', 0, 34, 32, '#516988')
      c.restore()
    }
    const fx = left ? mix(400, sx, b) : mix(sx, 1180, d)
    const fy = mid + mix(-40, 40, b) + d * 74 - Math.sin((b + d) * Math.PI) * 80
    if ((left && t < 36.75) || (!left && t >= 31.4)) file(c, fx, fy, 1.15 - 0.25 * (b - d))
    if ((left && t < 30) || (!left && t > 36.75)) label(c, 'TIDAL.pdf', fx, fy + 174, 36)
    const x = left ? fx + 25 + ease(t, 32, 33.4) * 500 : mix(-90, fx + 30, ease(t, 33.4, 35))
    pointer(c, x, fy + 27 + Math.sin(t * 3) * 12, 1.55, ramp(t, left ? 31.4 : 36.75, left ? 32 : 37.35))
  } else if (t < 49) {
    panel(c, 90, 115, 790, 660, '项目笔记')
    label(c, 'TIDAL', 155, 310, 84, ink, 800, 'left')
    label(c, '海报系列   /   01', 155, 400, 36, '#56657a', 500, 'left')
    c.drawImage(art[0], 155, 475, 356, 222)
    const a = ease(t, 41.6, 42.68),
      x = mix(520, 598, a),
      y = mix(285, 102, a)
    if (a < 1) {
      c.save()
      c.globalAlpha = 1 - a
      panel(c, 510, 241, 970, 391, 'DeskFuse    /    远程应用')
      label(c, 'Mac mini', 582, 380, 42, ink, 650, 'left')
      box(c, 570, 444, 842, 126, 20, '#e9f1ff')
      label(c, '访达', 620, 509, 38, ink, 600, 'left')
      box(c, 1194, 472, 175, 70, 35, blue)
      label(c, '打开', 1282, 509, 33)
      c.restore()
    }
    if (a > 0) {
      c.save()
      c.globalAlpha = a
      c.translate(x, y)
      c.scale(0.78 + 0.22 * a, 0.78 + 0.22 * a)
      panel(c, 0, 0, 952, 692, '访达   ·   Mac mini')
      box(c, 30, 110, 892, 64, 10, '#ecf1f7')
      label(c, '下载', 58, 142, 31, ink, 600, 'left')
      for (let j = 0; j < 3; j++) {
        c.drawImage(art[j], 59 + j * 285, 243, 260, 175)
        label(c, '潮汐 0' + (j + 1) + '.png', 189 + j * 285, 472, 25, ink)
      }
      const sel = ease(t, 45.25, 45.52)
      if (sel) {
        box(c, 340, 445, 270, 55, 12, blue)
        label(c, '潮汐 02.png', 475, 473, 25)
      }
      c.restore()
    }
    pointer(
      c,
      track(t, [
        [39, 681],
        [41.5, 1280],
        [42.8, 1300],
        [45.25, 1100],
        [48.9, 1150],
      ]),
      track(t, [
        [39, 708],
        [41.5, 504],
        [42.8, 560],
        [45.25, 440],
        [49, 480],
      ]),
      1.55,
      ramp(t, t < 43 ? 41.6 : 45.25, t < 43 ? 42.1 : 45.8),
    )
  }
}
function history(t) {
  const c = out,
    a = ease(t, 24, 24.55)
  c.save()
  c.translate(960, 650 + (1 - a) * 300)
  c.scale(0.94 + (t - 24) * 0.02, 0.94 + (t - 24) * 0.02)
  c.globalAlpha = a
  panel(c, -765, -359, 1530, 718, 'DeskFuse    /    剪贴板')
  label(c, '分组与列表', -697, -207, 37, ink, 700, 'left')
  ;['全部', '图片', '文件', '收藏'].forEach((s, j) => {
    if (!j) box(c, -712, -152, 300, 73, 14, '#dfeafe')
    label(c, s, -678, -112 + j * 90, 32, j ? '#49566a' : blue, 550, 'left')
  })
  label(c, '历史记录', -340, -207, 37, ink, 700, 'left')
  for (let j = 0; j < 3; j++) {
    box(c, -350, -150 + j * 134, 398, 115, 17, j ? '#f2f5fa' : '#deebff')
    c.drawImage(art[j], -332, -131 + j * 134, 115, 77)
    label(c, ['图片', '潮汐 02.png', '潮汐 03.png'][j], -195, -91 + j * 134, 28, ink, 500, 'left')
  }
  c.drawImage(art[0], 104, -151, 602, 376)
  label(c, '图片预览', 110, -206, 31, ink, 600, 'left')
  pointer(c, -240 + ease(t, 24.5, 25.5) * 157, -25 - ease(t, 24.5, 25.5) * 50, 1.1, ramp(t, 25.5, 26))
  c.restore()
}
function title(t, start, end, s, dark, sub) {
  const a = ease(t, start, start + 0.53) * (1 - ease(t, end - 0.46, end))
  out.save()
  out.globalAlpha = a
  label(out, s, 960, 140 + (1 - a) * 36, 78, dark ? white : ink, 700)
  if (sub) label(out, sub, 960, 231 + (1 - a) * 25, 33, dark ? '#a5cdfd' : '#3e5a7b', 500)
  out.restore()
}
function project(v) {
  v.project(camera)
  return [(v.x + 1) * 960, (1 - v.y) * 540]
}
function network(t) {
  const pts = devices.map(({ g, base }) => project(g.localToWorld(new T.Vector3(0, base, 8))))
  for (let i = 0; i < 3; i++) {
    const [x, y] = pts[i],
      [u, v] = pts[(i + 1) % 3],
      h = i === 2 ? 390 : 145
    const growth = ease(t, 49 + i * 0.37, 50.7 + i * 0.37)
    out.beginPath()
    for (let j = 0; j <= 100; j++) {
      const k = (growth * j) / 100
      out.lineTo(mix(x, u, k), mix(y, v, k) - h * 4 * k * (1 - k))
    }
    out.strokeStyle = '#96dcffe0'
    out.lineWidth = 3
    out.stroke()
    const k = growth * ((t * 0.55 + i * 0.333) % 1)
    dot(out, mix(x, u, k), mix(y, v, k) - h * 4 * k * (1 - k), 8, white)
  }
  for (const [x, y] of pts) {
    dot(out, x, y, 24, '#ffffff64')
    dot(out, x, y, 11, white)
  }
}
export function draw(t) {
  const dark = t < 16.99 || t >= 49
  box(
    out,
    0,
    0,
    W,
    H,
    0,
    dark
      ? gradient(out, 0, 180, 0, 1080, '#03060b', '#15233c', '#060a12')
      : gradient(out, 0, 0, 0, 1080, '#ffffff', '#e7f0fc', '#f9fbff'),
  )
  if (t >= 55) {
    const a = ease(t, 55, 55.85),
      b = ease(t, 55.47, 56.18),
      s = 208 + 30 * a
    out.globalAlpha = a
    out.drawImage(icon, 960 - s / 2, 312 - s / 2, s, s)
    label(out, 'DeskFuse', 960, 550 + 35 * (1 - a), 137, white, 720)
    out.globalAlpha = b
    label(out, '多台电脑，像一台一样使用。', 960, 714 + 30 * (1 - b), 62, white)
    out.globalAlpha = ease(t, 56.45, 57.2)
    label(out, 'macOS    ·    Windows        免费下载', 960, 872, 36, '#9fc6fc', 500)
    out.globalAlpha = 1
    return out.canvas
  }
  if (t >= 24 && t < 28) {
    history(t)
    title(t, 24, 28, '刚才复制的，都找得到。', false)
  } else {
    let x = 0,
      z = 4700,
      offset = 0,
      y = 300,
      target = 190
    if (t < 6) {
      const a = ease(t, 0, 5.5)
      x = mix(-1010, 0, a)
      z = mix(1500, 4800, a)
      offset = mix(-810, 90, a)
      y = mix(30, 370, a)
      target = mix(135, 188, a)
      title(t, 1.5, 5.95, '你的桌上，有几台电脑？', true)
    } else if (t < 17) {
      x = track(t, [
        [6, -1280],
        [7.8, -1220],
        [9.72, -30],
        [11.5, 45],
        [13.18, 1260],
        [15.2, 1280],
        [17, 1130],
      ])
      z = 2020 + Math.cos(t * 1.9) * 123
      offset = Math.sin(t * 0.8) * 220
      target = 187 - 116 * ease(-x, 0, 1280)
      title(
        t,
        6,
        16.95,
        '一套键鼠，掌控全局。',
        true,
        t < 8.9 ? 'MacBook Pro' : t < 12.3 ? 'Windows 11' : 'Mac mini',
      )
    } else if (t < 24) {
      x = mix(-1280, 0, ease(t, 19.2, 21.75))
      z = 1790 + 830 * Math.sin(Math.PI * ease(t, 19, 22))
      offset = mix(-175, 160, ease(t, 17, 24))
      target = 55 + 142 * ease(t, 19, 22)
      title(t, 17, 20.45, '在这里复制。', false)
      title(t, 20.45, 24, '在那里粘贴。', false)
    } else if (t < 39) {
      x = mix(-640, 640, ease(t, 31.9, 34.95))
      z = 1980 + 1180 * Math.sin(Math.PI * ease(t, 31, 36))
      offset = mix(-270, 240, ease(t, 28, 39))
      target = 55 + 145 * ease(t, 32, 35)
      title(t, 28, 39, '文件，也能随手带走。', false, '共享暂存抽屉')
    } else if (t < 49) {
      x = -1280 + mix(182, -28, ease(t, 40, 45))
      z = mix(1520, 1980, ease(t, 40, 45)) - ease(t, 45, 49) * 156
      offset = mix(205, -198, ease(t, 39, 49))
      target = 46
      title(t, 39, 49, '另一台 Mac 的应用，就在眼前。', false)
    } else {
      z = mix(4340, 5110, ease(t, 49, 55))
      target = 170
      y = 660
      offset = mix(-510, 500, ease(t, 49, 55))
      title(t, 49, 54.9, '无需注册。局域网加密直连。', true)
    }
    camera.position.set(x + offset, y, z)
    camera.lookAt(x, target, 0)
    devices.forEach(({ g, c, texture, screen }, i) => {
      const shelf = t >= 28 && t < 39
      g.visible = shelf ? i !== 1 : t >= 39 && t < 49 ? i === 0 : t >= 17 && t < 24 ? i < 2 : true
      g.position.x = (i - 1) * (shelf ? 640 : 1280)
      g.rotation.y = (1 - i) * (shelf ? 0.065 : 0.12)
      if (!g.visible) return
      screen.material.color.setScalar(t < 6 ? 0.015 + 0.985 * ease(t, 0.12 + i * 0.7, 1 + i * 0.7) : 1)
      if (t < 49) desktop(c, i, t)
      else c.drawImage(art[i], 0, 0, 1600, c.canvas.height)
      texture.needsUpdate = true
    })
    renderer.render(scene, camera)
    out.drawImage(renderer.domElement, 0, 0)
    if (t >= 49) network(t)
  }
  for (const cut of [6, 17, 24, 28, 39, 49, 55]) {
    const a = 1 - ease(Math.abs(t - cut), 0, 0.24)
    if (a > 0)
      box(out, 0, 0, W, H, 0, 'rgba(' + (cut < 17 || cut >= 49 ? '3,6,11' : '248,251,255') + ',' + a + ')')
  }
  return out.canvas
}
