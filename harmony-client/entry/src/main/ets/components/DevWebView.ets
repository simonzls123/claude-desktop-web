import { webview } from '@kit.ArkWeb';
import { Api } from '../model/Api';
import { C_ACCENT, C_BG, C_BORDER, C_MUTED, C_PANEL, C_TEXT } from '../util/Theme';

@Component
export struct DevWebView {
  @Prop port: number = 5173;
  onBack: () => void = () => {};
  @State pageUrl: string = '';
  @State loading: boolean = true;
  @State errText: string = '';
  private controller: webview.WebviewController = new webview.WebviewController();
  private scripts: ScriptItem[] = [];
  private entry: string = '';

  aboutToAppear(): void {
    this.entry = Api.base + '/web/' + this.port.toString() + '/?t=' +
      encodeURIComponent(Api.token) + '&k=' + encodeURIComponent(Api.key);
    this.scripts = [{ script: this.buildShim(), scriptRules: ['*'] }];
  }

  // 注入到页面文档开始处的脚本：把页面发出的 fetch/XHR/WebSocket/EventSource 请求改写到
  // 「当前配置的服务器地址」的 /web/<端口>/ 转发入口（包括同源 /api/... 与 localhost:<其它端口> 的 API 调用）。
  private buildShim(): string {
    const p: string = this.port.toString();
    const tok: string = JSON.stringify(Api.token);
    const key: string = JSON.stringify(Api.key);
    return [
      '(function () {',
      'var PORT = ' + p + ';',
      'var TOKEN = ' + tok + ', KEY = ' + key + ';',
      'if (window.__cdwDevShim) return; window.__cdwDevShim = true;',
      "var AUTH = 't=' + encodeURIComponent(TOKEN) + '&k=' + encodeURIComponent(KEY);",
      "function isLocal(h) { return h === 'localhost' || h === '127.0.0.1' || h === '0.0.0.0' || h === '[::1]' || h === '::1'; }",
      'function okPort(p) { return p >= 1024 && p <= 65535; }',
      "function addAuth(u) { var h = u.indexOf('#'); var frag = ''; if (h >= 0) { frag = u.slice(h); u = u.slice(0, h); } return u + (u.indexOf('?') >= 0 ? '&' : '?') + AUTH + frag; }",
      "function rewrite(raw, isWs) { var s = (raw && typeof raw === 'object' && raw.url) ? raw.url : String(raw); try { var u = new URL(s, location.href); if (u.protocol !== 'http:' && u.protocol !== 'https:' && u.protocol !== 'ws:' && u.protocol !== 'wss:') return raw; var origin = (isWs ? (location.protocol === 'https:' ? 'wss://' : 'ws://') : location.protocol + '//') + location.host; var path = u.pathname + u.search; if (isLocal(u.hostname)) { var pt = parseInt(u.port || '80', 10); if (!okPort(pt)) return raw; if (pt === 8787) return addAuth(origin + path); return addAuth(origin + '/web/' + pt + path); } if (u.host === location.host) { if (/^\\/web\\/\\d+\\//.test(u.pathname)) return addAuth(origin + path); if (u.pathname === '/') return addAuth(origin + '/web/' + PORT + '/' + u.search); return addAuth(origin + '/web/' + PORT + path); } return raw; } catch (e) { return raw; } }",
      'var of = window.fetch;',
      'if (of) { window.fetch = function (input, init) { try { if (typeof input === \'string\') { input = rewrite(input, false); } else if (input && input.url) { var nu = rewrite(input.url, false); if (nu !== input.url) { input = new Request(nu, input); } } } catch (e) {} return of.call(this, input, init); }; }',
      'var ox = XMLHttpRequest.prototype.open;',
      "XMLHttpRequest.prototype.open = function (m, u) { var a = Array.prototype.slice.call(arguments); if (typeof u === 'string') { a[1] = rewrite(u, false); } return ox.apply(this, a); };",
      'var OW = window.WebSocket;',
      "if (OW) { var NW = function (url, protocols) { var ru = typeof url === 'string' ? rewrite(url, true) : url; if (protocols === undefined) { return new OW(ru); } return new OW(ru, protocols); }; NW.prototype = OW.prototype; NW.CONNECTING = 0; NW.OPEN = 1; NW.CLOSING = 2; NW.CLOSED = 3; window.WebSocket = NW; }",
      'var OE = window.EventSource;',
      "if (OE) { var NE = function (url, cfg) { return new OE(typeof url === 'string' ? rewrite(url, false) : url, cfg); }; NE.prototype = OE.prototype; NE.CONNECTING = 0; NE.OPEN = 1; NE.CLOSED = 2; window.EventSource = NE; }",
      'if (navigator.sendBeacon) { var ob = navigator.sendBeacon.bind(navigator); navigator.sendBeacon = function (u, d) { return ob(typeof u === \'string\' ? rewrite(u, false) : u, d); }; }',
      '})();'
    ].join('\n');
  }

  private doReload(): void {
    try {
      this.controller.refresh();
    } catch (e) {
      // 控制器尚未挂载时忽略
    }
  }

  build() {
    Column() {
      Row() {
        Text('‹')
          .fontSize(30)
          .fontColor(C_TEXT)
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.onBack();
          })
        Column() {
          Text('调试网页')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Text('127.0.0.1:' + this.port.toString() + (this.pageUrl.length > 0 ? ' · ' + this.pageUrl : ''))
            .fontSize(11)
            .fontColor(C_MUTED)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ left: 4 })
        Text('⟳')
          .fontSize(20)
          .fontColor(C_TEXT)
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.doReload();
          })
      }
      .width('100%')
      .height(52)
      .padding({ left: 6, right: 10 })
      .backgroundColor(C_PANEL)
      .border({ width: { bottom: 1 }, color: C_BORDER })
      .alignItems(VerticalAlign.Center)

      if (this.errText.length > 0) {
        Text(this.errText)
          .fontSize(12)
          .fontColor(C_ACCENT)
          .width('100%')
          .padding({ left: 14, right: 14, top: 6, bottom: 6 })
          .backgroundColor(C_PANEL)
      }

      Web({ src: this.entry, controller: this.controller })
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .mixedMode(MixedMode.All)
        .runJavaScriptOnDocumentStart(this.scripts)
        .onPageBegin((e: OnPageBeginEvent) => {
          this.loading = true;
          this.errText = '';
          if (e.url !== undefined && e.url.length > 0) {
            this.pageUrl = e.url;
          }
        })
        .onPageEnd((e: OnPageEndEvent) => {
          this.loading = false;
          if (e.url !== undefined && e.url.length > 0) {
            this.pageUrl = e.url;
          }
        })
        .onErrorReceive((e: OnErrorReceiveEvent) => {
          if (e.request.isMainFrame()) {
            this.loading = false;
            this.errText = '加载失败(' + e.error.getErrorCode() + '): ' + e.error.getErrorInfo();
          }
        })
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(C_BG)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
