// Bumps the site version by 0.01 everywhere it lives: version.json, shared/update.js and the home page label.
// It also stamps ?v=<version> onto every script and style the pages load, so phones never reuse old saved files.
// There are two numbers. "show" is the one people see (it went back to 1.01 on Dec 29, 2026). "version" is hidden and must only
// ever go up, because phones update when it's higher than the one they have.
// Usage: node scripts/bump-version.mjs            (or give the number to show: node scripts/bump-version.mjs 1.01)
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
const now = JSON.parse(readFileSync('version.json', 'utf8')); const cur = now.version; const was = now.show || cur;
const up = (x) => ((Math.round(parseFloat(x) * 100) + 1) / 100).toFixed(2);
const v = up(cur); const show = process.argv[2] || up(was);
if (!/^\d+\.\d\d$/.test(show)) throw new Error('The number to show looks like 1.01');
const sub = (file, from, to) => { const s = readFileSync(file, 'utf8'); if (!s.includes(from)) throw new Error(`${file}: "${from}" not found`); writeFileSync(file, s.replace(from, to)); };
writeFileSync('version.json', `{ "version": "${v}", "show": "${show}" }\n`);
sub('shared/update.js', `const BUILD = '${cur}';`, `const BUILD = '${v}';`);
sub('index.html', `aria-label="Version ${was}">v${was}`, `aria-label="Version ${show}">v${show}`);
const pages = ['index.html', ...readdirSync('games').map((g) => `games/${g}/index.html`)].filter((f) => existsSync(f));
let n = 0;
for (const f of pages) {
  const s = readFileSync(f, 'utf8');
  writeFileSync(f, s.replace(/((?:src|href)=")(?!https?:)([^"?]+\.(?:js|css))(?:\?v=[^"]*)?"/g, (m, a, file) => { n++; return `${a}${file}?v=${v}"`; }));
}
console.log(`shows v${was} -> v${show} (hidden ${cur} -> ${v}), ${n} files stamped on ${pages.length} pages`);
