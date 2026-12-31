export interface MdSpan {
  text: string;
  bold: boolean;
  code: boolean;
  italic: boolean;
  link: boolean;
  href: string;
}

const URL_STOP: string = ' \t\r\n<>"\'`，。；：！？、（）【】《》“”‘’';

function trimUrl(raw: string): string {
  let u: string = raw;
  while (u.length > 0) {
    const last: string = u.charAt(u.length - 1);
    if ('.,;:!?'.indexOf(last) >= 0) {
      u = u.substring(0, u.length - 1);
      continue;
    }
    if (last === ')') {
      let open: number = 0;
      let close: number = 0;
      for (let k: number = 0; k < u.length; k++) {
        if (u.charAt(k) === '(') {
          open++;
        } else if (u.charAt(k) === ')') {
          close++;
        }
      }
      if (close > open) {
        u = u.substring(0, u.length - 1);
        continue;
      }
    }
    break;
  }
  return u;
}

function findBareUrl(src: string, i: number): string {
  const rest: string = src.substring(i).toLowerCase();
  if (!rest.startsWith('http://') && !rest.startsWith('https://') && !rest.startsWith('devweb://')) {
    return '';
  }
  let end: number = i;
  while (end < src.length && URL_STOP.indexOf(src.charAt(end)) < 0) {
    end++;
  }
  return trimUrl(src.substring(i, end));
}

function pushSpan(spans: MdSpan[], text: string, bold: boolean, code: boolean, link: boolean, href: string): void {
  spans.push({ text: text, bold: bold, code: code, italic: false, link: link, href: href });
}

export interface MdBlock {
  kind: string;
  spans: MdSpan[];
  text: string;
}

function inline(src: string): MdSpan[] {
  const spans: MdSpan[] = [];
  let buf: string = '';
  let i: number = 0;
  while (i < src.length) {
    const ch: string = src.charAt(i);
    if (ch === '`') {
      const end: number = src.indexOf('`', i + 1);
      if (end > i + 1) {
        if (buf.length > 0) {
          pushSpan(spans, buf, false, false, false, '');
          buf = '';
        }
        const inner: string = src.substring(i + 1, end);
        const innerUrl: string = findBareUrl(inner, 0);
        if (innerUrl.length > 0 && innerUrl.length === inner.length) {
          pushSpan(spans, inner, false, false, true, inner);
        } else {
          pushSpan(spans, inner, false, true, false, '');
        }
        i = end + 1;
        continue;
      }
    }
    if (ch === '*' && src.charAt(i + 1) === '*') {
      const end: number = src.indexOf('**', i + 2);
      if (end > i + 1) {
        if (buf.length > 0) {
          pushSpan(spans, buf, false, false, false, '');
          buf = '';
        }
        pushSpan(spans, src.substring(i + 2, end), true, false, false, '');
        i = end + 2;
        continue;
      }
    }
    if (ch === '[') {
      const mid: number = src.indexOf('](', i + 1);
      if (mid > i) {
        const end: number = src.indexOf(')', mid + 2);
        if (end > mid + 2) {
          if (buf.length > 0) {
            pushSpan(spans, buf, false, false, false, '');
            buf = '';
          }
          pushSpan(spans, src.substring(i + 1, mid), false, false, true, src.substring(mid + 2, end));
          i = end + 1;
          continue;
        }
      }
    }
    const h0: string = ch.toLowerCase();
    if (h0 === 'h' || h0 === 'd') {
      const u: string = findBareUrl(src, i);
      if (u.length > 0) {
        if (buf.length > 0) {
          pushSpan(spans, buf, false, false, false, '');
          buf = '';
        }
        pushSpan(spans, u, false, false, true, u);
        i += u.length;
        continue;
      }
    }
    buf += ch;
    i++;
  }
  if (buf.length > 0) {
    pushSpan(spans, buf, false, false, false, '');
  }
  return spans;
}

export function parseMd(srcIn: string): MdBlock[] {
  const src: string = srcIn.replace(/\r\n?/g, '\n');
  const lines: string[] = src.split('\n');
  const blocks: MdBlock[] = [];
  let i: number = 0;
  while (i < lines.length) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    if (trimmed.length === 0) {
      i++;
      continue;
    }
    if (trimmed.startsWith('```')) {
      const buf: string[] = [];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith('```')) {
        buf.push(lines[i]);
        i++;
      }
      if (i < lines.length) {
        i++;
      }
      blocks.push({ kind: 'code', spans: [], text: buf.join('\n') });
      continue;
    }
    const hm: RegExpMatchArray | null = line.match(/^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/);
    if (hm !== null) {
      const lv: number = hm[1].length;
      let kind: string = 'h3';
      if (lv === 1) {
        kind = 'h1';
      } else if (lv === 2) {
        kind = 'h2';
      }
      blocks.push({ kind: kind, spans: inline(hm[2]), text: '' });
      i++;
      continue;
    }
    if (/^\s*(?:-{3,}|\*{3,}|_{3,})\s*$/.test(line)) {
      blocks.push({ kind: 'hr', spans: [], text: '' });
      i++;
      continue;
    }
    if (line.includes('|') && i + 1 < lines.length &&
      /^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?\s*$/.test(lines[i + 1])) {
      const buf: string[] = [lines[i], lines[i + 1]];
      i += 2;
      while (i < lines.length && lines[i].includes('|') && lines[i].trim().length > 0) {
        buf.push(lines[i]);
        i++;
      }
      blocks.push({ kind: 'code', spans: [], text: buf.join('\n') });
      continue;
    }
    const qm: RegExpMatchArray | null = line.match(/^\s*>\s?(.*)$/);
    if (qm !== null) {
      blocks.push({ kind: 'quote', spans: inline(qm[1]), text: '' });
      i++;
      continue;
    }
    const lm: RegExpMatchArray | null = line.match(/^\s*[-*+•]\s+(.*)$/);
    if (lm !== null) {
      blocks.push({ kind: 'li', spans: inline(lm[1]), text: '' });
      i++;
      continue;
    }
    const om: RegExpMatchArray | null = line.match(/^\s*\d+[.)]\s+(.*)$/);
    if (om !== null) {
      blocks.push({ kind: 'li', spans: inline(om[1]), text: '' });
      i++;
      continue;
    }
    blocks.push({ kind: 'p', spans: inline(line), text: '' });
    i++;
  }
  return blocks;
}
