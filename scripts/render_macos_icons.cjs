// Renders the macOS AppIcon PNGs from the repo SVG at build time, so the
// binary icons do not need to be committed. Requires the `sharp` package
// (installed by the CI workflow into a temp dir; see .github/workflows/macos.yml).
const fs = require('fs');
const path = require('path');
const sharp = require('sharp');

const root = path.join(__dirname, '..');
const svg = fs.readFileSync(path.join(root, 'images/icon/adaptive_fg.svg'));
const outDir = path.join(
  root,
  'macos/Runner/Assets.xcassets/AppIcon.appiconset',
);
fs.mkdirSync(outDir, { recursive: true });

(async () => {
  for (const size of [16, 32, 64, 128, 256, 512, 1024]) {
    const out = path.join(outDir, `app_icon_${size}.png`);
    await sharp(svg, { density: 300 }).resize(size, size).png().toFile(out);
    console.log('wrote', out);
  }
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
