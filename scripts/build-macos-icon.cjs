// Run from the workspace with mynet_gui's locked sharp dependency installed.
const { execFileSync } = require('node:child_process')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const sharp = require(require.resolve('sharp', { paths: [path.resolve(__dirname, '../../mynet_gui')] }))
const assets = path.resolve(__dirname, '../assets')
const sizes = { icp4: 16, icp5: 32, ic11: 32, ic12: 64, ic07: 128, ic08: 256, ic13: 256, ic09: 512, ic14: 512, ic10: 1024 }

function chunk(type, data) {
  const header = Buffer.alloc(8)
  header.write(type, 0, 'ascii')
  header.writeUInt32BE(8 + data.length, 4)
  return Buffer.concat([header, data])
}

function buildAssetsCar() {
  if (process.platform !== 'darwin') {
    console.warn('Skipping Assets.car build on non-macOS host (keep committed assets/Assets.car).')
    return
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'mynet-icon-'))
  try {
    const iconBundle = path.join(tmp, 'AppIcon.icon')
    const outDir = path.join(tmp, 'out')
    fs.mkdirSync(path.join(iconBundle, 'Assets'), { recursive: true })
    fs.mkdirSync(outDir, { recursive: true })
    fs.copyFileSync(path.join(assets, 'icon.png'), path.join(iconBundle, 'Assets', 'icon.png'))
    fs.writeFileSync(path.join(iconBundle, 'icon.json'), JSON.stringify({
      fill: { solid: 'srgb:0.05882,0.33333,1.00000,1.00000' },
      groups: [{
        layers: [{ 'image-name': 'icon.png', name: 'icon' }],
        shadow: { kind: 'neutral', opacity: 0.5 },
        translucency: { enabled: true, value: 0.5 },
      }],
      'supported-platforms': { squares: ['macOS'] },
    }, null, 2))
    execFileSync('xcrun', [
      'actool', iconBundle,
      '--compile', outDir,
      '--output-format', 'human-readable-text',
      '--notices', '--warnings', '--errors',
      '--output-partial-info-plist', path.join(outDir, 'partial.plist'),
      '--app-icon', 'AppIcon',
      '--include-all-app-icons',
      '--enable-on-demand-resources', 'NO',
      '--development-region', 'en',
      '--target-device', 'mac',
      '--minimum-deployment-target', '11.0',
      '--platform', 'macosx',
    ], { stdio: 'inherit' })
    fs.copyFileSync(path.join(outDir, 'Assets.car'), path.join(assets, 'Assets.car'))
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
}

async function build() {
  const source = sharp(path.join(assets, 'tray-icon.png'))
  const parts = []
  for (const [type, size] of Object.entries(sizes)) {
    // macOS icon grid: 824pt artwork centered in a 1024pt canvas.
    const pad = Math.round(size * 100 / 1024)
    const png = await source.clone().resize(size - 2 * pad)
      .extend({ top: pad, left: pad, right: pad, bottom: pad, background: '#00000000' })
      .png().toBuffer()
    const pixels = await sharp(png).ensureAlpha().raw().toBuffer()
    const alpha = (x, y) => pixels[4 * (y * size + x) + 3]
    if (alpha(pad, pad) > 64 || alpha(0, size / 2) || alpha(size / 2, size / 2) !== 255) {
      throw Error('Invalid macOS icon shape: ' + type)
    }
    parts.push(chunk(type, png))
  }
  fs.writeFileSync(path.join(assets, 'AppIcon.icns'), chunk('icns', Buffer.concat(parts)))
  buildAssetsCar()
}
build().catch(err => { console.error(err); process.exitCode = 1 })
