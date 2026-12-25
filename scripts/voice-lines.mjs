// Builds games/station-zero/voice/lines.json: every line the Station Zero voices can say, with every color, code,
// item, bay and number filled in, and the file name each recording should be saved as.
// Run: node scripts/voice-lines.mjs
import { readFileSync, writeFileSync } from 'node:fs';
const app = readFileSync(new URL('../games/station-zero/app.js', import.meta.url), 'utf8');
const body = app.slice(app.indexOf('  const ITEM = '), app.indexOf('  const lineOf = '));
const cap = (s) => (s ? s[0].toUpperCase() + s.slice(1) : s);
const { LINES } = new Function('cap', body + '; return { LINES };')(cap);

// The same file-name rule the game uses (games/station-zero/voice-files.js): words → dashes, plus a short hash.
export function fileOf(voice, text) {
  let h = 5381; for (const c of text) h = ((h * 33) ^ c.codePointAt(0)) >>> 0;
  const slug = text.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 48).replace(/-$/, '');
  return `${voice}/${slug}-${h.toString(36).slice(0, 5)}.mp3`;
}

const C = ['red', 'yellow', 'green', 'blue'];
const CARDS = ['red', 'blue', 'yellow'];
const AVD = ['negatron', 'disruptor', 'decoder'];
const ITEMS = ['card:red', 'card:blue', 'card:yellow', 'card:green', 'probe', 'negatron', 'disruptor', 'decoder'];
const LOSE = ['card:red', 'card:blue', 'card:yellow', 'probe', 'negatron', 'disruptor', 'decoder'];
const N = [1, 2, 3];
const MIN = [35, 30, 25, 20, 15, 10, 5, 4, 3, 2, 1];
const CODES = ['00', '01', '02', '10', '11', '12', '20', '21', '22'];
const PIECES = ['commando', 'probe'];
const VOICE = { attack: 'station', attack_hit: 'station', attack_miss: 'station', battle: 'virus', battle_miss: 'virus', breach: 'virus', breach_blocked: 'virus', breach_hit: 'virus', code: 'station', denied: 'station', escaped: 'station', found_avd: 'station', found_card: 'station', found_probe: 'station', gave: 'station', lose: 'virus', nothing: 'station', probe_destroyed: 'virus', rescued: 'station', shutdown: 'virus', start: 'station', still_trapped: 'station', taunt_knows: 'virus', teleport_trap: 'virus', teleported: 'station', time: 'virus', trapped: 'virus', turn: 'station', win: 'virus', wrong_code: 'station' };
const pairs = C.flatMap((a) => C.filter((b) => b !== a).map((b) => [a, b]));
const D = {
  start: C.map((color) => ({ color })), turn: C.map((color) => ({ color })),
  denied: [{}], wrong_code: [{}], nothing: [{}], found_probe: [{}], breach_blocked: [{}], attack_miss: [{}], battle: [{}], battle_miss: [{}], lose: [{}],
  found_card: CARDS.map((card) => ({ card })), found_avd: AVD.map((avd) => ({ avd })),
  code: CODES.map((code) => ({ code })),
  taunt_knows: C.map((color) => ({ color })), trapped: [{}], still_trapped: C.map((color) => ({ color })), escaped: C.map((color) => ({ color })),
  teleport_trap: C.map((bay) => ({ bay })), teleported: C.map((bay) => ({ bay })),
  gave: pairs.flatMap(([from, to]) => ITEMS.map((item) => ({ from, to, item }))),
  rescued: pairs.flatMap(([color, by]) => PIECES.map((piece) => ({ color, by, piece }))),
  breach: N.map((n) => ({ n })),
  breach_hit: [...C.map((bay) => ({ lost: 'teleport', bay })), ...LOSE.map((lost) => ({ lost }))],
  attack: pairs.flatMap(([attacker, color]) => PIECES.flatMap((piece) => N.map((n) => ({ attacker, color, piece, n })))),
  attack_hit: C.flatMap((color) => [{ result: 'probe', color }, ...C.map((bay) => ({ result: 'teleport', color, bay })),
    ...LOSE.map((item) => ({ result: 'steal', item, color })), ...LOSE.map((item) => ({ result: 'destroy', item, color }))]),
  time: MIN.map((minutes) => ({ minutes })), shutdown: C.map((sector) => ({ sector })),
  probe_destroyed: C.map((color) => ({ color })), win: C.map((color) => ({ color })),
};
const missing = Object.keys(LINES).filter((k) => !D[k]); if (missing.length) throw new Error('No values for: ' + missing);
const seen = new Map();
for (const [kind, list] of Object.entries(D)) for (const d of list) {
  const voice = VOICE[kind]; const text = LINES[kind](d); const file = fileOf(voice, text);
  if (!seen.has(file)) seen.set(file, { file, voice, kind, text });
}
const lines = [...seen.values()];
for (let i = 1; i <= 3; i++) lines.push({ file: `virus/laugh-${i}.mp3`, voice: 'virus', kind: 'laugh', text: '(evil robot laugh, 2 to 3 seconds, no words)' });
writeFileSync(new URL('../games/station-zero/voice/lines.json', import.meta.url), JSON.stringify({
  note: 'Every line Station Zero can say. Save each recording as games/station-zero/voice/<file>. Built by scripts/voice-lines.mjs.',
  voices: {
    station: 'The station computer: calm, clear, a little cold. Female or neutral announcer, like a spaceship PA. Even pace.',
    virus: 'The virus that took over the station: a menacing robotic villain. Gloating, theatrical, a little glitchy and metallic. Draws out "human". Shouts the urgent bits.',
  },
  count: lines.length, lines,
}, null, 1));
const by = lines.reduce((m, l) => ((m[l.voice] = (m[l.voice] || 0) + 1), m), {});
console.log('lines:', lines.length, by);
