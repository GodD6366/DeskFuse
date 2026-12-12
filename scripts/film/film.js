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
// Every element, including both application marks, is drawn from geometry.
function brand(c, x, y, size) {
  c.save()
  c.translate(x - size / 2, y - size / 2)
  c.scale(size / 240, size / 240)
  box(c, 0, 0, 240, 240, 52, gradient(c, 0, 0, 0, 240, '#fffcf9', '#eae8e4'))
  for (const [left, top, w, h, hot] of [
    [20, 68, 97, 60, true],
    [121, 77, 97, 60, false],
    [41, 132, 76, 50, false],
  ]) {
    box(c, left, top + 4, w, h, 8, '#00000012')
    box(
      c,
      left,
      top,
      w,
      h,
      8,
      gradient(c, 0, top, 0, top + h, ...(hot ? ['#ff854f', '#ed4818'] : ['#43474e', '#17191e'])),
    )
    box(c, left + 4, top + 1, w - 8, 4, 2, '#ffffff19')
  }
  c.restore()
}

function clipboard(t) {
  const selected = ease(t, 21.45, 21.72)
  out.save()
  out.translate(960, 607)
  const scale = 0.94 + 0.08 * ease(t, 20, 23)
  out.scale(scale, scale)
  shadow(out, 0.45, 65)
  box(out, -733, -321, 1466, 642, 38, '#f2f5fa')
  out.shadowColor = 'transparent'
  label(out, '剪贴板历史', -674, -247, 42, ink, 650, 'left')
  label(out, '图片     文本     文件', 670, -246, 30, '#617087', 500, 'right')
  const texts = ['潮汐海报', '周五 14:00  设计评审', '海面之上']
  for (let i = 0; i < 3; i++) {
    const y = -176 + 143 * i
    const active = t >= 21.5 ? i === 0 : i === 1
    box(out, -680, y, 602, 123, 19, active ? '#dbeaff' : white)
    if (active) {
      out.strokeStyle = blue
      out.lineWidth = 3
      out.stroke()
    }
    if (i === 0) out.drawImage(art[0], -656, y + 20, 130, 82)
    else {
      box(out, -656, y + 20, 130, 82, 12, '#f0f4fa')
      label(out, 'Aa', -591, y + 62, 38, '#778599')
    }
    label(out, texts[i], -493, y + 61, 31, ink, 550, 'left')
  }
  box(out, -25, -176, 700, 410, 22, white)
  if (selected < 1) {
    label(out, '周五 14:00', 35, -47, 48, ink, 650, 'left')
    label(out, '设计评审', 35, 43, 37, '#57647a', 500, 'left')
  }
  out.globalAlpha = selected
  box(out, -25, -176, 700, 410, 22, white)
  out.drawImage(art[0], 13, -166, 624, 390)
  out.restore()
  pointer(
    out,
    mix(686, 511, ease(t, 20.4, 21.48)),
    mix(641, 499, ease(t, 20.4, 21.48)),
    1.1,
    ramp(t, 21.5, 22),
  )
}
function wechatMark(c, x, y, w) {
  c.save()
  c.translate(x, y)
  c.scale(w / 100, w / 100)
  box(c, -50, -50, 100, 100, 22, gradient(c, 0, -50, 0, 50, '#29df61', '#02b642'))
  for (const [cx, cy, s, dir] of [
    [-9, -7, 1, -1],
    [14, 12, 0.81, 1],
  ]) {
    c.save()
    c.translate(cx, cy)
    c.scale(s, s)
    c.fillStyle = white
    c.beginPath()
    c.ellipse(0, 0, 29, 24, 0, 0, Math.PI * 2)
    c.fill()
    c.beginPath()
    c.moveTo(dir * 18, 15)
    c.lineTo(dir * 20, 28)
    c.lineTo(dir * 7, 21)
    c.fill()
    for (const sign of [-1, 1]) dot(c, sign * 10, -5, 3.1, '#08bf56')
    c.restore()
  }
  c.restore()
}
function chat(t) {
  const sent = ease(t, 37.05, 37.31)
  const reply = '好，就用这张。'
  out.save()
  shadow(out, 0.42, 62)
  box(out, -548, -378, 1096, 756, 25, '#f4f4f4')
  out.shadowColor = 'transparent'
  out.clip()
  box(out, -548, -378, 1096, 74, 0, '#fff')
  for (const [i, color] of ['#ff625b', '#ffbd44', '#29c540'].entries())
    dot(out, -508 + i * 30, -342, 9, color)
  wechatMark(out, -130, -342, 45)
  label(out, '微信  ·  Mac mini', 29, -341, 29, ink, 570)
  box(out, -548, -304, 310, 682, 0, '#e6e7e8')
  box(out, -528, -282, 270, 53, 13, '#dadcde')
  label(out, '搜索', -496, -255, 24, '#78818b', 400, 'left')
  box(out, -548, -204, 310, 107, 0, '#cfd1d3')
  for (const [i, name] of ['潮汐设计组', '文件传输助手', '摄影小组'].entries()) {
    const y = -151 + i * 107
    box(out, -525, y - 31, 62, 62, 12, ['#4474bc', '#12b976', '#b88356'][i])
    label(out, ['潮', '⇅', '光'][i], -494, y, 28)
    label(out, name, -443, y, 25, ink, 530, 'left')
  }
  label(out, '潮汐设计组', -197, -253, 31, ink, 600, 'left')
  box(out, -238, -206, 786, 2, 0, '#dedede')
  box(out, -200, -169, 58, 58, 12, '#4474bc')
  label(out, '林', -171, -140, 26)
  box(out, -118, -169, 312, 66, 14, white)
  label(out, '封面用这张，怎么样？', 38, -135, 27, ink, 450)
  out.drawImage(art[0], -118, -83, 296, 185)
  box(out, -238, 207, 786, 171, 0, white)
  if (sent > 0) {
    out.save()
    out.globalAlpha = sent
    out.translate(0, (1 - sent) * 35)
    box(out, 450, 117, 58, 58, 12, '#45505e')
    label(out, '我', 479, 146, 25)
    box(out, 193, 112, 235, 67, 14, '#95ec69')
    label(out, reply, 310, 146, 27, ink, 450)
    out.restore()
  }
  const typed = t < 37.05 ? reply.slice(0, Math.floor(ramp(t, 35.61, 36.8) * reply.length)) : ''
  label(out, typed, -195, 263, 29, ink, 450, 'left')
  if (t > 35.4 && t < 37.05) box(out, -193 + out.measureText(typed).width, 245, 3, 35, 1, '#10af55')
  box(out, 376, 300, 129, 55, 13, typed ? '#07c160' : '#e6e7e9')
  label(out, '发送', 440, 328, 25, typed ? white : '#888f93', 550)
  out.restore()
}
function application(t) {
  const a = ease(t, 33.45, 34.28)
  const k = ease(t, 31, 32.8)
  out.save()
  out.translate(960, 611)
  out.scale(0.96 + 0.04 * k, 0.96 + 0.04 * k)
  out.globalAlpha = 1 - a
  // The source Mac remains distinct from the local window.
  box(out, -624, -242, 1248, 484, 42, gradient(out, 0, -242, 0, 242, '#31435a', '#182436'))
  label(out, 'Mac mini', 0, -166, 44)
  dot(out, -140, -166, 8, '#63d99c')
  label(out, '远程应用', 0, -102, 28, '#abc4df', 500)
  box(out, -410, -36, 820, 206, 32, '#ffffff12')
  wechatMark(out, -240, 37, 112)
  label(out, '微信', -240, 125, 30)
  box(out, -56, -19, 112, 112, 24, white)
  box(out, -56, -19, 112, 35, 14, '#ffce41')
  for (let j = 0; j < 3; j++) box(out, -38, 33 + j * 17, 76, 3, 1, '#c7c9ce')
  label(out, '备忘录', 0, 125, 30)
  box(out, 184, -19, 112, 112, 24, white)
  label(out, '周五', 240, 4, 23, '#fc4a44')
  label(out, '12', 240, 54, 58, ink, 450)
  label(out, '日历', 240, 125, 30)
  out.restore()
  if (a > 0) {
    out.save()
    out.globalAlpha = a
    out.translate(-5, 218)
    out.scale(0.82, 0.82)
    documentDesk(out, 13.9)
    out.restore()
    out.save()
    out.globalAlpha = a
    out.translate(mix(720, 1184, a), mix(648, 612, a))
    out.scale(0.11 + 0.89 * a, 0.11 + 0.89 * a)
    chat(t)
    out.restore()
  }
  const x = track(t, [
    [31, 1370],
    [33.12, 720],
    [33.45, 720],
    [35.4, 1020],
    [36.35, 1090],
    [37.05, 1624],
    [38.9, 1680],
  ])
  const y = track(t, [
    [31, 824],
    [33.12, 648],
    [33.45, 648],
    [35.4, 875],
    [36.35, 875],
    [37.05, 940],
    [38.9, 966],
  ])
  const click = t < 35 ? 33.45 : t < 36 ? 35.4 : 37.05
  pointer(out, x, y, 1.05, ramp(t, click, click + 0.44))
}
function sound(t) {
  const volume = 0.5 + 0.21 * Math.sin(t * 9) + 0.21 * Math.sin(t * 16)
  out.save()
  out.translate(960, 571)
  const zoom = 0.93 + 0.07 * ease(t, 39, 42)
  out.scale(zoom, zoom)
  for (let i = 0; i < 2; i++) {
    const x = i ? 581 : -581
    const color = i ? '#55dea3' : '#68b5fd'
    for (let n = 0; n < 26; n++) {
      const phase = n / 26 - t * 1.2
      const h = 5 + volume * 54 * (0.55 + 0.45 * Math.cos(phase * 6.28)) * Math.sin((n * Math.PI) / 26)
      box(out, (i ? 204 : -452) + 10 * n, -h, 5, h * 2, 2.5, color)
    }
    box(out, x - 138, -89, 276, 178, 15, '#a5b4c4')
    box(out, x - 134, -85, 268, 170, 13, '#121621')
    out.drawImage(art[i * 2], x - 126, -77, 252, 154)
    if (!i) box(out, x - 160, 89, 320, 13, 6, '#c9d2dc')
    else {
      box(out, x - 20, 88, 40, 30, 3, '#abb6c6')
      box(out, x - 68, 116, 136, 7, 3, '#c9d2dc')
    }
    label(out, i ? 'Mac mini' : 'MacBook Pro', x, 194, 41)
    label(out, i ? '接收声音' : '麦克风来源', x, 254, 30, color, 500)
  }
  for (let j = 0; j < 90; j++) {
    out.save()
    out.rotate((j * Math.PI) / 45)
    const v = Math.sin(j * 0.42 + t * 8) * 0.5 + 0.5
    box(out, -2.5, -173 - 28 * v * volume, 5, 25 + 28 * v * volume, 2.5, j < 45 ? '#55dea3' : '#68b5fd')
    out.restore()
  }
  box(out, -28, -73, 56, 94, 28, white)
  out.strokeStyle = white
  out.lineWidth = 8
  out.beginPath()
  out.arc(0, -6, 49, 0, Math.PI)
  out.stroke()
  box(out, -4, 42, 8, 27, 3, white)
  box(out, -28, 68, 56, 8, 4, white)
  dot(out, -125, 255, 8, '#55dea3')
  label(out, '正在传输声音', 20, 255, 36)
  out.restore()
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
  [31, '打开 Mac mini 上的微信。'],
  [34.45, '在 MacBook 上直接回消息。'],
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
    brand(out, 960, 310, s)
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
    clipboard(t)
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
