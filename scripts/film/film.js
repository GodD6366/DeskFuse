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
function device() {
  const g = new T.Group()
  scene.add(g)
  const w = 1120,
    h = 700
  solid(g, w + 44, h + 44, 34, 34, 0xa6afbd, 0, 0, -22)
  solid(g, w + 36, h + 36, 30, 4, 0x040509, 0, 0, -4)
  const c = canvas(1600, 1000)
  const texture = new T.CanvasTexture(c.canvas)
  texture.colorSpace = T.SRGBColorSpace
  texture.minFilter = T.LinearFilter
  texture.generateMipmaps = false
  const surface = new T.ShapeGeometry(shape(w, h, 17))
  const uv = surface.attributes.uv
  for (let j = 0; j < uv.count; j++) uv.setXY(j, uv.getX(j) / w + 0.5, uv.getY(j) / h + 0.5)
  const screen = new T.Mesh(surface, new T.MeshBasicMaterial({ map: texture }))
  screen.position.set(0, 0, 3)
  g.add(screen)
  return { g, c, texture, screen, w, h }
}
const devices = [0, 1, 2].map(device)
const out = canvas()
const [apps, mic, history] = await Promise.all(
  ['apps', 'mic', 'history'].map(async (name) => {
    const image = new Image()
    image.src = name + '.png'
    await image.decode()
    return image
  }),
)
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
// The two left screens share a right edge, mirroring the DeskFuse app icon.
const layout = [
  [-610, 320, 1],
  [-494, -404, 0.8],
  [610, 210, 1],
]
function editor(c, t) {
  box(c, 0, 0, 1600, 1000, 0, gradient(c, 0, 0, 1000, 980, '#fc9253', '#e64d2a', '#963124'))
  shadow(c, 0.36, 44)
  box(c, 78, 78, 1444, 844, 31, '#171b23')
  c.shadowColor = 'transparent'
  ;['#ff685a', '#ffbb44', '#32cc6c'].forEach((v, j) => dot(c, 120 + j * 37, 124, 12, v))
  label(c, 'TIDAL     /     Wave.swift', 800, 126, 31, '#bfc6d2')
  box(c, 78, 168, 1444, 2, 0, '#303947')
  const lines = [
    'import SwiftUI',
    '',
    'struct Wave: View {',
    '    var body: some View {',
    '        Image("Tidal")',
    '            .resizable()',
    '            .scaledToFit()',
    '    }',
    '}',
  ]
  const n = Math.floor(14 * ease(t, 5.05, 6.65))
  lines[6] = lines[6].slice(0, 12 + n)
  for (const [j, s] of lines.entries()) {
    const y = 243 + j * 74
    if (j === 6) box(c, 175, y - 34, 1347, 68, 0, '#212c3a')
    label(c, j + 1, 143, y, 29, '#778499', 500)
    c.font = '500 42px Menlo, monospace'
    c.textAlign = 'left'
    let x = 208
    for (const token of s.split(/(import|struct|var|some|SwiftUI|View|Wave|Image|"Tidal"|\.\w+)/g)) {
      c.fillStyle = /^(import|struct|var|some)$/.test(token)
        ? '#ff87ac'
        : token.startsWith('.')
          ? '#81beff'
          : token.startsWith('"')
            ? '#ffac75'
            : /^[A-Z]/.test(token)
              ? '#7dded4'
              : '#d9dfed'
      c.fillText(token, x, y)
      x += c.measureText(token).width
    }
    if (j === 6 && t < 7) box(c, x, y - 25, 4, 50, 1, white)
  }
}
function hand(c, t) {
  box(c, 0, 0, 1600, 1000, 0, gradient(c, 0, 0, 200, 1000, '#164f54', '#083d40', '#062d32'))
  label(c, '接 龙', 110, 76, 38)
  label(c, '得分    ' + (t < 9.16 ? '120' : '130'), 1430, 76, 34)
  function card(x, y, s, v, back = false) {
    c.save()
    c.translate(x, y)
    shadow(c, 0.28, 16)
    box(c, -91, -126, 182, 252, 16, '#fffef9')
    c.shadowColor = 'transparent'
    if (back) {
      box(c, -83, -118, 166, 236, 11, '#346bce')
      for (let a = -66; a < 80; a += 22) for (let b = -99; b <= 100; b += 22) dot(c, a, b, 4, '#85bbff')
    } else {
      const color = '♥♦'.includes(s) ? '#d63f43' : '#182340'
      label(c, v, -59, -88, 44, color)
      label(c, s, 0, 5, 105, color)
      label(c, v, 59, 89, 44, color)
    }
    c.restore()
  }
  card(169, 300, '', '', true)
  card(379, 300, '♣', 'A')
  for (let j = 0; j < 4; j++) {
    box(c, 707 + j * 210, 174, 182, 252, 17, '#ffffff13')
    label(c, '♣♥♠♦'[j], 798 + j * 210, 300, 86, '#ffffff38')
  }
  for (let j = 0; j < 7; j++) {
    const x = 169 + j * 210
    if (j === 3) {
      card(x, 702, '♠', 'J', t < 8.74)
      continue
    }
    card(x, 620, '', '', true)
    card(x, 702, '♥♠♣♦♠♥♣'[j], ['Q', '9', '8', 'J', 'K', '3', '5'][j])
  }
  const k = ease(t, 8.5, 9.16)
  card(799 - 210 * k, 702 + 93 * k - Math.sin(k * Math.PI) * 152, '♦', '7')
}
function documentDesk(c, t) {
  panel(c, 68, 80, 907, 846, '潮汐   /   拍摄手记')
  label(c, '潮汐', 147, 275, 87, ink, 750, 'left')
  label(c, 'T I D A L    01     /     海面之上', 150, 376, 30, blue, 600, 'left')
  box(c, 149, 444, 682, 2, 0, '#dde4ee')
  const lines = ['清晨六点，月亮还没落下。', '我们沿着海岸，跟着潮水往前走。', '远处的浪，一层层亮了起来。']
  const length = Math.floor(lines[2].length * ease(t, 11.6, 13.62))
  for (const [j, line] of lines.entries()) {
    const y = 529 + j * 81
    label(c, j === 2 ? line.slice(0, length) : line, 149, y, 39, '#25394e', 450, 'left')
    if (j === 2 && t < 14) box(c, 151 + c.measureText(line.slice(0, length)).width, y - 24, 4, 48, 1, blue)
  }
  c.save()
  shadow(c, 0.38)
  box(c, 830, 297, 714, 450, 26, '#05090f')
  c.clip()
  c.shadowColor = 'transparent'
  const phase = t < 15 ? t : 15
  c.drawImage(art[0], 830 - 112 - 104 * Math.sin(phase * 0.36), 247, 938, 586)
  for (let j = 0; j < 4; j++) {
    const x = 890 + ((phase * 55 + 86 * j) % 590),
      y = 420 + 20 * Math.cos(phase * 2 + j * 3) + 30 * j
    c.beginPath()
    c.moveTo(x - 14, y - 4)
    c.quadraticCurveTo(x - 6, y - 6, x, y + 5)
    c.quadraticCurveTo(x + 4, y - 4, x + 15, y - 4)
    c.strokeStyle = '#0b2754'
    c.lineWidth = 3
    c.stroke()
  }
  box(c, 830, 606, 714, 143, 0, gradient(c, 0, 606, 0, 749, '#00000000', '#000000bb'))
  box(c, 883, 689, 8, 29, 2, white)
  box(c, 898, 689, 8, 29, 2, white)
  box(c, 940, 700, 528, 6, 3, '#ffffff73')
  box(c, 940, 700, 528 * (0.1 + phase / 24), 6, 3, white)
  c.restore()
}
function work(c, i, t) {
  c.drawImage(art[i], 0, 0, 1600, 1000)
  if (i === 0) editor(c, t)
  if (i === 1) hand(c, t)
  if (i === 2) documentDesk(c, t)
  if (t >= 14 && i === 2) {
    const a = ease(t, 14, 14.55)
    c.save()
    c.globalAlpha = a
    panel(c, 196, 84, 1208, 832, '潮汐.png')
    c.drawImage(art[0], 226, 168, 1148, 718)
    if (t > 15 && t < 16.48) key(c, '⌘  C', 800, 773)
    c.restore()
  }
  if (t >= 14 && i === 1) {
    panel(c, 92, 70, 1416, 860, '海报设计', true)
    label(c, 'TIDAL', 375, 437, 125, ink, 800)
    label(c, 'OCEAN    /    01', 374, 579, 42, blue)
    const k = ease(t, 18, 18.34)
    box(c, 684, 227, 744, 548, 16, '#e8eff6')
    if (k > 0) c.drawImage(art[0], 1056 - 372 * k, 501 - 274 * k, 744 * k, 548 * k)
    if (t > 17.86 && t < 19.24) key(c, 'Ctrl  V', 800, 793)
  }
}
// Project a single cursor through each display's local coordinate space.
function cross(t) {
  const path = [
    [0, 0, 1160, 540],
    [5.4, 0, 965, 673],
    [6.7, 0, 965, 673],
    [8.5, 1, 830, 735],
    [9.16, 1, 620, 824],
    [9.8, 1, 620, 824],
    [10.57, 1, 1490, 68],
    [11.4, 2, 487, 644],
    [13.6, 2, 726, 725],
    [15, 2, 992, 528],
    [15.65, 2, 992, 528],
    [16.82, 2, 78, 938],
    [17.9, 1, 1120, 510],
    [20, 1, 1240, 576],
  ]
  const points = path.map(([at, i, x, y]) => {
    const [cx, cy, s] = layout[i]
    return [at, cx + (x - 800) * 0.7 * s, cy - (y - 500) * 0.7 * s]
  })
  const x = track(
      t,
      points.map(([at, x]) => [at, x]),
    ),
    y = track(
      t,
      points.map(([at, , y]) => [at, y]),
    )
  const lift = Math.sin(Math.PI * ease(t, 8.5, 9.16)) * 152 * 0.56
  const [px, py] = project(new T.Vector3(x, y + lift, 5))
  const click = [8.5, 9.16, 15, 18].find((a) => t >= a && t < a + 0.45)
  pointer(out, px, py, 1.22, click ? ramp(t, click, click + 0.45) : 0)
}
function shelf(c, i, t) {
  c.drawImage(art[i], 0, 0, 1600, 1000)
  if (i === 1) {
    hand(c, t)
    return
  }
  const left = i === 0
  const a = ease(t, 23.6, 24.2),
    b = ease(t, 24.5, 25.65),
    d = ease(t, 28.24, 29.55)
  const sx = left ? 1100 : 456
  c.save()
  c.globalAlpha = a
  c.translate(sx, 500)
  c.scale(0.84 + 0.16 * a, 0.84 + 0.16 * a)
  shadow(c, 0.25, 40)
  box(c, -265, -228, 530, 456, 48, '#ffffffbf')
  c.shadowColor = 'transparent'
  box(c, -261, -224, 522, 448, 44, '#e3f1fff0')
  label(c, '暂存抽屉', 0, -164, 39, ink)
  box(c, -224, -107, 448, 288, 26, '#b2cced8c')
  if (t < 25.42 || t > 28.84) label(c, '放入文件', 0, 34, 32, '#516988')
  c.restore()
  const fx = left ? mix(400, sx, b) : mix(sx, 1180, d)
  const fy = 500 + mix(-40, 40, b) + d * 74 - Math.sin((b + d) * Math.PI) * 80
  if ((left && t < 29.55) || (!left && t >= 25.65)) file(c, fx, fy, 1.15 - 0.25 * (b - d))
  if ((left && t < 24.5) || (!left && t > 29.55)) label(c, 'TIDAL.pdf', fx, fy + 174, 36)
  const x = left ? fx + 25 + ease(t, 26, 27.1) * 500 : mix(-90, fx + 30, ease(t, 27.1, 28.2))
  pointer(c, x, fy + 27 + Math.sin(t * 3) * 12, 1.55, ramp(t, left ? 25.65 : 29.55, left ? 26.2 : 30))
}
function project(v) {
  v.project(camera)
  return [(v.x + 1) * 960, (1 - v.y) * 540]
}
function screens(t) {
  const wide = t < 4 || t >= 46
  const shots = [
    [0, -310, 165, 2880],
    [3.25, 0, 125, 3630],
    [4, 0, 125, 3630],
    [5.12, -610, 320, 1830],
    [6.7, -610, 320, 1740],
    [8.22, -494, -404, 1530],
    [9.8, -494, -404, 1480],
    [10.57, -104, -133, 2580],
    [11.48, 610, 210, 2040],
    [14, 610, 210, 1890],
    [15.7, 610, 210, 1990],
    [16.8, 0, -180, 2830],
    [17.83, -494, -404, 1540],
    [20, -494, -404, 1440],
    [23, -610, 320, 1870],
    [26, -610, 320, 1790],
    [27, -28, 152, 2970],
    [28.2, 610, 210, 2150],
    [31, 610, 210, 1980],
    [46, 0, 110, 3660],
    [50, 0, 110, 3990],
  ]
  const value = (k) =>
    track(
      t,
      shots.map((p) => [p[0], p[k]]),
    )
  const x = value(1),
    z = value(3),
    y = value(2) + (wide ? 0 : 55 * ease(t, 4, 5))
  camera.position.set(x + (wide ? 260 : 90) * Math.sin(t * 0.77), y + 60, z)
  camera.lookAt(x, y, 0)
  devices.forEach(({ g, c, texture, screen }, i) => {
    const [cx, cy, s] = layout[i]
    g.position.set(cx, cy, 0)
    g.scale.setScalar(s)
    screen.material.color.setScalar(0.02 + 0.98 * ease(t, 0.08 + i * 0.39, 0.94 + i * 0.39))
    if (t >= 23 && t < 31) shelf(c, i, t)
    else work(c, i, t >= 46 ? 13.86 : t)
    texture.needsUpdate = true
  })
  renderer.render(scene, camera)
  out.drawImage(renderer.domElement, 0, 0)
  if (t < 20) cross(t)
  if (t >= 46) {
    const pts = layout.map(([x, y]) => project(new T.Vector3(x, y, 0)))
    for (let i = 0; i < 3; i++) {
      const [x, y] = pts[i],
        [X, Y] = pts[(i + 1) % 3]
      out.beginPath()
      out.moveTo(x, y)
      out.lineTo(X, Y)
      out.strokeStyle = '#beecffbd'
      out.lineWidth = 3
      out.stroke()
      const k = (t * 0.61 + i * 0.28) % 1
      dot(out, mix(x, X, k), mix(y, Y, k), 8, white)
      dot(out, x, y, 14, white)
    }
  }
}
function nativeDetail(image, cx, cy, w) {
  const h = (w * image.height) / image.width
  out.save()
  out.translate(cx, cy)
  shadow(out, 0.32, 64)
  box(out, -w / 2, -h / 2, w, h, 34, '#141822')
  out.shadowColor = 'transparent'
  out.clip()
  out.drawImage(image, -w / 2, -h / 2, w, h)
  out.restore()
}
function application(t) {
  const a = ease(t, 34, 34.72),
    w = 1580 + (t - 31) * 30
  out.save()
  out.globalAlpha = 1 - a * 0.88
  nativeDetail(apps, 960, 609, w)
  out.restore()
  const x = 960 - w * 0.4
  if (a > 0) {
    out.save()
    out.globalAlpha = a
    out.translate(mix(x, 960, a), mix(580, 610, a))
    out.scale(0.06 + 0.94 * a, 0.06 + 0.94 * a)
    panel(out, -594, -402, 1188, 804, '潮汐.png    ·    Mac mini')
    out.drawImage(art[0], -570, -328, 1140, 712)
    out.restore()
  }
  pointer(
    out,
    track(t, [
      [31, 1310],
      [33.7, x],
      [34, x],
      [35, 984],
      [38.6, 1358],
    ]),
    track(t, [
      [31, 826],
      [33.7, 578],
      [34, 578],
      [36, 633],
      [38.6, 765],
    ]),
    1.17,
    ramp(t, 34, 34.52),
  )
}
function sound(t) {
  const k = ease(t, 39, 41),
    w = 1500 + k * 160 + (t - 41) * 10
  nativeDetail(mic, 960, 608, w)
  for (let i = 0; i < 2; i++) {
    const f = (t * 1.27 + i * 0.43) % 1
    const x = 960 + w * ((i ? 0.149 : -0.35) + f * 0.203)
    dot(out, x, 608 - w * 0.044, 6, i ? '#42df96' : '#67baff')
  }
}
const captions = [
  [0, '三台电脑，一套键鼠。'],
  [4.3, '在这台写代码。'],
  [7.3, '向下一滑，接着出牌。'],
  [10.5, '移到右边，边看边写。'],
  [14, '在 Mac 上复制。'],
  [16.6, '到 Windows 粘贴。'],
  [20, '打开剪贴板，找回刚才的图片。'],
  [23, '放进暂存抽屉。'],
  [27, '在另一台电脑上取出。'],
  [31, '打开另一台 Mac 上的「预览」。'],
  [34.8, '应用在那边运行，窗口就在眼前。'],
  [39, '共享 MacBook 的麦克风。'],
  [42.25, '在 Mac mini 上开会。'],
  [46, '无需注册。局域网加密直连。'],
  [50, ''],
]
export function draw(t) {
  const stage = t < 20 || (t >= 23 && t < 31) || (t >= 46 && t < 50)
  box(out, 0, 0, W, H, 0, gradient(out, 0, 0, 0, H, '#04070c', '#142439', '#070b11'))
  if (t >= 50) {
    const a = ease(t, 50, 50.66),
      s = 210 + 32 * a
    out.globalAlpha = a
    out.drawImage(icon, 960 - s / 2, 310 - s / 2, s, s)
    label(out, 'DeskFuse', 960, 550 + 35 * (1 - a), 137, white, 720)
    out.globalAlpha = ease(t, 50.35, 51.04)
    label(out, '多台电脑，像一台一样使用。', 960, 714, 62)
    out.globalAlpha = ease(t, 50.95, 51.58)
    label(out, 'macOS    ·    Windows        免费下载', 960, 872, 36, '#9fc6fc', 500)
    out.globalAlpha = 1
    return out.canvas
  }
  if (stage) screens(t)
  else if (t < 23) {
    nativeDetail(history, 960, 604, 1450 + 180 * ease(t, 20, 23))
    pointer(out, mix(930, 433, ease(t, 20.25, 21.5)), 604 + 21 * Math.cos(t * 3), 1.18, ramp(t, 21.5, 22))
  } else if (t < 39) application(t)
  else sound(t)
  const i = captions.findLastIndex(([start]) => t >= start)
  const [start, caption] = captions[i],
    end = captions[i + 1][0]
  const a = ease(t, start, start + 0.34) * (1 - ease(t, end - 0.28, end))
  if (stage) box(out, 0, 0, 1920, 282, 0, gradient(out, 0, 0, 0, 282, '#020508fa', '#040810b8', '#04081000'))
  out.save()
  out.globalAlpha = a
  shadow(out, 0.7, 21)
  label(out, caption, 960, (stage ? 83 : 133) + 15 * (1 - a), stage ? 65 : 72)
  out.restore()
  for (const cut of [20, 23, 31, 39, 46, 50]) {
    const fade = 1 - ease(Math.abs(t - cut), 0, 0.21)
    if (fade > 0) box(out, 0, 0, W, H, 0, 'rgba(4,7,12,' + fade + ')')
  }
  return out.canvas
}
