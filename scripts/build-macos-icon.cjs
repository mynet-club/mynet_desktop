// Run from the workspace with mynet_gui's locked sharp dependency installed.
const fs = require('node:fs')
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
}
build().catch(err => { console.error(err); process.exitCode = 1 })
