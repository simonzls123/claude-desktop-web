// 轻量运行诊断：记录推送/同步状态与最近事件，供设置页展示（方便排查连接问题）。
export class Diag {
  static listPushOn: boolean = false;
  static chatActive: boolean = false;
  static chatPushOn: boolean = false;
  static lastListSyncAt: number = 0;
  static lastSyncAt: number = 0;
  static events: string[] = [];

  static pad(n: number): string {
    return n < 10 ? '0' + n.toString() : n.toString();
  }

  static clock(): string {
    const d: Date = new Date();
    return Diag.pad(d.getHours()) + ':' + Diag.pad(d.getMinutes()) + ':' + Diag.pad(d.getSeconds());
  }

  static note(msg: string): void {
    Diag.events.push(Diag.clock() + ' ' + msg);
    if (Diag.events.length > 10) {
      Diag.events.shift();
    }
  }

  private static ago(t: number): string {
    if (t <= 0) {
      return '尚未同步';
    }
    const s: number = Math.floor((Date.now() - t) / 1000);
    if (s < 5) {
      return '刚刚';
    }
    if (s < 60) {
      return s.toString() + ' 秒前';
    }
    return Math.floor(s / 60).toString() + ' 分钟前';
  }

  static snapshot(base: string): string {
    const lines: string[] = [];
    lines.push('服务器: ' + (base.length > 0 ? base : '（未设置）'));
    lines.push('列表推送: ' + (Diag.listPushOn ? '在线（SSE）' : '轮询兜底（5s）') +
      ' · 最近同步 ' + Diag.ago(Diag.lastListSyncAt));
    if (Diag.chatActive) {
      lines.push('聊天推送: ' + (Diag.chatPushOn ? '在线（SSE）' : '重连中，轮询兜底（0.9s）') +
        ' · 最近同步 ' + Diag.ago(Diag.lastSyncAt));
    } else {
      lines.push('聊天推送: 未打开会话');
    }
    lines.push('最近事件:');
    if (Diag.events.length === 0) {
      lines.push(' · 无异常');
    } else {
      for (const e of Diag.events) {
        lines.push(' · ' + e);
      }
    }
    return lines.join('\n');
  }
}
