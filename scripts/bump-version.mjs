// Bumps the site version by 0.01 everywhere it lives: version.json, shared/update.js and the home page label.
// It also stamps ?v=<version> onto every script and style the pages load, so phones never reuse old saved files.
// Usage: node scripts/bump-version.mjs
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
const cur = JSON.parse(readFileSync('version.json', 'utf8')).version;
const next = (Math.round(parseFloat(cur) * 100) + 1) / 100;
const v = next.toFixed(2);
const sub = (file, from, to) => { const s = readFileSync(file, 'utf8'); if (!s.includes(from)) throw new Error(`${file}: "${from}" not found`); writeFileSync(file, s.replace(from, to)); };
sub('version.json', `"${cur}"`, `"${v}"`);
sub('shared/update.js', `const BUILD = '${cur}';`, `const BUILD = '${v}';`);
sub('index.html', `aria-label="Version ${cur}">v${cur}`, `aria-label="Version ${v}">v${v}`);
const pages = ['index.html', ...readdirSync('games').map((g) => `games/${g}/index.html`)].filter((f) => existsSync(f));
let n = 0;
for (const f of pages) {
  const s = readFileSync(f, 'utf8');
  writeFileSync(f, s.replace(/((?:src|href)=")(?!https?:)([^"?]+\.(?:js|css))(?:\?v=[^"]*)?"/g, (m, a, file) => { n++; return `${a}${file}?v=${v}"`; }));
}
console.log(`v${cur} -> v${v}, ${n} files stamped on ${pages.length} pages`);
