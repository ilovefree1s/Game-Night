// Local playground: serves the site and runs the game database in-process (no Supabase needed).
//   npm install && npm run dev
//   then open http://localhost:8787/games/<game>/?dev      (add &p=2, &p=3 ... for extra players)
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { readFileSync, readdirSync, existsSync } from 'node:fs';
import { dirname, extname, join, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';
import { PGlite } from '@electric-sql/pglite';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const db = new PGlite();
for (const game of readdirSync(join(root, 'supabase'))) {
  const file = join(root, 'supabase', game, 'install.sql');
  if (existsSync(file)) await db.exec(readFileSync(file, 'utf8'));
}

const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json' };

createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  if (req.method === 'POST' && url.pathname.startsWith('/rpc/')) {
    const fn = url.pathname.slice(5);
    let body = '';
    for await (const chunk of req) body += chunk;
    res.setHeader('content-type', 'application/json');
    try {
      if (!/^[a-z]+_[a-z_]+$/.test(fn)) throw new Error('Unknown function');
      const args = JSON.parse(body || '{}');
      const keys = Object.keys(args).filter((k) => /^p_[a-z_]+$/.test(k));
      const sql = `select public.${fn}(${keys.map((k, i) => `${k} => $${i + 1}`).join(', ')}) as r`;
      const values = keys.map((k) => (args[k] !== null && typeof args[k] === 'object' ? JSON.stringify(args[k]) : args[k]));
      const out = await db.query(sql, values);
      res.end(JSON.stringify({ data: out.rows[0].r }));
    } catch (e) {
      res.end(JSON.stringify({ error: e.message }));
    }
    return;
  }
  // Test-only: lets a test put the local, in-memory database into a particular situation.
  if (req.method === 'POST' && url.pathname === '/sql') {
    let body = '';
    for await (const chunk of req) body += chunk;
    res.setHeader('content-type', 'application/json');
    try { const out = await db.query(body); res.end(JSON.stringify({ rows: out.rows })); } catch (e) { res.end(JSON.stringify({ error: e.message })); }
    return;
  }
  let path = normalize(decodeURIComponent(url.pathname));
  if (path.endsWith('/')) path += 'index.html';
  try {
    const data = await readFile(join(root, path));
    const type = types[extname(path)] || (extname(path) === '.mp3' ? 'audio/mpeg' : 'application/octet-stream');
    const m = /^bytes=(\d*)-(\d*)$/.exec(req.headers.range || '');
    if (m) {                                     // byte ranges, like GitHub Pages, so audio can be skipped ahead
      const start = m[1] ? +m[1] : Math.max(0, data.length - +m[2]); const end = m[1] && m[2] ? Math.min(+m[2], data.length - 1) : data.length - 1;
      res.writeHead(206, { 'content-type': type, 'cache-control': 'no-store', 'accept-ranges': 'bytes', 'content-range': `bytes ${start}-${end}/${data.length}`, 'content-length': end - start + 1 });
      res.end(data.subarray(start, end + 1)); return;
    }
    res.writeHead(200, { 'content-type': type, 'cache-control': 'no-store', 'accept-ranges': 'bytes' });
    res.end(data);
  } catch {
    res.writeHead(404); res.end('Not found');
  }
}).listen(8787, () => console.log('Game Night dev server: http://localhost:8787/games/over-or-under/?dev'));
