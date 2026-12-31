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
  ActivityInfo,
  AttachFile,
  FileRef,
  ImgRef,
  Msg,
  NextAction,
  PushHelloEvent,
  PushTranscriptEvent,
  SendResp,
  TodoItem,
  TranscriptResp
} from '../model/Models';
import { MdBlock, MdSpan, parseMd } from '../util/Md';
import { pad2, statusColor } from '../util/Fmt';
import {
  C_ACCENT,
  C_BG,
  C_BORDER,
  C_BUBBLE_A,
  C_BUSY,
  C_CODE_BG,
  C_LINK,
  C_MUTED,
  C_OK,
  C_PANEL,
  C_TAG_BG,
  C_TEXT,
  C_USER_INK
} from '../util/Theme';

const LONG_REPLY_CHARS: number = 600;
const REPLY_PREVIEW_MAX: number = 700;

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
  private distFromBottom: number = 0;
  private listHeight: number = 600;
  private sse: SseClient | null = null;
  private pushOn: boolean = false;
  private pushGen: number = 0;
  private pushRetry: number = 0;
  private pushTimer: number = -1;
  private lastSync: number = 0;
  private prefs: preferences.Preferences | null = null;
  private draftTimer: number = -1;
  @State previewImgs: string[] = [];
  @State previewIdx: number = 0;
  @State zoom: number = 1;
  @State offX: number = 0;
  @State offY: number = 0;
  private pinchBase: number = 1;
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  private previewW: number = 400;
  private previewH: number = 800;
  @State docOpen: boolean = false;
  @State docName: string = '';
  @State docText: string = '';
  @State docErr: string = '';
  @State docLoading: boolean = false;
  @State activity: ActivityInfo | null = null;
  @State actNow: number = 0;
  private actTimer: number = -1;
  @State pushBanner: boolean = false;
  @State expandedReplies: string[] = [];
  @State collapsedReplies: string[] = [];
  @State showJump: boolean = false;
  @StorageProp('fgTick') @Watch('onWake') fgTick: number = 0;
  @StorageProp('backTick') @Watch('onBackTick') backTick: number = 0;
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
    AppStorage.setOrCreate<boolean>('chatOverlayOpen', false);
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
    if (this.actTimer >= 0) {
      clearInterval(this.actTimer);
      this.actTimer = -1;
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

  private activityLabel(): string {
    if (this.activity === null) {
      return 'Thinking';
    }
    const l: string = this.activity.label ?? '';
    return l.length > 0 ? l : 'Thinking';
  }

  private activityElapsed(): string {
    if (this.activity === null) {
      return '';
    }
    const start: number = this.activity.startedAt ?? 0;
    if (start <= 0) {
      return '';
    }
    const now: number = this.actNow > 0 ? this.actNow : Date.now();
    const sec: number = Math.max(0, Math.floor((now - start) / 1000));
    if (sec < 60) {
      return sec.toString() + 's';
    }
    const m: number = Math.floor(sec / 60);
    const s: number = sec % 60;
    return m.toString() + 'm ' + pad2(s) + 's';
  }

  private isTextDoc(name: string): boolean {
    const low: string = name.toLowerCase();
    return low.endsWith('.md') || low.endsWith('.markdown') || low.endsWith('.txt') ||
      low.endsWith('.csv') || low.endsWith('.json') || low.endsWith('.log') ||
      low.endsWith('.ts') || low.endsWith('.ets') || low.endsWith('.py') || low.endsWith('.js');
  }

  private isMarkdownDoc(name: string): boolean {
    const low: string = name.toLowerCase();
    return low.endsWith('.md') || low.endsWith('.markdown');
  }

  private openDoc(f: FileRef): void {
    this.openDocRef(f.path, f.name);
  }

  private openDocRef(path: string, name: string): void {
    if (!this.isTextDoc(name)) {
      this.openExternal(Api.fileUrl(this.sid, path), '打开文件失败');
      return;
    }
    this.docOpen = true;
    this.syncOverlay();
    this.docName = name;
    this.docText = '';
    this.docErr = '';
    this.docLoading = true;
    Api.fetchTextUrl(Api.fileUrl(this.sid, path)).then((t: string) => {
      this.docText = t;
      this.docLoading = false;
    }).catch((e: Error) => {
      this.docErr = '加载失败: ' + e.message;
      this.docLoading = false;
    });
  }

  private baseNameOf(p: string): string {
    const t: string = (p ?? '').replace(/\\/g, '/').replace(/\/+$/, '');
    const i: number = t.lastIndexOf('/');
    return i >= 0 ? t.substring(i + 1) : t;
  }

  private isImageName(name: string): boolean {
    const low: string = name.toLowerCase();
    return low.endsWith('.png') || low.endsWith('.jpg') || low.endsWith('.jpeg') || low.endsWith('.gif') ||
      low.endsWith('.webp') || low.endsWith('.bmp');
  }

  // 消息里的本机文件链接（D:/xxx.md、file:///D:/xxx.png、相对路径 outputs/xxx.md 等）
  private localPathOf(href: string): string {
    let h: string = (href ?? '').trim();
    if (h.startsWith('<') && h.endsWith('>')) {
      h = h.substring(1, h.length - 1).trim();
    }
    if (h.length === 0) {
      return '';
    }
    const low: string = h.toLowerCase();
    if (low.startsWith('http://') || low.startsWith('https://') || low.startsWith('devweb://') ||
      low.startsWith('mailto:') || h.startsWith('#')) {
      return '';
    }
    if (low.startsWith('file:///')) {
      let p: string = h.substring(8);
      try {
        p = decodeURIComponent(p);
      } catch (e) {
        // 忽略解码失败
      }
      if (p.startsWith('/') && p.length > 3 && p.charAt(2) === ':') {
        p = p.substring(1);
      }
      return p;
    }
    if (/^[A-Za-z]:[\\/]/.test(h)) {
      return h;
    }
    if (h.startsWith('\\\\')) {
      return h;
    }
    if (/^[A-Za-z][A-Za-z0-9+.-]*:/.test(h)) {
      return '';
    }
    return h;
  }

  private openLocalPath(path: string): void {
    const name: string = this.baseNameOf(path);
    if (this.isImageName(name)) {
      this.openPreview(Api.fileUrl(this.sid, path));
      return;
    }
    if (this.isTextDoc(name)) {
      this.openDocRef(path, name);
      return;
    }
    this.openExternal(Api.fileUrl(this.sid, path), '打开文件失败');
  }

  // 图片预览：收集当前会话里所有图片（用户发图 + SendUserFile 图片），支持左右滑动切换
  private allImages(): string[] {
    const out: string[] = [];
    for (const m of this.msgs) {
      for (const im of (m.images ?? [])) {
        const u: string = Api.embedUrl(this.sid, im.ref);
        if (!out.includes(u)) {
          out.push(u);
        }
      }
      for (const f of (m.files ?? [])) {
        if (f.image) {
          const u2: string = Api.fileUrl(this.sid, f.path);
          if (!out.includes(u2)) {
            out.push(u2);
          }
        }
      }
    }
    return out;
  }

  private resetZoom(): void {
    this.zoom = 1;
    this.offX = 0;
    this.offY = 0;
  }

  private clampPan(): void {
    const mx: number = (this.zoom - 1) * this.previewW / 2;
    const my: number = (this.zoom - 1) * this.previewH / 2;
    if (this.offX > mx) {
      this.offX = mx;
    }
    if (this.offX < -mx) {
      this.offX = -mx;
    }
    if (this.offY > my) {
      this.offY = my;
    }
    if (this.offY < -my) {
      this.offY = -my;
    }
  }

  private syncOverlay(): void {
    AppStorage.setOrCreate<boolean>('chatOverlayOpen', this.docOpen || this.previewImgs.length > 0);
  }

  // 系统返回键/边缘滑：有文档或图片预览遮罩时先关遮罩，不退会话
  onBackTick(): void {
    if (this.docOpen) {
      this.docOpen = false;
      this.syncOverlay();
      return;
    }
    if (this.previewImgs.length > 0) {
      this.closePreview();
    }
  }

  private openPreview(url: string): void {

    const list: string[] = this.allImages();
    let idx: number = list.indexOf(url);
    if (idx < 0) {
      list.push(url);
      idx = list.length - 1;
    }
    this.resetZoom();
    this.previewIdx = idx;
    this.previewImgs = list;
    this.syncOverlay();
  }

  private closePreview(): void {
    this.resetZoom();
    this.previewImgs = [];
    this.previewIdx = 0;
    this.syncOverlay();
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
      this.applyTranscript(d.start ?? 0, d.messages ?? [], d.total ?? 0, d.reset === true, st, d.title, d.activity ?? null);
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
    this.showJump = false;
    this.distFromBottom = 0;
    setTimeout(() => {
      this.scroller.scrollEdge(Edge.Bottom);
    }, 80);
  }

  private jumpBottom(): void {
    this.follow = true;
    this.showJump = false;
    this.distFromBottom = 0;
    this.scroller.scrollEdge(Edge.Bottom);
  }

  private onListScroll(scrollOffset: number): void {
    // List.onScroll 的 scrollOffset 是每帧滚动增量（vp）：正=看向更新内容，负=看向更早内容
    if (scrollOffset < -0.5) {
      this.follow = false;
      this.distFromBottom += -scrollOffset;
    } else if (scrollOffset > 0.5) {
      this.distFromBottom = Math.max(0, this.distFromBottom - scrollOffset);
      if (this.distFromBottom <= 0.5) {
        this.distFromBottom = 0;
        this.follow = true;
      }
    }
    // 离开底部超过约一屏（列表可视高度）才显示「回到底部」
    this.showJump = !this.follow && this.distFromBottom > this.listHeight;
  }

  async loadInitial(): Promise<void> {
    this.loading = true;
    try {
      const data: TranscriptResp = await Api.getTranscript(this.sid, 0);
      this.base = data.start;
      this.msgs = data.messages ?? [];
      this.status = data.status ?? 'offline';
      this.activity = data.activity ?? null;
      this.actNow = Date.now();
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
      this.actTimer = setInterval(() => {
        if (this.activity !== null) {
          this.actNow = Date.now();
        }
      }, 1000);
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
      this.applyTranscript(data.start, data.messages ?? [], data.total, false, data.status, title, data.activity ?? null);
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
      this.applyTranscript(data.start, data.messages ?? [], data.total, true, data.status, title, data.activity ?? null);
    } catch (e) {
      // 忽略
    }
  }

  // 合并服务端切片 [start, start+len)：服务端 items 只追加、末尾项可能原地更新、极少情况整体重置。
  private applyTranscript(start: number, incoming: Msg[], total: number, reset: boolean,
    status?: string, title?: string, activity?: ActivityInfo | null): void {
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
    if (activity !== undefined) {
      this.activity = activity;
      this.actNow = Date.now();
    }
    if (status !== undefined) {
      const ns: string = status.length > 0 ? status : 'offline';
      if (ns !== this.status) {
        this.status = ns;
        if (ns !== 'working') {
          this.activity = null;
        }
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

  // 「下一步」推荐框里的按钮：把按钮文字作为用户回复直接发出
  async sendQuick(text: string): Promise<void> {
    const msg: string = text.trim();
    if (this.sending || msg.length === 0) {
      return;
    }
    this.sending = true;
    this.pendingText = msg;
    this.userCountAtSend = this.countUser();
    this.scrollBottom(true);
    try {
      const res: SendResp = await Api.send(this.sid, msg, [], []);
      if (!res.ok) {
        throw new Error(res.error ?? '发送失败');
      }
      this.hideKeyboard();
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
      const lp: string = this.localPathOf(href);
      if (lp.length > 0) {
        this.openLocalPath(lp);
      }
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

  private blockHasLink(b: MdBlock): boolean {
    for (const s of b.spans) {
      if (s.link) {
        return true;
      }
    }
    return false;
  }

  @Builder
  spansText(spans: MdSpan[], fsSize: number, fw: FontWeight, color: string, copyable: boolean) {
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
    .copyOption(copyable ? CopyOptions.LocalDevice : CopyOptions.None)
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
        .copyOption(CopyOptions.LocalDevice)
    } else if (b.kind === 'hr') {
      Divider().color(C_BORDER).margin({ top: 6, bottom: 6, right: 12 })
    } else if (b.kind === 'li') {
      Row() {
        Text('•').fontSize(15).fontColor(C_MUTED).width(14).margin({ top: 2 })
        Column() {
          this.spansText(b.spans, 15, FontWeight.Normal, C_TEXT, !this.blockHasLink(b))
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
          b.kind === 'quote' ? C_MUTED : C_TEXT,
          !this.blockHasLink(b)
        )
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ top: b.kind.startsWith('h') ? 8 : 2, bottom: 4, right: 12 })
    }
  }

  @Builder
  filesView(m: Msg) {
    Column() {
      if ((m.files ?? []).some((f: FileRef) => f.image)) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(m.files ?? [], (f: FileRef) => {
            if (f.image) {
              Image(Api.fileUrl(this.sid, f.path))
                .width(84)
                .height(84)
                .objectFit(ImageFit.Cover)
                .borderRadius(8)
                .backgroundColor(C_CODE_BG)
                .margin({ right: 4, bottom: 4 })
                .onClick(() => {
                  this.openPreview(Api.fileUrl(this.sid, f.path));
                })
            }
          }, (f: FileRef, i: number) => i.toString() + '|' + f.path)
        }
        .width('100%')
      }
      ForEach(m.files ?? [], (f: FileRef) => {
        if (!f.image) {
          Text('📄 ' + f.name)
            .fontSize(13)
            .fontColor(C_LINK)
            .backgroundColor(C_BUBBLE_A)
            .borderRadius(10)
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .constraintSize({ maxWidth: '100%' })
            .margin({ bottom: 6 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.openDoc(f);
            })
        }
      }, (f: FileRef, i: number) => i.toString() + '|' + f.path)
      if ((m.caption ?? '').length > 0) {
        Text(m.caption ?? '').fontSize(12).fontColor(C_MUTED).width('100%')
      }
    }
    .constraintSize({ maxWidth: '86%' })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  userView(m: Msg, idx: number) {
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
                  this.openPreview(Api.embedUrl(this.sid, im.ref));
                })
            }, (im: ImgRef) => im.ref)
          }
        }
        if ((m.text ?? '').length > 0) {
          if (!this.replyExpanded(m, idx)) {
            Text(this.replyPreview(m.text ?? ''))
              .fontSize(15)
              .fontColor(C_USER_INK)
              .lineHeight(22)
              .maxLines(8)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .onClick(() => {
                this.toggleReply(m, idx);
              })
            Row() {
              Text('展开全文 · ' + (m.text ?? '').length.toString() + ' 字')
                .fontSize(13)
                .fontColor(C_USER_INK)
                .fontWeight(FontWeight.Medium)
                .opacity(0.9)
            }
            .alignSelf(ItemAlign.Stretch)
            .justifyContent(FlexAlign.End)
            .margin({ top: 6 })
            .padding({ top: 6 })
            .border({ width: { top: 1 }, color: '#55FFFFFF' })
            .onClick(() => {
              this.toggleReply(m, idx);
            })
          } else {
            Text(m.text ?? '')
              .fontSize(15)
              .fontColor(C_USER_INK)
              .lineHeight(22)
              .copyOption(CopyOptions.LocalDevice)
            if (this.isLongReply(m)) {
              Row() {
                Text('收起 ▴')
                  .fontSize(12.5)
                  .fontColor(C_USER_INK)
                  .opacity(0.8)
              }
              .alignSelf(ItemAlign.Stretch)
              .justifyContent(FlexAlign.End)
              .margin({ top: 4 })
              .onClick(() => {
                this.toggleReply(m, idx);
              })
            }
          }
        }
      }
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(C_ACCENT)
      .borderRadius(16)
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '86%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.End)
    .margin({ top: 3, bottom: 3 })
  }

  // 长消息折叠：历史长消息（含超长用户消息、计划、压缩摘要）默认折叠（预览 + 手动展开），最新一条助手回复默认展开
  private isLongReply(m: Msg): boolean {
    return (m.kind === 'text' || m.kind === '' || m.kind === 'plan' || m.kind === 'summary') &&
      (m.text ?? '').length >= LONG_REPLY_CHARS;
  }

  private replyId(m: Msg): string {
    return (m.ts ?? '') + '|' + (m.text ?? '').length.toString();
  }

  private lastReplyIdx(): number {
    for (let i = this.msgs.length - 1; i >= 0; i--) {
      const m: Msg = this.msgs[i];
      if (m.role === 'assistant' && (m.kind === 'text' || m.kind === 'plan')) {
        return i;
      }
    }
    return -1;
  }

  private replyExpanded(m: Msg, i: number): boolean {
    if (!this.isLongReply(m)) {
      return true;
    }
    const id: string = this.replyId(m);
    if (this.collapsedReplies.includes(id)) {
      return false;
    }
    if (this.expandedReplies.includes(id)) {
      return true;
    }
    if (m.role === 'user') {
      return false;
    }
    return i === this.lastReplyIdx();
  }

  private toggleReply(m: Msg, i: number): void {
    const id: string = this.replyId(m);
    if (this.replyExpanded(m, i)) {
      this.expandedReplies = this.expandedReplies.filter((x: string) => x !== id);
      if (!this.collapsedReplies.includes(id)) {
        this.collapsedReplies = this.collapsedReplies.concat([id]);
      }
    } else {
      this.collapsedReplies = this.collapsedReplies.filter((x: string) => x !== id);
      if (!this.expandedReplies.includes(id)) {
        this.expandedReplies = this.expandedReplies.concat([id]);
      }
    }
  }

  private replyPreview(t: string): string {
    let s: string = t.replace(/\r/g, '');
    s = s.replace(/```[^\n]*\n?/g, '');
    s = s.replace(/^#{1,6}\s+/gm, '');
    s = s.replace(/^\s*[-*]\s+/gm, '• ');
    s = s.replace(/\*\*([^*\n]+)\*\*/g, '$1');
    s = s.replace(/`([^`\n]+)`/g, '$1');
    s = s.trim();
    if (s.length > REPLY_PREVIEW_MAX) {
      s = s.substring(0, REPLY_PREVIEW_MAX);
    }
    return s;
  }

  @Builder
  assistantView(m: Msg, idx: number) {
    Row() {
      Column() {
        if (!this.replyExpanded(m, idx)) {
          Text(this.replyPreview(m.text ?? ''))
            .fontSize(15)
            .fontColor(C_TEXT)
            .lineHeight(23)
            .maxLines(9)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.toggleReply(m, idx);
            })
          Row() {
            Text('展开全文 · ' + (m.text ?? '').length.toString() + ' 字')
              .fontSize(13)
              .fontColor(C_ACCENT)
              .fontWeight(FontWeight.Medium)
          }
          .alignSelf(ItemAlign.Stretch)
          .justifyContent(FlexAlign.End)
          .margin({ top: 6 })
          .padding({ top: 6 })
          .border({ width: { top: 1 }, color: C_BORDER })
          .onClick(() => {
            this.toggleReply(m, idx);
          })
        } else {
          ForEach(parseMd(m.text ?? ''), (b: MdBlock) => {
            this.mdBlock(b)
          }, (b: MdBlock, bi: number) => bi.toString() + '|' + b.kind + '|' + b.text.length.toString())
          if (m.acts !== undefined && m.acts !== null) {
            Row() {
              this.actsView(m)
            }
            .alignSelf(ItemAlign.Stretch)
            .margin({ top: 6 })
            .padding({ top: 5 })
            .border({ width: { top: 1 }, color: C_BORDER })
          }
          if (this.isLongReply(m)) {
            Row() {
              Text('收起 ▴')
                .fontSize(12.5)
                .fontColor(C_MUTED)
            }
            .alignSelf(ItemAlign.Stretch)
            .justifyContent(FlexAlign.End)
            .margin({ top: 4 })
            .padding({ top: 4 })
            .onClick(() => {
              this.toggleReply(m, idx);
            })
          }
        }
      }
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(C_BUBBLE_A)
      .borderRadius(16)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '92%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 3, bottom: 3 })
  }

  private planStatusText(st: string): string {
    if (st === 'approved') {
      return '✓ 已批准';
    }
    if (st === 'rejected') {
      return '未采纳';
    }
    if (st === 'closed') {
      return '已关闭';
    }
    return '待确认';
  }

  private planStatusColor(st: string): string {
    if (st === 'approved') {
      return C_OK;
    }
    if (st === 'rejected' || st === 'closed') {
      return C_MUTED;
    }
    return C_BUSY;
  }

  @Builder
  planView(m: Msg, idx: number) {
    Row() {
      Column() {
        Row() {
          Text('📋 计划')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Blank()
          Text(this.planStatusText(m.status ?? 'pending'))
            .fontSize(11)
            .fontColor(this.planStatusColor(m.status ?? 'pending'))
            .backgroundColor(C_TAG_BG)
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
        }
        .alignSelf(ItemAlign.Stretch)
        .alignItems(VerticalAlign.Center)
        .margin({ bottom: 6 })
        if (!this.replyExpanded(m, idx)) {
          Text(this.replyPreview(m.text ?? ''))
            .fontSize(14)
            .fontColor(C_TEXT)
            .lineHeight(22)
            .maxLines(8)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.toggleReply(m, idx);
            })
          Row() {
            Text('展开全文 · ' + (m.text ?? '').length.toString() + ' 字')
              .fontSize(13)
              .fontColor(C_ACCENT)
              .fontWeight(FontWeight.Medium)
          }
          .alignSelf(ItemAlign.Stretch)
          .justifyContent(FlexAlign.End)
          .margin({ top: 6 })
          .padding({ top: 6 })
          .border({ width: { top: 1 }, color: C_BORDER })
          .onClick(() => {
            this.toggleReply(m, idx);
          })
        } else {
          ForEach(parseMd(m.text ?? ''), (b: MdBlock) => {
            this.mdBlock(b)
          }, (b: MdBlock, bi: number) => bi.toString() + '|' + b.kind + '|' + b.text.length.toString())
          if (this.isLongReply(m)) {
            Row() {
              Text('收起 ▴')
                .fontSize(12.5)
                .fontColor(C_MUTED)
            }
            .alignSelf(ItemAlign.Stretch)
            .justifyContent(FlexAlign.End)
            .margin({ top: 4 })
            .padding({ top: 4 })
            .border({ width: { top: 1 }, color: C_BORDER })
            .onClick(() => {
              this.toggleReply(m, idx);
            })
          }
        }
      }
      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
      .backgroundColor(C_PANEL)
      .borderRadius(14)
      .border({ width: 1, color: C_ACCENT, style: BorderStyle.Dashed })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '94%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4, bottom: 4 })
  }

  private todoSig(m: Msg): string {
    let s: string = '';
    for (const t of (m.todos ?? [])) {
      s += t.status.charAt(0);
    }
    return (m.todos ?? []).length.toString() + ':' + s;
  }

  private todoDone(m: Msg): number {
    let c: number = 0;
    for (const t of (m.todos ?? [])) {
      if (t.status === 'completed') {
        c++;
      }
    }
    return c;
  }

  private todoMark(st: string): string {
    if (st === 'completed') {
      return '✓';
    }
    if (st === 'in_progress') {
      return '◐';
    }
    return '○';
  }

  private todoMarkColor(st: string): string {
    if (st === 'completed') {
      return C_OK;
    }
    if (st === 'in_progress') {
      return C_ACCENT;
    }
    return C_MUTED;
  }

  @Builder
  todoView(m: Msg) {
    Row() {
      Column() {
        Row() {
          Text('☑ 任务清单')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
          Blank()
          Text('已完成 ' + this.todoDone(m).toString() + '/' + (m.todos ?? []).length.toString())
            .fontSize(11)
            .fontColor(C_MUTED)
            .backgroundColor(C_TAG_BG)
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
        }
        .alignSelf(ItemAlign.Stretch)
        .alignItems(VerticalAlign.Center)
        .margin({ bottom: 6 })
        ForEach(m.todos ?? [], (t: TodoItem, ti: number) => {
          Row() {
            Text(this.todoMark(t.status))
              .fontSize(13)
              .fontColor(this.todoMarkColor(t.status))
              .width(20)
              .textAlign(TextAlign.Center)
              .margin({ top: 1 })
            Text(t.content)
              .fontSize(13.5)
              .lineHeight(20)
              .fontColor(t.status === 'completed' ? C_MUTED : C_TEXT)
              .fontWeight(t.status === 'in_progress' ? FontWeight.Medium : FontWeight.Normal)
              .layoutWeight(1)
          }
          .alignSelf(ItemAlign.Stretch)
          .alignItems(VerticalAlign.Top)
          .margin({ top: 3, bottom: 3 })
        }, (t: TodoItem, ti: number) => ti.toString() + '|' + t.status + '|' + t.content)
      }
      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
      .backgroundColor(C_PANEL)
      .borderRadius(14)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '94%' })
      .gesture(LongPressGesture().onAction(() => {
        let s: string = '';
        for (const t of (m.todos ?? [])) {
          s += (t.status === 'completed' ? '[x] ' : (t.status === 'in_progress' ? '[~] ' : '[ ] ')) + t.content + '\n';
        }
        this.copyText(s);
      }))
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4, bottom: 4 })
  }

  @Builder
  summaryView(m: Msg, idx: number) {
    Row() {
      Column() {
        Row() {
          Text('📦 上下文压缩摘要')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_MUTED)
          Blank()
          Text('系统生成')
            .fontSize(11)
            .fontColor(C_MUTED)
            .backgroundColor(C_TAG_BG)
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
        }
        .alignSelf(ItemAlign.Stretch)
        .alignItems(VerticalAlign.Center)
        .margin({ bottom: 6 })
        if (!this.replyExpanded(m, idx)) {
          Text(this.replyPreview(m.text ?? ''))
            .fontSize(13.5)
            .fontColor(C_MUTED)
            .lineHeight(21)
            .maxLines(8)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.toggleReply(m, idx);
            })
          Row() {
            Text('展开全文 · ' + (m.text ?? '').length.toString() + ' 字')
              .fontSize(13)
              .fontColor(C_ACCENT)
              .fontWeight(FontWeight.Medium)
          }
          .alignSelf(ItemAlign.Stretch)
          .justifyContent(FlexAlign.End)
          .margin({ top: 6 })
          .padding({ top: 6 })
          .border({ width: { top: 1 }, color: C_BORDER })
          .onClick(() => {
            this.toggleReply(m, idx);
          })
        } else {
          ForEach(parseMd(m.text ?? ''), (b: MdBlock) => {
            this.mdBlock(b)
          }, (b: MdBlock, bi: number) => bi.toString() + '|' + b.kind + '|' + b.text.length.toString())
          Row() {
            Text('收起 ▴')
              .fontSize(12.5)
              .fontColor(C_MUTED)
          }
          .alignSelf(ItemAlign.Stretch)
          .justifyContent(FlexAlign.End)
          .margin({ top: 4 })
          .padding({ top: 4 })
          .border({ width: { top: 1 }, color: C_BORDER })
          .onClick(() => {
            this.toggleReply(m, idx);
          })
        }
      }
      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
      .backgroundColor(C_CODE_BG)
      .borderRadius(14)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '94%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4, bottom: 4 })
  }

  @Builder
  wrapupView(m: Msg) {
    Row() {
      Column() {
        Text('下一步')
          .fontSize(12.5)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_MUTED)
          .alignSelf(ItemAlign.Start)
        if ((m.recap ?? '').length > 0) {
          Text(m.recap ?? '')
            .fontSize(13.5)
            .fontColor(C_TEXT)
            .lineHeight(21)
            .margin({ top: 4 })
            .copyOption(CopyOptions.LocalDevice)
        }
        if ((m.ask ?? '').length > 0) {
          Text(m.ask ?? '')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
            .lineHeight(21)
            .margin({ top: 6 })
            .copyOption(CopyOptions.LocalDevice)
        }
        if ((m.actions ?? []).length > 0) {
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(m.actions ?? [], (a: NextAction, ai: number) => {
              Button(a.label)
                .fontSize(13)
                .height(32)
                .backgroundColor(ai === 0 ? C_ACCENT : Color.Transparent)
                .fontColor(ai === 0 ? C_USER_INK : C_ACCENT)
                .border({ width: 1, color: C_ACCENT })
                .borderRadius(16)
                .margin({ right: 8, top: 8 })
                .enabled(!this.sending)
                .onClick(() => {
                  this.sendQuick(a.label);
                })
            }, (a: NextAction, ai: number) => ai.toString() + '|' + a.label)
          }
          .alignSelf(ItemAlign.Stretch)
          .margin({ top: 2 })
        }
      }
      .padding({ left: 12, right: 12, top: 10, bottom: 12 })
      .backgroundColor(C_PANEL)
      .borderRadius(14)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '94%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4, bottom: 4 })
  }

  private actsText(m: Msg): string {
    const a = m.acts;
    if (a === undefined) {
      return '';
    }
    const parts: string[] = [];
    if (a.edited > 0) {
      parts.push('Edited ' + a.edited.toString() + ' files');
    }
    if (a.created > 0) {
      parts.push((parts.length > 0 ? 'created ' : 'Created ') + a.created.toString() + ' files');
    }
    if (a.commands > 0) {
      parts.push((parts.length > 0 ? 'ran ' : 'Ran ') + a.commands.toString() + ' commands' +
        (a.stuck > 0 ? ' (' + a.stuck.toString() + ' stuck)' : ''));
    }
    if (a.other > 0) {
      parts.push((parts.length > 0 ? 'and ' : '') + a.other.toString() + ' more actions');
    }
    return parts.join(', ');
  }

  private actsSig(m: Msg): string {
    const a = m.acts;
    if (a === undefined) {
      return '';
    }
    return a.edited.toString() + ',' + a.created.toString() + ',' + a.commands.toString() + ',' +
      a.stuck.toString() + ',' + a.other.toString() + ',' + a.added.toString() + ',' + a.removed.toString();
  }

  @Builder
  actsView(m: Msg) {
    Row() {
      if (this.actsText(m).length > 0) {
        Text(this.actsText(m))
          .fontSize(11.5)
          .fontColor(C_MUTED)
          .lineHeight(16)
      }
      if (m.acts !== undefined && (m.acts.added > 0 || m.acts.removed > 0)) {
        Text('+' + m.acts.added.toString())
          .fontSize(11.5)
          .fontColor(C_OK)
          .margin({ left: 6 })
        Text('−' + m.acts.removed.toString())
          .fontSize(11.5)
          .fontColor('#B4544B')
          .margin({ left: 3 })
      }
    }
    .alignSelf(ItemAlign.Stretch)
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  imageView(m: Msg) {
    Row() {
      Column() {
        if ((m.caption ?? '').length > 0) {
          Text('📷 ' + (m.caption ?? '') + ((m.images ?? []).length > 1 ? ' 等 ' + (m.images ?? []).length.toString() + ' 张' : ''))
            .fontSize(11.5)
            .fontColor(C_MUTED)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(m.images ?? [], (im: ImgRef) => {
            Image(Api.embedUrl(this.sid, im.ref))
              .width(84)
              .height(84)
              .objectFit(ImageFit.Cover)
              .borderRadius(8)
              .backgroundColor(C_CODE_BG)
              .margin({ right: 4, top: 4 })
              .onClick(() => {
                this.openPreview(Api.embedUrl(this.sid, im.ref));
              })
          }, (im: ImgRef) => im.ref)
        }
        .constraintSize({ maxWidth: 340 })
      }
      .padding(8)
      .backgroundColor(C_BUBBLE_A)
      .borderRadius(14)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '94%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 3, bottom: 3 })
  }

  @Builder
  triggerView(m: Msg) {
    Row() {
      Column() {
        Row() {
          Text('⏰ 定时任务触发')
            .fontSize(12.5)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_MUTED)
          Blank()
          if ((m.name ?? '').length > 0) {
            Text(m.name ?? '')
              .fontSize(11)
              .fontColor(C_MUTED)
              .backgroundColor(C_TAG_BG)
              .borderRadius(8)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          }
        }
        .alignSelf(ItemAlign.Stretch)
        .alignItems(VerticalAlign.Center)
        if ((m.text ?? '').length > 0) {
          Text(m.text ?? '')
            .fontSize(12.5)
            .fontColor(C_MUTED)
            .lineHeight(19)
            .margin({ top: 4 })
        }
      }
      .padding({ left: 12, right: 12, top: 9, bottom: 9 })
      .backgroundColor(C_CODE_BG)
      .borderRadius(12)
      .border({ width: 1, color: C_BORDER, style: BorderStyle.Dashed })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '94%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4, bottom: 4 })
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
  msgItem(m: Msg, idx: number) {
    if (m.kind === 'thinking') {
      Row().width('100%').height(0)
    } else if (m.kind === 'image') {
      this.imageView(m)
    } else if (m.kind === 'actions') {
      Row() {
        Column() {
          this.actsView(m)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)
      .margin({ top: 2, bottom: 4 })
    } else if (m.kind === 'plan') {
      this.planView(m, idx)
    } else if (m.kind === 'todo') {
      this.todoView(m)
    } else if (m.kind === 'summary') {
      this.summaryView(m, idx)
    } else if (m.kind === 'wrapup') {
      this.wrapupView(m)
    } else if (m.kind === 'trigger') {
      this.triggerView(m)
    } else if (m.kind === 'files') {
      Row() {
        this.filesView(m)
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)
      .margin({ top: 3, bottom: 3 })
    } else if (m.role === 'user') {
      this.userView(m, idx)
    } else {
      this.assistantView(m, idx)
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
          ForEach(this.msgs, (m: Msg, i: number) => {
            ListItem() {
              this.msgItem(m, i)
            }
          }, (m: Msg, i: number) => m.kind === 'thinking' ? 'th|' + (m.ts ?? '') :
            i.toString() + '|' + m.role + '|' + m.kind + '|' +
            (m.text ?? '').substring(0, 24) + '|' + (m.text ?? '').length.toString() +
            ((m.role === 'assistant' || m.role === 'user') &&
              (m.kind === 'text' || m.kind === 'plan' || m.kind === 'summary') ?
              (this.replyExpanded(m, i) ? '|e' : '|c') : '') +
            (m.kind === 'plan' ? '|' + (m.status ?? '') : '') +
            (m.kind === 'todo' ? '|' + this.todoSig(m) : '') +
            (m.acts !== undefined && m.acts !== null ? '|a' + this.actsSig(m) : ''))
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
              Row() {
                Text('●')
                  .fontSize(11)
                  .fontColor(C_ACCENT)
                  .opacity((Math.floor(this.actNow / 500) % 2 === 0) ? 1 : 0.35)
                  .margin({ right: 6 })
                Text(this.activityElapsed())
                  .fontSize(12.5)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(C_ACCENT)
                  .margin({ right: 6 })
                Text(this.activityLabel())
                  .fontSize(12.5)
                  .fontColor(C_MUTED)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .margin({ top: 6, bottom: 6 })
              .alignItems(VerticalAlign.Center)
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
        .onAreaChange((oldValue: Area, newValue: Area) => {
          const h: number = Number(newValue.height);
          if (h > 0) {
            this.listHeight = h;
          }
        })
        .onReachEnd(() => {
          this.follow = true;
          this.showJump = false;
          this.distFromBottom = 0;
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
        Stack() {
          Image($r('app.media.ic_pick_image'))
            .width(21)
            .height(21)
            .objectFit(ImageFit.Contain)
        }
        .width(36)
        .height(36)
        .borderRadius(18)
        .backgroundColor(C_CODE_BG)
        .margin({ right: 6 })
        .onClick(() => {
          this.pickImages();
        })
        Stack() {
          Image($r('app.media.ic_pick_file'))
            .width(21)
            .height(21)
            .objectFit(ImageFit.Contain)
        }
        .width(36)
        .height(36)
        .borderRadius(18)
        .backgroundColor(C_CODE_BG)
        .margin({ right: 4 })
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

      if (this.showJump && !this.loading) {
        Row() {
          Text('↓ 回到底部')
            .fontSize(13)
            .fontColor(C_ACCENT)
            .fontWeight(FontWeight.Medium)
            .padding({ left: 13, right: 13, top: 8, bottom: 8 })
            .backgroundColor(C_PANEL)
            .borderRadius(19)
            .border({ width: 1, color: C_BORDER })
            .shadow({ radius: 8, color: '#22000000', offsetY: 2 })
            .onClick(() => {
              this.jumpBottom();
            })
        }
        .position({ right: 14, bottom: 72 })
      }

      if (this.previewImgs.length > 0) {
        Stack({ alignContent: Alignment.Top }) {
          Swiper() {
            ForEach(this.previewImgs, (u: string, pi: number) => {
              Image(u)
                .width('100%')
                .height('100%')
                .objectFit(ImageFit.Contain)
                .scale({ x: this.zoom, y: this.zoom })
                .translate({ x: this.offX, y: this.offY })
                .onClick(() => {
                  if (this.zoom <= 1.01) {
                    this.closePreview();
                  }
                })
                .gesture(
                  GestureGroup(GestureMode.Parallel,
                    PinchGesture({ fingers: 2 })
                      .onActionStart(() => {
                        this.pinchBase = this.zoom;
                      })
                      .onActionUpdate((e: GestureEvent) => {
                        let z: number = this.pinchBase * e.scale;
                        if (z < 1) {
                          z = 1;
                        }
                        if (z > 5) {
                          z = 5;
                        }
                        this.zoom = z;
                        if (z <= 1.01) {
                          this.offX = 0;
                          this.offY = 0;
                        } else {
                          this.clampPan();
                        }
                      })
                      .onActionEnd(() => {
                        if (this.zoom < 1.05) {
                          this.resetZoom();
                        }
                      }),
                    PanGesture({ fingers: 1, distance: 4 })
                      .onActionStart(() => {
                        this.panBaseX = this.offX;
                        this.panBaseY = this.offY;
                      })
                      .onActionUpdate((e: GestureEvent) => {
                        if (this.zoom > 1.01) {
                          this.offX = this.panBaseX + e.offsetX;
                          this.offY = this.panBaseY + e.offsetY;
                          this.clampPan();
                        }
                      })
                  )
                )
                .onGestureJudgeBegin((gestureInfo: GestureInfo, event: BaseGestureEvent) => {
                  if (gestureInfo.type === GestureControl.GestureType.PAN_GESTURE && this.zoom <= 1.01) {
                    return GestureJudgeResult.REJECT;
                  }
                  return GestureJudgeResult.CONTINUE;
                })
            }, (u: string, pi: number) => pi.toString() + '|' + u)
          }
          .index(this.previewIdx)
          .loop(false)
          .disableSwipe(this.zoom > 1.01)
          .indicator(this.previewImgs.length > 1)
          .indicatorStyle({ color: '#88FFFFFF', selectedColor: '#FFFFFFFF' })
          .onChange((i: number) => {
            this.resetZoom();
            this.previewIdx = i;
          })
          .width('100%')
          .height('100%')

          Row() {
            Text('✕')
              .fontSize(16)
              .fontColor('#FFFFFF')
              .width(36)
              .height(36)
              .textAlign(TextAlign.Center)
              .backgroundColor('#55000000')
              .borderRadius(18)
              .onClick(() => {
                this.closePreview();
              })
            Blank()
            Text((this.previewIdx + 1).toString() + ' / ' + this.previewImgs.length.toString())
              .fontSize(13)
              .fontColor('#FFFFFF')
              .backgroundColor('#55000000')
              .borderRadius(12)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          }
          .width('100%')
          .padding({ left: 12, right: 14, top: 12 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#E6000000')
        .onAreaChange((oldValue: Area, newValue: Area) => {
          const w: number = Number(newValue.width);
          const h: number = Number(newValue.height);
          if (w > 0) {
            this.previewW = w;
          }
          if (h > 0) {
            this.previewH = h;
          }
        })
      }
      if (this.docOpen) {
        Column() {
          Row() {
            Text('📄 ' + this.docName)
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(C_TEXT)
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('复制')
              .fontSize(12.5)
              .fontColor(C_ACCENT)
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .onClick(() => {
                this.copyText(this.docText);
              })
            Text('✕')
              .fontSize(18)
              .fontColor(C_MUTED)
              .width(40)
              .height(40)
              .textAlign(TextAlign.Center)
              .onClick(() => {
                this.docOpen = false;
                this.syncOverlay();
              })
          }
          .width('100%')
          .padding({ left: 14, right: 4, top: 6, bottom: 6 })
          .backgroundColor(C_PANEL)
          .border({ width: { bottom: 1 }, color: C_BORDER })
          .alignItems(VerticalAlign.Center)
          if (this.docLoading) {
            Text('加载中…')
              .fontSize(14)
              .fontColor(C_MUTED)
              .margin({ top: 40 })
            Blank()
          } else if (this.docErr.length > 0) {
            Text(this.docErr)
              .fontSize(14)
              .fontColor(C_ACCENT)
              .margin({ top: 40 })
              .width('92%')
            Blank()
          } else if (this.isMarkdownDoc(this.docName)) {
            Scroll() {
              Column() {
                ForEach(parseMd(this.docText), (b: MdBlock, bi: number) => {
                  this.mdBlock(b)
                }, (b: MdBlock, bi: number) => bi.toString() + '|' + b.kind + '|' + b.text.length.toString())
              }
              .width('100%')
              .padding(14)
              .alignItems(HorizontalAlign.Start)
            }
            .layoutWeight(1)
            .width('100%')
            .scrollBar(BarState.Auto)
            .align(Alignment.TopStart)
          } else {
            Scroll() {
              Text(this.docText)
                .fontSize(13.5)
                .fontColor(C_TEXT)
                .lineHeight(21)
                .fontFamily('monospace')
                .copyOption(CopyOptions.LocalDevice)
                .padding(14)
                .width('100%')
            }
            .layoutWeight(1)
            .width('100%')
            .scrollBar(BarState.Auto)
            .align(Alignment.TopStart)
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor(C_BG)
      }
    }
    .width('100%')
    .height('100%')
  }
}
