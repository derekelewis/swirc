// node shot.js <screen.ansi> <out.png>: a picture of what `tmux capture-pane -p -e -N` printed.
const fs = require('fs');
const { chromium } = require('playwright');

const BASE = ['#000000', '#cd3131', '#0dbc79', '#c5a90b', '#2458c5', '#bc3fbc', '#11a8cd', '#d5d5d5',
  '#7a7a7a', '#f14c4c', '#23d18b', '#f5f543', '#5a9bff', '#d670d6', '#29d8f0', '#ffffff'];

function palette(n) {
  if (n < 16) return BASE[n];
  if (n >= 232) return `rgb(${Array(3).fill(8 + (n - 232) * 10)})`;
  const level = (v) => (v ? 55 + v * 40 : 0);
  n -= 16;
  return `rgb(${[Math.floor(n / 36), Math.floor(n / 6) % 6, n % 6].map(level)})`;
}

let style = {};

function apply(codes) {
  for (let i = 0; i < codes.length; i++) {
    const c = codes[i];
    const color = c >= 40 && c !== 90 && !(c > 90 && c < 98) ? 'bg' : 'fg';
    if (c === 0) style = {};
    else if (c === 1) style.bold = true;
    else if (c === 2) style.dim = true;
    else if (c === 3) style.italic = true;
    else if (c === 4) style.underline = true;
    else if (c === 7) style.reverse = true;
    else if (c === 9) style.strike = true;
    else if (c === 22) style.bold = style.dim = false;
    else if (c === 23) style.italic = false;
    else if (c === 24) style.underline = false;
    else if (c === 27) style.reverse = false;
    else if (c === 29) style.strike = false;
    else if (c === 38 || c === 48) {
      if (codes[i + 1] === 5) { style[color] = palette(codes[i + 2]); i += 2; }
      else { style[color] = `rgb(${codes.slice(i + 2, i + 5)})`; i += 4; }
    } else if (c === 39 || c === 49) delete style[color];
    else if (c >= 90) style[color] = BASE[(c % 10) + 8];
    else if (c >= 30) style[color] = BASE[c % 10];
  }
}

function css() {
  let [fg, bg] = [style.fg || '#d5d5d5', style.bg || '#101010'];
  if (style.reverse) [fg, bg] = [bg, fg];
  const line = [style.underline && 'underline', style.strike && 'line-through'].filter(Boolean).join(' ');
  return `color:${fg};background:${bg};` + (style.bold ? 'font-weight:bold;' : '') + (style.dim ? 'opacity:.6;' : '')
    + (style.italic ? 'font-style:italic;' : '') + (line ? `text-decoration:${line};` : '');
}

const escape = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');
// Characters the main font may lack get a box of the right width, so columns stay lined up.
const WIDE = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60]|\p{Emoji_Presentation}/u;
const cells = (s) => [...new Intl.Segmenter().segment(s)].map(({ segment: g }) =>
  g < '\u2000' ? escape(g) : `<i style="width:${WIDE.test(g) ? 2 : 1}ch">${escape(g)}</i>`).join('');

const [input, out] = process.argv.slice(2);
const html = fs.readFileSync(input, 'utf8').replace(/\n$/, '').split('\n').map((row) =>
  '<div>' + row.split(/\x1b\[([\d;]*)m/).map((part, i) => {
    if (i % 2) { apply(part.split(';').map(Number)); return ''; }
    return part && `<span style="${css()}">${cells(part)}</span>`;
  }).join('') + '&#8203;</div>').join('');

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ deviceScaleFactor: 2, viewport: { width: 2000, height: 1200 } });
  await page.setContent(`<style>
    pre { display: inline-block; margin: 0; padding: 8px; background: #101010; font: 14px/18px "DejaVu Sans Mono", monospace }
    div { height: 18px; white-space: pre } span { display: inline-block; height: 18px; vertical-align: top }
    i { display: inline-block; font-style: inherit; height: 18px; overflow: hidden; vertical-align: top }
    </style><pre>${html}</pre>`);
  await page.locator('pre').screenshot({ path: out });
  await browser.close();
})();
