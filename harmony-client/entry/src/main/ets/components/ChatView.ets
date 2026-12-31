import { util } from '@kit.ArkTS';
import { common, Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { inputMethod } from '@kit.IMEKit';
import { promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Api } from '../model/Api';
import { SseClient } from '../model/Push';
import { Diag } from '../util/Diag';
import { Notify } from '../util/Notify';
import {
  AttachFile,
  FileRef,
  ImgRef,
  Msg,
  PushHelloEvent,
  PushTranscriptEvent,
  SendResp,
  TranscriptResp
} from '../model/Models';
import { MdBlock, MdSpan, parseMd } from '../util/Md';
import { ThinkBlock } from './ThinkBlock';
import { statusColor } from '../util/Fmt';
import {
  C_ACCENT,
  C_BG,
  C_BORDER,
  C_BUBBLE_A,
  C_BUSY,
  C_CODE_BG,
  C_LINK,
  C_MUTED,
  C_PANEL,
  C_TAG_BG,
  C_TEXT,
  C_USER_INK
} from '../util/Theme';

@Component
export struct ChatView {
  @Prop sid: string = '';
  @Prop sessionTitle: string = '';
  onBack: () => void = () => {};
  onOpenDev: (port: number) => void = (port: number) => {};
  @State msgs: Msg[] = [];
  @State status: string = 'offline';
  @State title: string = '';
  @State actions: string[] = [];
  @State inputText: string = '';
  @State pendingText: string = '';
  @State pendingImgs: string[] = [];
  @State pendingFiles: AttachFile[] = [];
  @State sending: boolean = false;
  @State loading: boolean = true;
  @State loadingEarlier: boolean = false;
  private base: number = 0;
  private userCountAtSend: number = 0;
  private pollTimer: number = -1;
  private actionsTimer: number = -1;
  private scroller: Scroller = new Scroller();
  private follow: boolean = true;
  private lastOffset: number = 0;
  private sse: SseClient | null = null;
  private pushOn: boolean = false;
  private pushGen: number = 0;
  private pushRetry: number = 0;
  private pushTimer: number = -1;
  private lastSync: number = 0;
  private prefs: preferences.Preferences | null = null;
  private draftTimer: number = -1;
  @State previewUrl: string = '';
  @State pushBanner: boolean = false;
  @StorageProp('fgTick') @Watch('onWake') fgTick: number = 0;
  @StorageProp('netTick') @Watch('onWake') netTick: number = 0;

  // 回前台 / 网络变化：立即重建推送并补拉一次，缩短断线后的空窗期
  onWake(): void {
    hilog.info(0x0000, 'CDW', 'chat wake fg=%{public}d net=%{public}d', this.fgTick, this.netTick);
    if (this.loading) {
      return;
    }
    this.pushRetry = 0;
    this.startPush();
    this.poll();
  }

  aboutToAppear(): void {
    try {
      this.prefs = preferences.getPreferencesSync(getContext(this), { name: 'cdw' });
    } catch (e) {
      this.prefs = null;
    }
    this.loadDraft();
    Diag.chatActive = true;
    Diag.chatPushOn = false;
    this.loadInitial();
  }

  aboutToDisappear(): void {
    this.flushDraft();
    if (this.draftTimer >= 0) {
      clearTimeout(this.draftTimer);
      this.draftTimer = -1;
    }
    Diag.chatActive = false;
    Diag.chatPushOn = false;
    this.stopPush();
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.actionsTimer >= 0) {
      clearInterval(this.actionsTimer);
      this.actionsTimer = -1;
    }
  }

  // ---------- 按会话草稿 ----------
  private draftKey(): string {
    return 'draft_' + this.sid;
  }

  private loadDraft(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const d: string = this.prefs.getSync(this.draftKey(), '') as string;
      if (d.length > 0 && this.inputText.length === 0) {
        this.inputText = d;
      }
    } catch (e) {
      // 忽略
    }
  }

  private saveDraft(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      if (this.inputText.length > 0) {
        this.prefs.putSync(this.draftKey(), this.inputText);
      } else {
        this.prefs.deleteSync(this.draftKey());
      }
    } catch (e) {
      // 忽略
    }
    if (this.draftTimer >= 0) {
      clearTimeout(this.draftTimer);
    }
    this.draftTimer = setTimeout(() => {
      this.draftTimer = -1;
      this.flushDraft();
    }, 700);
  }

  private flushDraft(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.flush();
    } catch (e) {
      // 忽略
    }
  }

  // 发送成功后收起软键盘，方便直接看回复内容
  private hideKeyboard(): void {
    try {
      inputMethod.getController().stopInputSession().catch((err: BusinessError) => {
        // 忽略
      });
    } catch (e) {
      // 忽略
    }
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (e) {
      // 忽略
    }
  }

  private copyText(t: string): void {
    const text: string = (t ?? '').trim();
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      const board: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      board.setData(data).then(() => {
        promptAction.showToast({ message: '已复制' });
      }).catch((err: BusinessError) => {
        promptAction.showToast({ message: '复制失败' });
      });
    } catch (e) {
      promptAction.showToast({ message: '复制失败' });
    }
  }

  private openExternal(uri: string, failMsg: string): void {
    if (uri.length === 0) {
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: uri
    };
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    ctx.startAbility(want).then(() => {
    }).catch((err: Error) => {
      promptAction.showToast({ message: failMsg + ': ' + (err.message ?? '') });
    });
  }

  // ---------- SSE 推送（不可用时自动回退到轮询） ----------
  private startPush(): void {
    this.stopPush();
    this.pushGen++;
    const gen: number = this.pushGen;
    const client: SseClient = new SseClient();
    this.sse = client;
    this.pushBanner = true;
    client.start(Api.pushUrl(this.sid), {
      onEvent: (ev: string, data: string) => {
        if (gen !== this.pushGen) {
          return;
        }
        this.onPushEvent(ev, data);
      },
      onClosed: (reason: string) => {
        if (gen !== this.pushGen) {
          return;
        }
        this.pushOn = false;
        this.pushBanner = true;
        Diag.chatPushOn = false;
        this.sse = null;
        hilog.warn(0x0000, 'CDW', 'push closed: %{public}s', reason);
        Diag.note('聊天推送断开: ' + reason);
        if (reason.startsWith('http401') || reason.startsWith('http429')) {
          // 认证/限速失败不反复重试，交给 900ms 轮询兜底
          return;
        }
        this.schedulePushReconnect(gen);
      }
    });
  }

  private schedulePushReconnect(gen: number): void {
    if (this.pushTimer >= 0) {
      clearTimeout(this.pushTimer);
      this.pushTimer = -1;
    }
    const delay: number = Math.min(30000, 2000 * Math.pow(2, Math.min(4, this.pushRetry)));
    this.pushRetry++;
    this.pushTimer = setTimeout(() => {
      this.pushTimer = -1;
      if (gen !== this.pushGen) {
        return;
      }
      this.startPush();
    }, delay);
  }

  private stopPush(): void {
    this.pushGen++;
    this.pushOn = false;
    Diag.chatPushOn = false;
    if (this.pushTimer >= 0) {
      clearTimeout(this.pushTimer);
      this.pushTimer = -1;
    }
    if (this.sse !== null) {
      const s: SseClient = this.sse;
      this.sse = null;
      s.stop();
    }
  }

  private onPushEvent(ev: string, data: string): void {
    hilog.info(0x0000, 'CDW', 'push event=%{public}s len=%{public}d', ev, data.length);
    if (ev === 'hello') {
      this.pushOn = true;
      this.pushBanner = false;
      Diag.chatPushOn = true;
      this.pushRetry = 0;
      let hello: PushHelloEvent | null = null;
      try {
        hello = JSON.parse(data) as PushHelloEvent;
      } catch (e) {
        hello = null;
      }
      if (hello !== null && hello.title !== undefined && hello.title.length > 0) {
        this.title = hello.title;
      }
      // 已连上/重连：回退到 after= 增量接口补齐断线期间的消息
      this.poll();
      return;
    }
    if (ev === 'transcript') {
      let d: PushTranscriptEvent;
      try {
        d = JSON.parse(data) as PushTranscriptEvent;
      } catch (e) {
        return;
      }
      if (d.session !== undefined && d.session !== this.sid) {
        return;
      }
      const st: string | undefined = d.gone === true ? 'offline' : d.status;
      this.applyTranscript(d.start ?? 0, d.messages ?? [], d.total ?? 0, d.reset === true, st, d.title);
      return;
    }
    if (ev === 'resync') {
      this.poll();
    }
  }

  private countUser(): number {
    let c: number = 0;
    for (const m of this.msgs) {
      if (m.role === 'user') {
        c++;
      }
    }
    return c;
  }

  private scrollBottom(force: boolean = false): void {
    if (!force && !this.follow) {
      return;
    }
    this.follow = true;
    setTimeout(() => {
      this.scroller.scrollEdge(Edge.Bottom);
    }, 80);
  }

  private onListScroll(scrollOffset: number): void {
    // List.onScroll: 内容向上滚动为正值（看更新消息），向下（看更早消息）为负值
    if (scrollOffset < -1) {
      this.follow = false;
    } else if (scrollOffset > 1) {
      this.follow = true;
    }
  }

  async loadInitial(): Promise<void> {
    this.loading = true;
    try {
      const data: TranscriptResp = await Api.getTranscript(this.sid, 0);
      this.base = data.start;
      this.msgs = data.messages ?? [];
      this.status = data.status ?? 'offline';
      if (data.session !== undefined && data.session.title !== undefined && data.session.title.length > 0) {
        this.title = data.session.title;
      }
      this.loading = false;
      this.follow = true;
      this.lastOffset = 0;
      this.lastSync = Date.now();
      this.scrollBottom(true);
      this.startPush();
      this.pollTimer = setInterval(() => {
        if (this.pushOn) {
          // 推送在线：只做 20s 低频安全兜底
          if (Date.now() - this.lastSync > 20000) {
            this.poll();
          }
        } else {
          this.poll();
        }
      }, 900);
      this.actionsTimer = setInterval(() => {
        this.pollActions();
      }, 2200);
      this.pollActions();
    } catch (e) {
      this.loading = false;
      promptAction.showToast({ message: '加载失败: ' + (e as Error).message });
    }
  }

  async poll(): Promise<void> {
    if (this.loading) {
      return;
    }
    try {
      const after: number = this.msgs.length > 0 ? this.base + this.msgs.length : 0;
      const data: TranscriptResp = await Api.getTranscript(this.sid, after);
      const title: string | undefined = data.session !== undefined ? data.session.title : undefined;
      this.applyTranscript(data.start, data.messages ?? [], data.total, false, data.status, title);
    } catch (e) {
      // 忽略轮询瞬时错误
    }
  }

  private async reloadTranscript(): Promise<void> {
    try {
      const data: TranscriptResp = await Api.getTranscript(this.sid, 0);
      const title: string | undefined = data.session !== undefined ? data.session.title : undefined;
      this.base = 0;
      this.msgs = [];
      this.applyTranscript(data.start, data.messages ?? [], data.total, true, data.status, title);
    } catch (e) {
      // 忽略
    }
  }

  // 合并服务端切片 [start, start+len)：服务端 items 只追加、末尾项可能原地更新、极少情况整体重置。
  private applyTranscript(start: number, incoming: Msg[], total: number, reset: boolean,
    status?: string, title?: string): void {
    let changed: boolean = false;
    if (reset || (this.msgs.length === 0 && this.base === 0) || start < this.base) {
      this.base = start;
      this.msgs = incoming.slice();
      changed = true;
    } else {
      const localEnd: number = this.base + this.msgs.length;
      if (start > localEnd || (total < localEnd && start + incoming.length < localEnd)) {
        this.reloadTranscript();
        return;
      }
      const end: number = start + incoming.length;
      if (end >= localEnd) {
        if (start === localEnd) {
          if (incoming.length > 0) {
            this.msgs = this.msgs.concat(incoming);
            changed = true;
          }
        } else {
          const cut: number = start - this.base;
          const merged: Msg[] = this.msgs.slice(0, cut).concat(incoming);
          if (merged.length !== this.msgs.length) {
            changed = true;
          } else if (merged.length > 0) {
            const nl: Msg = merged[merged.length - 1];
            const ol: Msg = this.msgs[this.msgs.length - 1];
            if ((nl.text ?? '') !== (ol.text ?? '') || (nl.caption ?? '') !== (ol.caption ?? '')) {
              changed = true;
            }
          }
          if (changed) {
            this.msgs = merged;
          }
        }
      }
    }
    if (this.pendingText.length > 0 && this.countUser() > this.userCountAtSend) {
      this.pendingText = '';
    }
    if (status !== undefined) {
      const ns: string = status.length > 0 ? status : 'offline';
      if (ns !== this.status) {
        this.status = ns;
      }
    }
    if (title !== undefined && title.length > 0 && title !== this.title) {
      this.title = title;
    }
    this.lastSync = Date.now();
    Diag.lastSyncAt = this.lastSync;
    if (changed) {
      this.scrollBottom();
    }
  }

  async pollActions(): Promise<void> {
    if (this.status !== 'working') {
      Notify.notifyActions([], '', '');
      if (this.actions.length > 0) {
        this.actions = [];
      }
      return;
    }
    try {
      const data = await Api.getActions();
      const acts: string[] = data.actions ?? [];
      Notify.notifyActions(acts, this.sid, this.title);
      if (JSON.stringify(acts) !== JSON.stringify(this.actions)) {
        this.actions = acts;
      }
    } catch (e) {
      // 忽略
    }
  }

  async doSend(): Promise<void> {
    const text: string = this.inputText.trim();
    const imgs: string[] = this.pendingImgs.slice();
    const files: AttachFile[] = this.pendingFiles.slice();
    if (this.sending || (text.length === 0 && imgs.length === 0 && files.length === 0)) {
      return;
    }
    this.sending = true;
    this.pendingText = text.length > 0 ? text : (imgs.length > 0 ? '［图片］' : '［附件 ' + files.length.toString() + ' 个］');
    this.userCountAtSend = this.countUser();
    this.scrollBottom(true);
    try {
      const res: SendResp = await Api.send(this.sid, text, imgs, files);
      if (!res.ok) {
        throw new Error(res.error ?? '发送失败');
      }
      this.inputText = '';
      this.saveDraft();
      this.hideKeyboard();
      this.pendingImgs = [];
      this.pendingFiles = [];
      let extra: string = '';
      if (imgs.length > 0) {
        extra += '图片 ' + imgs.length.toString() + ' 张';
      }
      if (files.length > 0) {
        if (extra.length > 0) {
          extra += '、';
        }
        extra += '附件 ' + files.length.toString() + ' 个';
      }
      promptAction.showToast({ message: extra.length > 0 ? '已发送（含' + extra + '）' : '已发送到桌面端' });
      setTimeout(() => {
        this.poll();
      }, 350);
      setTimeout(() => {
        this.poll();
      }, 1400);
    } catch (e) {
      this.pendingText = '';
      promptAction.showToast({ message: '发送失败: ' + (e as Error).message });
    } finally {
      this.sending = false;
    }
  }

  async doStop(): Promise<void> {
    try {
      const res: SendResp = await Api.stopSess(this.sid);
      if (!res.ok) {
        throw new Error(res.error ?? '停止失败');
      }
      promptAction.showToast({ message: '已请求停止' });
      setTimeout(() => {
        this.poll();
      }, 500);
    } catch (e) {
      promptAction.showToast({ message: '停止失败: ' + (e as Error).message });
    }
  }

  async clickAct(name: string): Promise<void> {
    try {
      const res: SendResp = await Api.clickAction(name);
      if (!res.ok) {
        throw new Error(res.error ?? '操作失败');
      }
      promptAction.showToast({ message: '已点击: ' + name });
      setTimeout(() => {
        this.poll();
      }, 400);
      setTimeout(() => {
        this.pollActions();
      }, 900);
    } catch (e) {
      promptAction.showToast({ message: '操作失败: ' + (e as Error).message });
    }
  }

  async pickImages(): Promise<void> {
    try {
      const remain: number = 4 - this.pendingImgs.length;
      if (remain <= 0) {
        promptAction.showToast({ message: '一次最多 4 张图片' });
        return;
      }
      const opt = new photoAccessHelper.PhotoSelectOptions();
      opt.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opt.maxSelectNumber = remain;
      const picker = new photoAccessHelper.PhotoViewPicker();
      const result = await picker.select(opt);
      const added: string[] = [];
      for (const uri of result.photoUris) {
        try {
          const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
          const stat = fs.statSync(file.fd);
          if (stat.size > 20 * 1024 * 1024) {
            promptAction.showToast({ message: '图片过大（上限 20MB）' });
            fs.closeSync(file);
            continue;
          }
          const buf = new ArrayBuffer(stat.size);
          fs.readSync(file.fd, buf);
          fs.closeSync(file);
          const helper = new util.Base64Helper();
          added.push(helper.encodeToStringSync(new Uint8Array(buf)));
        } catch (e) {
          promptAction.showToast({ message: '读取图片失败' });
        }
      }
      if (added.length > 0) {
        this.pendingImgs = this.pendingImgs.concat(added);
      }
    } catch (e) {
      promptAction.showToast({ message: '选择图片失败' });
    }
  }

  private fileBaseName(uri: string): string {
    let s: string = uri;
    const q: number = s.indexOf('?');
    if (q >= 0) {
      s = s.substring(0, q);
    }
    const slash: number = s.lastIndexOf('/');
    if (slash >= 0) {
      s = s.substring(slash + 1);
    }
    try {
      s = decodeURIComponent(s);
    } catch (e) {
      // 解码失败时保留原字符串
    }
    return s.length > 0 ? s : 'file';
  }

  private fmtSize(n: number): string {
    if (n >= 1048576) {
      return (n / 1048576).toFixed(1) + 'MB';
    }
    if (n >= 1024) {
      return Math.round(n / 1024).toString() + 'KB';
    }
    return n.toString() + 'B';
  }

  async pickFiles(): Promise<void> {
    try {
      const remain: number = 6 - this.pendingFiles.length;
      if (remain <= 0) {
        promptAction.showToast({ message: '一次最多 6 个附件' });
        return;
      }
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = remain;
      const ctx = getContext(this) as common.Context;
      const pickerD = new picker.DocumentViewPicker(ctx);
      const uris: string[] = await pickerD.select(opt);
      const added: AttachFile[] = [];
      let totalB64: number = 0;
      for (const f of this.pendingFiles) {
        totalB64 += f.data_b64.length;
      }
      for (const uri of uris) {
        try {
          const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
          const stat = fs.statSync(file.fd);
          if (stat.size > 20 * 1024 * 1024) {
            promptAction.showToast({ message: '文件过大（单个上限 20MB）' });
            fs.closeSync(file);
            continue;
          }
          if (totalB64 + Math.ceil(stat.size / 3) * 4 > 40 * 1024 * 1024) {
            promptAction.showToast({ message: '附件总大小过大（上限约 30MB）' });
            fs.closeSync(file);
            continue;
          }
          const buf = new ArrayBuffer(stat.size);
          fs.readSync(file.fd, buf);
          fs.closeSync(file);
          const helper = new util.Base64Helper();
          const b64: string = helper.encodeToStringSync(new Uint8Array(buf));
          totalB64 += b64.length;
          added.push({ name: this.fileBaseName(uri), size: stat.size, data_b64: b64 });
        } catch (e) {
          promptAction.showToast({ message: '读取文件失败' });
        }
      }
      if (added.length > 0) {
        this.pendingFiles = this.pendingFiles.concat(added);
      }
    } catch (e) {
      // 用户取消选择等
    }
  }

  private resolveLink(href: string): string {
    const h: string = href.trim();
    let port: number = 0;
    let path: string = '';
    let isDev: boolean = false;
    const dm: RegExpMatchArray | null = h.match(/^devweb:\/\/(\d{2,5})(\/.*)?$/i);
    if (dm !== null) {
      port = Number.parseInt(dm[1], 10);
      path = dm[2] ?? '/';
      isDev = true;
    } else {
      const lm: RegExpMatchArray | null =
        h.match(/^https?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d{2,5})(\/.*)?$/i);
      if (lm !== null) {
        port = Number.parseInt(lm[1], 10);
        path = lm[2] ?? '/';
        isDev = true;
      }
    }
    if (isDev) {
      const sep: string = path.indexOf('?') >= 0 ? '&' : '?';
      const auth: string = sep + 't=' + encodeURIComponent(Api.token) + '&k=' + encodeURIComponent(Api.key);
      if (port === 8787) {
        return Api.base + path + auth;
      }
      if (port < 1024 || port > 65535) {
        return '';
      }
      return Api.base + '/web/' + port.toString() + path + auth;
    }
    if (h.startsWith('http://') || h.startsWith('https://')) {
      return h;
    }
    if (h.startsWith('/web/')) {
      const sep: string = h.indexOf('?') >= 0 ? '&' : '?';
      return Api.base + h + sep + 't=' + encodeURIComponent(Api.token) + '&k=' + encodeURIComponent(Api.key);
    }
    return '';
  }

  private devPortOf(href: string): number {
    const h: string = href.trim();
    let m: RegExpMatchArray | null = h.match(/^devweb:\/\/(\d{2,5})(?:[\/?#]|$)/i);
    if (m !== null) {
      return this.validDevPort(Number.parseInt(m[1], 10));
    }
    m = h.match(/^https?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d{2,5})(?:[\/?#]|$)/i);
    if (m !== null) {
      return this.validDevPort(Number.parseInt(m[1], 10));
    }
    m = h.match(/^\/web\/(\d{2,5})(?:[\/?#]|$)/i);
    if (m !== null) {
      return this.validDevPort(Number.parseInt(m[1], 10));
    }
    return 0;
  }

  private validDevPort(p: number): number {
    if (p >= 1024 && p <= 65535 && p !== 8787) {
      return p;
    }
    return 0;
  }

  private openLink(href: string): void {
    const dp: number = this.devPortOf(href);
    if (dp > 0) {
      this.onOpenDev(dp);
      return;
    }
    const url: string = this.resolveLink(href);
    if (url.length === 0) {
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url
    };
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    ctx.startAbility(want).then(() => {
    }).catch((err: Error) => {
      promptAction.showToast({ message: '打开失败: ' + (err.message ?? '') });
    });
  }

  @Builder
  spansText(spans: MdSpan[], fsSize: number, fw: FontWeight, color: string) {
    Text() {
      ForEach(spans, (s: MdSpan) => {
        Span(s.text)
          .fontWeight(s.bold ? FontWeight.Bold : FontWeight.Normal)
          .fontColor(s.code ? C_ACCENT : (s.link ? C_LINK : color))
          .textBackgroundStyle({ color: s.code ? C_TAG_BG : Color.Transparent, radius: 4 })
          .decoration({ type: s.link ? TextDecorationType.Underline : TextDecorationType.None })
          .onClick(() => {
            if (s.link && s.href.length > 0) {
              this.openLink(s.href);
            }
          })
      }, (s: MdSpan, si: number) => si.toString() + '|' + s.text)
    }
    .fontSize(fsSize)
    .fontWeight(fw)
    .fontColor(color)
    .lineHeight(fsSize + 8)
  }

  @Builder
  mdBlock(b: MdBlock) {
    if (b.kind === 'code') {
      Text(b.text)
        .fontSize(12.5)
        .fontColor(C_TEXT)
        .fontFamily('monospace')
        .backgroundColor(C_CODE_BG)
        .borderRadius(8)
        .padding(10)
        .margin({ top: 4, bottom: 6, right: 12 })
    } else if (b.kind === 'hr') {
      Divider().color(C_BORDER).margin({ top: 6, bottom: 6, right: 12 })
    } else if (b.kind === 'li') {
      Row() {
        Text('•').fontSize(15).fontColor(C_MUTED).width(14).margin({ top: 2 })
        Column() {
          this.spansText(b.spans, 15, FontWeight.Normal, C_TEXT)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .alignItems(VerticalAlign.Top)
      .margin({ top: 2, bottom: 2, right: 12 })
    } else {
      Column() {
        this.spansText(
          b.spans,
          b.kind === 'h1' ? 17 : (b.kind === 'h2' ? 16 : 15),
          b.kind.startsWith('h') ? FontWeight.Bold : FontWeight.Normal,
          b.kind === 'quote' ? C_MUTED : C_TEXT
        )
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ top: b.kind.startsWith('h') ? 8 : 2, bottom: 4, right: 12 })
    }
  }

  @Builder
  filesView(m: Msg) {
    Column() {
      ForEach(m.files ?? [], (f: FileRef) => {
        if (f.image) {
          Image(Api.fileUrl(this.sid, f.path))
            .width('100%')
            .aspectRatio(1.6)
            .objectFit(ImageFit.Contain)
            .borderRadius(10)
            .backgroundColor(C_CODE_BG)
            .margin({ bottom: 6 })
            .onClick(() => {
              this.previewUrl = Api.fileUrl(this.sid, f.path);
            })
        } else {
          Text('📄 ' + f.name)
            .fontSize(13)
            .fontColor(C_LINK)
            .backgroundColor(C_BUBBLE_A)
            .borderRadius(10)
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .width('100%')
            .margin({ bottom: 6 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.openExternal(Api.fileUrl(this.sid, f.path), '打开文件失败');
            })
        }
      }, (f: FileRef, i: number) => i.toString() + '|' + f.path)
      if ((m.caption ?? '').length > 0) {
        Text(m.caption ?? '').fontSize(12).fontColor(C_MUTED).width('100%')
      }
    }
    .width('92%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  userView(m: Msg) {
    Row() {
      Column() {
        if ((m.images ?? []).length > 0) {
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(m.images ?? [], (im: ImgRef) => {
              Image(Api.embedUrl(this.sid, im.ref))
                .width(110)
                .height(110)
                .objectFit(ImageFit.Cover)
                .borderRadius(10)
                .margin({ right: 4, bottom: 4 })
                .onClick(() => {
                  this.previewUrl = Api.embedUrl(this.sid, im.ref);
                })
            }, (im: ImgRef) => im.ref)
          }
        }
        if ((m.text ?? '').length > 0) {
          Text(m.text ?? '')
            .fontSize(15)
            .fontColor(C_USER_INK)
            .lineHeight(22)
        }
      }
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(C_ACCENT)
      .borderRadius(16)
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '86%' })
      .gesture(LongPressGesture().onAction(() => {
        this.copyText(m.text ?? '');
      }))
    }
    .width('100%')
    .justifyContent(FlexAlign.End)
    .margin({ top: 3, bottom: 3 })
  }

  @Builder
  assistantView(m: Msg) {
    Row() {
      Column() {
        ForEach(parseMd(m.text ?? ''), (b: MdBlock) => {
          this.mdBlock(b)
        }, (b: MdBlock, bi: number) => bi.toString() + '|' + b.kind + '|' + b.text.length.toString())
      }
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(C_BUBBLE_A)
      .borderRadius(16)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '92%' })
      .gesture(LongPressGesture().onAction(() => {
        this.copyText(m.text ?? '');
      }))
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 3, bottom: 3 })
  }

  private async loadEarlier(): Promise<void> {
    if (this.loadingEarlier || this.base <= 0) {
      return;
    }
    this.loadingEarlier = true;
    try {
      const data: TranscriptResp = await Api.getTranscriptBefore(this.sid, this.base, 60);
      const older: Msg[] = data.messages ?? [];
      if (older.length > 0) {
        this.msgs = older.concat(this.msgs);
        this.base = data.start;
      }
    } catch (e) {
      promptAction.showToast({ message: '加载更早消息失败: ' + (e as Error).message });
    }
    this.loadingEarlier = false;
  }

  @Builder
  msgItem(m: Msg) {
    if (m.kind === 'thinking') {
      ThinkBlock({ msgs: $msgs, ts: m.ts ?? '' })
    } else if (m.kind === 'files') {
      Row() {
        this.filesView(m)
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)
      .margin({ top: 3, bottom: 3 })
    } else if (m.role === 'user') {
      this.userView(m)
    } else {
      this.assistantView(m)
    }
  }

  build() {
    Stack() {
      Column() {
      Row() {
        Text('‹').fontSize(30).fontColor(C_TEXT).width(36).height(36).textAlign(TextAlign.Center)
          .onClick(() => {
            this.onBack();
          })
        Text(this.title.length > 0 ? this.title : this.sessionTitle)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.status === 'working') {
          Text('■').fontSize(13).fontColor(C_BUSY).width(34).height(34).textAlign(TextAlign.Center)
            .onClick(() => {
              this.doStop();
            })
        }
        Text('●').fontSize(12).fontColor(statusColor(this.status)).margin({ left: 4, right: 10 })
      }
      .width('100%')
      .height(50)
      .padding({ left: 6, right: 4 })
      .backgroundColor(C_PANEL)
      .border({ width: { bottom: 1 }, color: C_BORDER })
      .alignItems(VerticalAlign.Center)

      if (this.pushBanner && !this.loading) {
        Text('推送重连中，暂用轮询（约 0.9 秒刷新）')
          .fontSize(11)
          .fontColor(C_BUSY)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 2, bottom: 2 })
          .backgroundColor(C_PANEL)
          .border({ width: { bottom: 1 }, color: C_BORDER })
      }

      if (this.loading) {
        Text('加载中…').fontSize(14).fontColor(C_MUTED).margin({ top: 40 })
        Blank()
      } else {
        List({ scroller: this.scroller, space: 0 }) {
          if (this.base > 0) {
            ListItem() {
              Row() {
                Text(this.loadingEarlier ? '加载中…' : '加载更早消息')
                  .fontSize(12.5)
                  .fontColor(C_MUTED)
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                  .border({ width: 1, color: C_BORDER })
                  .borderRadius(16)
                  .onClick(() => {
                    this.loadEarlier();
                  })
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .margin({ top: 4, bottom: 8 })
            }
          }
          ForEach(this.msgs, (m: Msg) => {
            ListItem() {
              this.msgItem(m)
            }
          }, (m: Msg, i: number) => m.kind === 'thinking' ? 'th|' + (m.ts ?? '') :
            i.toString() + '|' + m.role + '|' + m.kind + '|' +
            (m.text ?? '').substring(0, 24) + '|' + (m.text ?? '').length.toString())
          if (this.pendingText.length > 0) {
            ListItem() {
              Row() {
                Text(this.pendingText)
                  .fontSize(15)
                  .fontColor(C_USER_INK)
                  .lineHeight(22)
                  .constraintSize({ maxWidth: '86%' })
                  .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                  .backgroundColor(C_ACCENT)
                  .borderRadius(16)
                  .opacity(0.6)
              }
              .width('100%')
              .justifyContent(FlexAlign.End)
              .margin({ top: 3, bottom: 3 })
            }
          }
          if (this.status === 'working') {
            ListItem() {
              Text('● Claude 正在处理…')
                .fontSize(12)
                .fontColor(C_MUTED)
                .width('100%')
                .margin({ top: 6, bottom: 6 })
            }
          }
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 10, right: 10, top: 8, bottom: 8 })
        .cachedCount(6)
        .maintainVisibleContentPosition(true)
        .scrollBar(BarState.Off)
        .backgroundColor(C_BG)
        .onScroll((scrollOffset: number, scrollState: ScrollState) => {
          this.onListScroll(scrollOffset);
        })
        .onReachEnd(() => {
          this.follow = true;
        })
      }

      if (this.actions.length > 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.actions, (a: string) => {
            Button(a)
              .fontSize(13)
              .height(32)
              .backgroundColor(Color.Transparent)
              .fontColor(C_ACCENT)
              .border({ width: 1, color: C_ACCENT })
              .borderRadius(16)
              .margin({ right: 6, bottom: 6 })
              .onClick(() => {
                this.clickAct(a);
              })
          }, (a: string) => a)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6 })
        .backgroundColor(C_PANEL)
      }

      if (this.pendingFiles.length > 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.pendingFiles, (f: AttachFile, idx: number) => {
            Row() {
              Text('📄 ' + f.name + ' (' + this.fmtSize(f.size) + ')')
                .fontSize(12)
                .fontColor(C_TEXT)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 220 })
              Text('✕')
                .fontSize(12)
                .fontColor(C_MUTED)
                .margin({ left: 6 })
            }
            .padding({ left: 10, right: 8, top: 5, bottom: 5 })
            .backgroundColor(C_TAG_BG)
            .borderRadius(14)
            .margin({ right: 6, bottom: 6 })
            .onClick(() => {
              const copy: AttachFile[] = this.pendingFiles.slice();
              copy.splice(idx, 1);
              this.pendingFiles = copy;
            })
          }, (f: AttachFile, idx: number) => idx.toString() + '|' + f.name + '|' + f.size.toString())
        }
        .width('100%')
        .padding({ left: 12, right: 6, top: 6 })
        .backgroundColor(C_PANEL)
      }

      if (this.pendingImgs.length > 0) {
        Row() {
          ForEach(this.pendingImgs, (b: string, idx: number) => {
            Image('data:image/jpeg;base64,' + b)
              .width(52)
              .height(52)
              .borderRadius(8)
              .objectFit(ImageFit.Cover)
              .margin({ right: 8 })
              .onClick(() => {
                const copy: string[] = this.pendingImgs.slice();
                copy.splice(idx, 1);
                this.pendingImgs = copy;
              })
          }, (b: string, idx: number) => idx.toString() + '|' + b.length.toString())
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6 })
        .backgroundColor(C_PANEL)
      }

      Row() {
        Button('📷')
          .fontSize(18)
          .width(40)
          .height(40)
          .backgroundColor(Color.Transparent)
          .fontColor(C_TEXT)
          .onClick(() => {
            this.pickImages();
          })
        Button('📎')
          .fontSize(18)
          .width(40)
          .height(40)
          .backgroundColor(Color.Transparent)
          .fontColor(C_TEXT)
          .onClick(() => {
            this.pickFiles();
          })
        TextArea({ text: this.inputText, placeholder: '给桌面端的这个会话发消息…' })
          .placeholderColor(C_MUTED)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .borderRadius(18)
          .layoutWeight(1)
          .constraintSize({ minHeight: 40, maxHeight: 120 })
          .fontSize(15)
          .margin({ left: 2, right: 8 })
          .onChange((v: string) => {
            this.inputText = v;
            this.saveDraft();
          })
        Button(this.sending ? '发送中…' : '发送')
          .fontSize(14)
          .height(40)
          .borderRadius(20)
          .backgroundColor(C_ACCENT)
          .fontColor(C_USER_INK)
          .enabled(!this.sending)
          .onClick(() => {
            this.doSend();
          })
      }
      .width('100%')
      .padding({ left: 6, right: 10, top: 6, bottom: 8 })
      .backgroundColor(C_PANEL)
      .alignItems(VerticalAlign.Bottom)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)

      if (this.previewUrl.length > 0) {
        Column() {
          Image(this.previewUrl)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#E6000000')
        .onClick(() => {
          this.previewUrl = '';
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
