import { SessionNode } from '../model/Models';

export function pad2(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

export function fmtTime(ms: number): string {
  if (ms <= 0) {
    return '';
  }
  const d = new Date(ms);
  const now = new Date();
  const diff: number = (now.getTime() - d.getTime()) / 1000;
  if (diff < 60) {
    return '刚刚';
  }
  if (diff < 3600) {
    return Math.floor(diff / 60).toString() + ' 分钟前';
  }
  const hm: string = pad2(d.getHours()) + ':' + pad2(d.getMinutes());
  if (d.toDateString() === now.toDateString()) {
    return hm;
  }
  const y = new Date(now.getTime() - 86400000);
  if (d.toDateString() === y.toDateString()) {
    return '昨天 ' + hm;
  }
  return (d.getMonth() + 1).toString() + '/' + d.getDate().toString() + ' ' + hm;
}

export function statusText(s: string): string {
  if (s === 'working') {
    return '工作中';
  }
  if (s === 'online') {
    return '在线';
  }
  return '离线';
}

export function statusColor(s: string): string {
  if (s === 'working') {
    return '#E0A94F';
  }
  if (s === 'online') {
    return '#6CC08B';
  }
  return '#77736B';
}

export function countNodes(n: SessionNode): number {
  let c: number = 1;
  for (const k of n.children) {
    c += countNodes(k);
  }
  return c;
}

export function countAll(nodes: SessionNode[]): number {
  let c: number = 0;
  for (const n of nodes) {
    c += countNodes(n);
  }
  return c;
}

export function liveCount(nodes: SessionNode[]): number {
  let c: number = 0;
  for (const n of nodes) {
    if (n.status !== 'offline') {
      c++;
    }
    c += liveCount(n.children);
  }
  return c;
}

export function workingCount(nodes: SessionNode[]): number {
  let c: number = 0;
  for (const n of nodes) {
    if (n.status === 'working') {
      c++;
    }
    c += workingCount(n.children);
  }
  return c;
}

export function baseName(p: string): string {
  const t: string = p.replace(/[\\/]+$/, '');
  const parts: string[] = t.split(/[\\/]/);
  if (parts.length === 0) {
    return p;
  }
  return parts[parts.length - 1];
}
