import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';

export interface SseCallback {
  onEvent: (event: string, data: string) => void;
  onClosed: (reason: string) => void;
}

// 基于 http.requestInStream 的极简 SSE 客户端（text/event-stream）。
// 只解析 event/id/data 行，忽略以 ':' 开头的注释心跳。
export class SseClient {
  private req: http.HttpRequest | null = null;
  private stopped: boolean = false;
  private started: boolean = false;
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private buf: string = '';
  private cb: SseCallback | null = null;
  private lastDataAt: number = 0;
  private watchdog: number = -1;

  start(url: string, cb: SseCallback): void {
    if (this.started) {
      return;
    }
    this.started = true;
    this.cb = cb;
    this.lastDataAt = Date.now();
    // 心跳看门狗：桥每 10s 会发一条心跳（注释行），超过 30s 没收到任何字节说明连接已半开/僵死，主动断开重连
    this.watchdog = setInterval(() => {
      if (!this.stopped && Date.now() - this.lastDataAt > 30000) {
        hilog.warn(0x0000, 'CDW', 'sse watchdog: no data for >30s, closing');
        this.finish('stale');
      }
    }, 5000);
    const req = http.createHttp();
    this.req = req;
    req.on('dataReceive', (chunk: ArrayBuffer) => {
      if (this.stopped) {
        return;
      }
      this.lastDataAt = Date.now();
      try {
        const opts: util.DecodeWithStreamOptions = { stream: true };
        const text: string = this.decoder.decodeWithStream(new Uint8Array(chunk), opts);
        this.feed(text);
      } catch (e) {
        // 解码失败：忽略该块
      }
    });
    req.on('dataEnd', () => {
      this.finish('end');
    });
    const header: Record<string, string> = {
      'Accept': 'text/event-stream',
      'Cache-Control': 'no-cache'
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: header,
      connectTimeout: 15000,
      readTimeout: 0
    };
    req.requestInStream(url, options).then((code: number) => {
      hilog.info(0x0000, 'CDW', 'sse finished code=%{public}d', code);
      if (code !== 200) {
        this.finish('http' + code.toString());
      }
    }).catch((err: BusinessError) => {
      if (!this.stopped) {
        hilog.warn(0x0000, 'CDW', 'sse error code=%{public}d msg=%{public}s', err.code, err.message ?? '');
      }
      this.finish('err' + err.code.toString());
    });
  }

  stop(): void {
    if (this.stopped) {
      return;
    }
    this.stopped = true;
    this.cb = null;
    if (this.watchdog >= 0) {
      clearInterval(this.watchdog);
      this.watchdog = -1;
    }
    const req = this.req;
    this.req = null;
    if (req !== null) {
      try {
        req.off('dataReceive');
        req.off('dataEnd');
      } catch (e) {
        // 忽略
      }
      try {
        req.destroy();
      } catch (e) {
        // 忽略
      }
    }
  }

  private finish(reason: string): void {
    if (this.stopped) {
      return;
    }
    this.stopped = true;
    if (this.watchdog >= 0) {
      clearInterval(this.watchdog);
      this.watchdog = -1;
    }
    this.req = null;
    const cb = this.cb;
    this.cb = null;
    if (cb !== null) {
      cb.onClosed(reason);
    }
  }

  private feed(text: string): void {
    this.buf += text;
    while (true) {
      const idx: number = this.buf.indexOf('\n\n');
      if (idx < 0) {
        break;
      }
      const block: string = this.buf.substring(0, idx);
      this.buf = this.buf.substring(idx + 2);
      this.dispatch(block);
    }
  }

  private dispatch(block: string): void {
    if (block.length === 0 || this.cb === null) {
      return;
    }
    const lines: string[] = block.split('\n');
    let ev: string = 'message';
    let data: string = '';
    let hasData: boolean = false;
    for (const raw of lines) {
      const line: string = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
      if (line.length === 0 || line.startsWith(':')) {
        continue;
      }
      if (line.startsWith('event:')) {
        ev = line.substring(6).trim();
      } else if (line.startsWith('data:')) {
        let d: string = line.substring(5);
        if (d.startsWith(' ')) {
          d = d.substring(1);
        }
        data += (hasData ? '\n' : '') + d;
        hasData = true;
      }
    }
    if (hasData && this.cb !== null) {
      this.cb.onEvent(ev, data);
    }
  }
}
