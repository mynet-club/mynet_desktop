// Package the rounded artwork at taskbar, Explorer and high-DPI sizes.
const fs = require('node:fs')
const path = require('node:path')
const sharp = require(require.resolve('sharp', { paths: [path.resolve(__dirname, '../../mynet_gui')] }))
async function build() {
  const sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
  const source = sharp(path.resolve(__dirname, '../assets/tray-icon.png'))
  const frames = await Promise.all(sizes.map(size => source.clone().resize(size).png().toBuffer()))
  const dir = Buffer.alloc(6 + 16 * sizes.length)
  dir.writeUInt16LE(1, 2)
  dir.writeUInt16LE(sizes.length, 4)
  let offset = dir.length
  frames.forEach((frame, i) => {
    const entry = 6 + i * 16
    dir[entry] = dir[entry + 1] = sizes[i] % 256
    dir.writeUInt16LE(1, entry + 4)
    dir.writeUInt16LE(32, entry + 6)
    dir.writeUInt32LE(frame.length, entry + 8)
    dir.writeUInt32LE(offset, entry + 12)
    offset += frame.length
  })
  fs.writeFileSync(path.resolve(__dirname, '../nsis/app.ico'), Buffer.concat([dir, ...frames]))
}
build().catch(err => { console.error(err); process.exitCode = 1 })
