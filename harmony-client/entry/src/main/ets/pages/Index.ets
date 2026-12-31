import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Api } from '../model/Api';
import { SseClient } from '../model/Push';
import {
  DoneInfo,
  LayoutSection,
  NewResp,
  PushHelloEvent,
  PushSessionsEvent,
  SessionsResp,
  SessionNode
} from '../model/Models';
import { ChatView } from '../components/ChatView';
import { DevWebView } from '../components/DevWebView';
import { SessionList } from '../components/SessionList';
import { C_ACCENT, C_BG, C_BORDER, C_CODE_BG, C_MUTED, C_PANEL, C_TEXT, C_USER_INK } from '../util/Theme';
import { Diag } from '../util/Diag';
import { Notify } from '../util/Notify';
import { Widget } from '../util/Widget';

const DEFAULT_BASE: string = 'http://192.168.1.100:8787';
const DEFAULT_TOKEN: string = '';
const DEFAULT_KEY: string = '';

interface TopWork {
  sid: string;
  title: string;
}

@Entry
@Component
struct Index {
  @State view: string = 'list';
  @State baseInput: string = DEFAULT_BASE;
  @State tokenInput: string = DEFAULT_TOKEN;
  @State keyInput: string = DEFAULT_KEY;
  @State devPortInput: string = '5173';
  @State devPort: number = 5173;
  @State devFrom: string = 'list';
  @State layout: LayoutSection[] = [];
  @State archived: SessionNode[] = [];
  @State showArchived: boolean = false;
  @State doneList: DoneInfo[] = [];
  private prevWorking: string[] = [];
  private prevWorkingJson: string = '';
  @State currentSid: string = '';
  @State currentTitle: string = '';
  @State hint: string = '';
  @State dialogOn: boolean = false;
  @State newWs: string = '';
  @State newText: string = '';
  private listTimer: number = -1;
  private prefs: preferences.Preferences | null = null;
  private sse: SseClient | null = null;
  private pushOn: boolean = false;
  private pushGen: number = 0;
  private pushRetry: number = 0;
  private pushTimer: number = -1;
  private lastSync: number = 0;
  @State diagText: string = '';
  @State notifyOn: boolean = true;
  @StorageProp('fgTick') @Watch('onWake') fgTick: number = 0;
  @StorageProp('netTick') @Watch('onWake') netTick: number = 0;
  @StorageProp('openTick') @Watch('onOpenTick') openTick: number = 0;

  // 点通知/服务卡片：切到对应会话
  onOpenTick(): void {
    this.consumePendingOpen();
  }

  private consumePendingOpen(): void {
    const sid: string = AppStorage.get<string>('openSid') ?? '';
    if (sid.length === 0) {
      return;
    }
    const title: string = AppStorage.get<string>('openTitle') ?? '';
    AppStorage.setOrCreate('openSid', '');
    AppStorage.setOrCreate('openTitle', '');
    this.markOpened(sid);
    this.currentSid = sid;
    this.currentTitle = title.length > 0 ? title : '会话';
    this.view = 'chat';
  }

  private async askNotifyOnce(): Promise<void> {
    if (!Notify.enabled || this.prefs === null) {
      return;
    }
    try {
      const asked: string = this.prefs.getSync('notifyAsked', '0') as string;
      if (asked === '1') {
        return;
      }
      this.prefs.putSync('notifyAsked', '1');
      this.prefs.flush();
    } catch (e) {
      return;
    }
    const ok: boolean = await Notify.ensurePermission(getContext(this) as common.UIAbilityContext);
    Diag.note(ok ? '通知权限已开启' : '通知权限未开启（可在设置里重新申请）');
  }

  private setNotifyOn(isOn: boolean): void {
    this.notifyOn = isOn;
    Notify.enabled = isOn;
    if (this.prefs !== null) {
      try {
        this.prefs.putSync('notifyOn', isOn ? '1' : '0');
        this.prefs.flush();
      } catch (e) {
        // 忽略
      }
    }
    if (isOn) {
      Notify.ensurePermission(getContext(this) as common.UIAbilityContext).then((ok: boolean) => {
        Diag.note(ok ? '通知权限已开启' : '通知权限未开启');
      });
    }
  }

  private async testNotify(): Promise<void> {
    const ok: boolean = await Notify.ensurePermission(getContext(this) as common.UIAbilityContext);
    if (!ok) {
      promptAction.showToast({ message: '通知权限未开启，请在系统设置中允许通知' });
      return;
    }
    await Notify.test(getContext(this) as common.UIAbilityContext);
    promptAction.showToast({ message: '已发送测试通知' });
  }

  private collectRoots(): SessionNode[] {
    const stack: SessionNode[] = [];
    for (const sec of this.layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          for (const n of w.sessions) {
            stack.push(n);
          }
        }
      } else {
        for (const n of (sec.sessions ?? [])) {
          stack.push(n);
        }
      }
    }
    return stack;
  }

  private findTitleById(id: string): string {
    const stack: SessionNode[] = this.collectRoots();
    while (stack.length > 0) {
      const n: SessionNode = stack.pop() as SessionNode;
      if (n.id === id) {
        return n.title;
      }
      for (const c of n.children) {
        stack.push(c);
      }
    }
    return '';
  }

  private firstWorking(): TopWork {
    const stack: SessionNode[] = this.collectRoots();
    while (stack.length > 0) {
      const n: SessionNode = stack.pop() as SessionNode;
      if (n.status === 'working') {
        const w: TopWork = { sid: n.id, title: n.title };
        return w;
      }
      for (const c of n.children) {
        stack.push(c);
      }
    }
    const none: TopWork = { sid: '', title: '' };
    return none;
  }

  private async checkApprovals(): Promise<void> {
    const w: TopWork = this.firstWorking();
    if (w.sid.length === 0) {
      Notify.notifyActions([], '', '');
      return;
    }
    try {
      const data = await Api.getActions();
      const acts: string[] = data.actions ?? [];
      Notify.notifyActions(acts, w.sid, w.title);
    } catch (e) {
      // 忽略
    }
  }

  // 回前台 / 网络变化：立即重建 SSE 推送并补拉一次，避免半开连接一直靠轮询兜底
  onWake(): void {
    hilog.info(0x0000, 'CDW', 'wake fg=%{public}d net=%{public}d view=%{public}s', this.fgTick, this.netTick, this.view);
    if (this.view === 'settings' || this.view === 'devweb') {
      return;
    }
    this.pushRetry = 0;
    this.startPush();
    this.lastSync = 0;
    this.loadLayout();
  }

  aboutToAppear(): void {
    this.init();
  }

  aboutToDisappear(): void {
    this.stopPush();
    if (this.listTimer >= 0) {
      clearInterval(this.listTimer);
      this.listTimer = -1;
    }
  }

  // ---------- SSE 推送（会话列表/状态变化；不可用时自动回退到 5s 轮询） ----------
  private startPush(): void {
    this.stopPush();
    this.pushGen++;
    const gen: number = this.pushGen;
    const client: SseClient = new SseClient();
    this.sse = client;
    client.start(Api.pushUrl(''), {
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
        Diag.listPushOn = false;
        this.sse = null;
        hilog.warn(0x0000, 'CDW', 'list push closed: %{public}s', reason);
        Diag.note('列表推送断开: ' + reason);
        if (reason.startsWith('http401') || reason.startsWith('http429')) {
          // 认证/限速失败不反复重试，交给 5s 轮询兜底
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
    Diag.listPushOn = false;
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
    hilog.info(0x0000, 'CDW', 'list push event=%{public}s len=%{public}d', ev, data.length);
    if (ev === 'hello') {
      this.pushOn = true;
      Diag.listPushOn = true;
      this.pushRetry = 0;
      // 已连上/重连：若距上次同步超过 2s，回退到 /api/sessions 补齐
      if (Date.now() - this.lastSync > 2000) {
        this.loadLayout();
      }
      return;
    }
    if (ev === 'sessions') {
      let d: PushSessionsEvent;
      try {
        d = JSON.parse(data) as PushSessionsEvent;
      } catch (e) {
        return;
      }
      if (d.layout === undefined) {
        return;
      }
      this.layout = d.layout;
      this.archived = d.archived ?? [];
      this.hint = '';
      this.lastSync = Date.now();
      Diag.lastListSyncAt = this.lastSync;
      this.trackStatus(this.layout);
      Widget.refreshAll(getContext(this) as common.Context, this.layout);
      return;
    }
    if (ev === 'resync') {
      this.loadLayout();
    }
  }

  onBackPress(): boolean {
    if (this.dialogOn) {
      this.dialogOn = false;
      return true;
    }
    if (this.view === 'devweb') {
      this.view = this.devFrom;
      return true;
    }
    if (this.view === 'chat') {
      this.view = 'list';
      this.currentSid = '';
      this.loadLayout();
      return true;
    }
    if (this.view === 'settings') {
      this.view = 'list';
      this.loadLayout();
      return true;
    }
    return false;
  }

  private init(): void {
    try {
      this.prefs = preferences.getPreferencesSync(getContext(this), { name: 'cdw' });
      const b: string = this.prefs.getSync('base', DEFAULT_BASE) as string;
      const t: string = this.prefs.getSync('token', DEFAULT_TOKEN) as string;
      const k: string = this.prefs.getSync('key', DEFAULT_KEY) as string;
      this.baseInput = b.length > 0 ? b : DEFAULT_BASE;
      this.tokenInput = t.length > 0 ? t : DEFAULT_TOKEN;
      this.keyInput = k.length > 0 ? k : DEFAULT_KEY;
      try {
        const dp: string = this.prefs.getSync('devPort', '5173') as string;
        this.devPortInput = dp.length > 0 ? dp : '5173';
      } catch (e) {
        this.devPortInput = '5173';
      }
      this.notifyOn = true;
      try {
        const no: string = this.prefs.getSync('notifyOn', '1') as string;
        this.notifyOn = no !== '0';
      } catch (e) {
        this.notifyOn = true;
      }
      Notify.enabled = this.notifyOn;
      Api.base = this.baseInput;
      Api.token = this.tokenInput;
      Api.key = this.keyInput;
      try {
        const dj: string = this.prefs.getSync('done', '[]') as string;
        this.doneList = JSON.parse(dj) as DoneInfo[];
      } catch (e) {
        this.doneList = [];
      }
      try {
        const pw: string = this.prefs.getSync('prevWorking', '[]') as string;
        this.prevWorking = JSON.parse(pw) as string[];
        this.prevWorkingJson = JSON.stringify(this.prevWorking);
      } catch (e) {
        this.prevWorking = [];
        this.prevWorkingJson = '[]';
      }
      this.view = 'list';
      this.lastSync = Date.now();
      this.consumePendingOpen();
      this.loadLayout();
      this.startPush();
      this.askNotifyOnce();
      this.listTimer = setInterval(() => {
        if (this.view === 'settings' || this.view === 'devweb') {
          return;
        }
        if (this.view !== 'chat') {
          this.checkApprovals();
        }
        if (!this.pushOn) {
          // 推送不可用：保持原有 5s 轮询兜底
          this.loadLayout();
          return;
        }
        if (Date.now() - this.lastSync > 30000) {
          this.loadLayout();
        }
      }, 5000);
    } catch (e) {
      this.view = 'settings';
    }
  }

  async loadLayout(): Promise<void> {
    try {
      const data: SessionsResp = await Api.getLayout();
      this.layout = data.layout ?? [];
      this.archived = data.archived ?? [];
      this.hint = '';
      this.lastSync = Date.now();
      Diag.lastListSyncAt = this.lastSync;
      this.trackStatus(this.layout);
      Widget.refreshAll(getContext(this) as common.Context, this.layout);
    } catch (e) {
      this.hint = '连接失败: ' + (e as Error).message;
    }
  }

  private statusWalk(n: SessionNode, working: string[], existing: string[]): void {
    existing.push(n.id);
    if (n.status === 'working') {
      working.push(n.id);
    }
    for (const c of n.children) {
      this.statusWalk(c, working, existing);
    }
  }

  private collectStatuses(layout: LayoutSection[], working: string[], existing: string[]): void {
    for (const sec of layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          for (const n of w.sessions) {
            this.statusWalk(n, working, existing);
          }
        }
      } else {
        for (const n of (sec.sessions ?? [])) {
          this.statusWalk(n, working, existing);
        }
      }
    }
  }

  private trackStatus(layout: LayoutSection[]): void {
    const working: string[] = [];
    const existing: string[] = [];
    this.collectStatuses(layout, working, existing);
    const now: number = Date.now();
    let done: DoneInfo[] = [];
    const newlyDone: string[] = [];
    for (const id of this.prevWorking) {
      if (!working.includes(id) && existing.includes(id)) {
        done.push({ id: id, at: now });
        newlyDone.push(id);
      }
    }
    for (const d of this.doneList) {
      if (existing.includes(d.id) && !working.includes(d.id) && (now - d.at) < 86400000) {
        if (!done.some((x: DoneInfo) => x.id === d.id)) {
          done.push(d);
        }
      }
    }
    done.sort((a: DoneInfo, b: DoneInfo): number => b.at - a.at);
    const wj: string = JSON.stringify(working);
    const dj: string = JSON.stringify(done);
    if (wj !== this.prevWorkingJson || dj !== JSON.stringify(this.doneList)) {
      if (this.prefs !== null) {
        try {
          this.prefs.putSync('prevWorking', wj);
          this.prefs.putSync('done', dj);
          this.prefs.flush();
        } catch (e) {
          // 忽略存储错误
        }
      }
    }
    this.prevWorking = working;
    this.prevWorkingJson = wj;
    this.doneList = done;
    if (newlyDone.length > 0) {
      for (const id of newlyDone) {
        if (this.view === 'chat' && this.currentSid === id) {
          continue;
        }
        const t: string = this.findTitleById(id);
        Notify.notifyDone(id, t);
      }
    }
  }

  private markOpened(sid: string): void {
    const before: number = this.doneList.length;
    const next: DoneInfo[] = this.doneList.filter((d: DoneInfo) => d.id !== sid);
    if (next.length !== before) {
      this.doneList = next;
      if (this.prefs !== null) {
        try {
          this.prefs.putSync('done', JSON.stringify(next));
          this.prefs.flush();
        } catch (e) {
          // 忽略存储错误
        }
      }
    }
  }

  async saveSettings(): Promise<void> {
    let b: string = this.baseInput.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    const t: string = this.tokenInput.trim();
    const k: string = this.keyInput.trim();
    if (b.length === 0 || t.length === 0 || k.length === 0) {
      promptAction.showToast({ message: '请填写服务器地址、访问码和长密钥' });
      return;
    }
    Api.base = b;
    Api.token = t;
    Api.key = k;
    this.baseInput = b;
    this.tokenInput = t;
    this.keyInput = k;
    try {
      if (this.prefs !== null) {
        this.prefs.putSync('base', b);
        this.prefs.putSync('token', t);
        this.prefs.putSync('key', k);
        await this.prefs.flush();
      }
    } catch (e) {
      // 忽略存储错误
    }
    this.view = 'list';
    this.lastSync = Date.now();
    this.startPush();
    await this.loadLayout();
    promptAction.showToast({ message: '已保存' });
  }

  async testConn(): Promise<void> {
    let b: string = this.baseInput.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    Api.base = b;
    Api.token = this.tokenInput.trim();
    Api.key = this.keyInput.trim();
    try {
      const res = await Api.ping();
      promptAction.showToast({ message: '连接成功: ' + (res.name ?? 'ok') });
    } catch (e) {
      promptAction.showToast({ message: '连接失败: ' + (e as Error).message });
    }
  }

  openDevWeb(): void {
    let b: string = this.baseInput.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    const t: string = this.tokenInput.trim();
    const k: string = this.keyInput.trim();
    const p: number = Number.parseInt(this.devPortInput.trim(), 10);
    if (b.length === 0 || t.length === 0 || k.length === 0) {
      promptAction.showToast({ message: '请先填写服务器地址、访问码和长密钥' });
      return;
    }
    const okPort: boolean = /^\d+$/.test(this.devPortInput.trim()) && p >= 1024 && p <= 65535 && p !== 8787;
    if (!okPort) {
      promptAction.showToast({ message: '端口需为 1024-65535 之间的数字（且不是 8787）' });
      return;
    }
    if (this.prefs !== null) {
      try {
        this.prefs.putSync('devPort', p.toString());
        this.prefs.flush();
      } catch (e) {
        // 忽略存储错误
      }
    }
    this.devPort = p;
    this.devFrom = 'settings';
    this.view = 'devweb';
  }

  async createSession(): Promise<void> {
    const ws: string = this.newWs;
    const text: string = this.newText;
    this.dialogOn = false;
    promptAction.showToast({ message: '正在新建会话…' });
    try {
      const res: NewResp = await Api.newSession(ws, text);
      if (!res.ok) {
        throw new Error(res.error ?? '新建失败');
      }
      promptAction.showToast({ message: res.sent === true ? '已创建并发送' : '已打开新会话' });
      if (res.session !== undefined && res.session.length > 0) {
        this.currentSid = res.session;
        this.currentTitle = text.length > 0 ? text.substring(0, 20) : '新会话';
        this.view = 'chat';
      }
      this.loadLayout();
    } catch (e) {
      promptAction.showToast({ message: '新建失败: ' + (e as Error).message });
    }
  }

  @Builder
  topBar() {
    Row() {
      Text('Claude 桌面会话')
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor(C_TEXT)
        .layoutWeight(1)
      Text('⟳')
        .fontSize(20)
        .fontColor(C_TEXT)
        .width(36)
        .height(36)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.loadLayout();
        })
      Text('⚙')
        .fontSize(18)
        .fontColor(C_MUTED)
        .width(36)
        .height(36)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.diagText = Diag.snapshot(Api.base);
          this.view = 'settings';
        })
    }
    .width('100%')
    .height(52)
    .padding({ left: 14, right: 6 })
    .backgroundColor(C_PANEL)
    .border({ width: { bottom: 1 }, color: C_BORDER })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  settingsView() {
    Column() {
      Row() {
        Text('‹')
          .fontSize(30)
          .fontColor(C_TEXT)
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.view = 'list';
            this.loadLayout();
          })
        Text('连接设置')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
          .layoutWeight(1)
      }
      .width('100%')
      .height(52)
      .padding({ left: 6, right: 10 })
      .backgroundColor(C_PANEL)
      .border({ width: { bottom: 1 }, color: C_BORDER })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column() {
        Text('服务器地址').fontSize(13).fontColor(C_MUTED).width('100%').margin({ bottom: 6 })
        TextInput({ text: this.baseInput, placeholder: 'http://<电脑IP>:8787' })
          .placeholderColor(C_MUTED)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .height(44)
          .borderRadius(10)
          .onChange((v: string) => {
            this.baseInput = v;
          })
        Text('访问码（短）').fontSize(13).fontColor(C_MUTED).width('100%').margin({ top: 16, bottom: 6 })
        TextInput({ text: this.tokenInput, placeholder: '访问码（短）' })
          .placeholderColor(C_MUTED)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .height(44)
          .borderRadius(10)
          .onChange((v: string) => {
            this.tokenInput = v;
          })
        Text('长密钥 K').fontSize(13).fontColor(C_MUTED).width('100%').margin({ top: 16, bottom: 6 })
        TextInput({ text: this.keyInput, placeholder: '长密钥（第二层验证）' })
          .placeholderColor(C_MUTED)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .height(44)
          .borderRadius(10)
          .onChange((v: string) => {
            this.keyInput = v;
          })
        Text('提示：桥启用两层验证——访问码和长密钥都必须正确才能连接。地址可填电脑局域网 http://<电脑IP>:8787 或阿里云 HTTPS 地址。')
          .fontSize(12)
          .fontColor(C_MUTED)
          .width('100%')
          .margin({ top: 12 })
          .lineHeight(18)
        Button('保存并连接')
          .fontSize(15)
          .height(44)
          .borderRadius(22)
          .width('100%')
          .margin({ top: 22 })
          .backgroundColor(C_ACCENT)
          .fontColor(C_USER_INK)
          .onClick(() => {
            this.saveSettings();
          })
        Button('测试连接')
          .fontSize(15)
          .height(44)
          .borderRadius(22)
          .width('100%')
          .margin({ top: 10 })
          .backgroundColor(C_PANEL)
          .fontColor(C_TEXT)
          .border({ width: 1, color: C_BORDER })
          .onClick(() => {
            this.testConn();
          })
        Text('调试网页（电脑上起的开发服务器）')
          .fontSize(13)
          .fontColor(C_MUTED)
          .width('100%')
          .margin({ top: 26, bottom: 6 })
        Row() {
          TextInput({ text: this.devPortInput, placeholder: '端口，如 5173' })
            .placeholderColor(C_MUTED)
            .fontColor(C_TEXT)
            .backgroundColor(C_CODE_BG)
            .height(44)
            .borderRadius(10)
            .type(InputType.Number)
            .layoutWeight(1)
            .onChange((v: string) => {
              this.devPortInput = v;
            })
          Button('打开调试网页')
            .fontSize(15)
            .height(44)
            .borderRadius(22)
            .margin({ left: 10 })
            .backgroundColor(C_ACCENT)
            .fontColor(C_USER_INK)
            .onClick(() => {
              this.openDevWeb();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Text('按上面配置的服务器地址打开电脑 127.0.0.1:<端口> 的页面：配的阿里云就走阿里云，配的局域网就走局域网。（保存后生效的地址与密钥以输入框内容为准）')
          .fontSize(12)
          .fontColor(C_MUTED)
          .width('100%')
          .margin({ top: 8 })
          .lineHeight(18)
        Text('通知')
          .fontSize(13)
          .fontColor(C_MUTED)
          .width('100%')
          .margin({ top: 26, bottom: 6 })
        Row() {
          Text('任务完成 / 需要审批时通知')
            .fontSize(14)
            .fontColor(C_TEXT)
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.notifyOn })
            .selectedColor(C_ACCENT)
            .onChange((isOn: boolean) => {
              this.setNotifyOn(isOn);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Button('发送测试通知')
          .fontSize(13)
          .height(34)
          .borderRadius(17)
          .margin({ top: 8 })
          .backgroundColor(C_PANEL)
          .fontColor(C_TEXT)
          .border({ width: 1, color: C_BORDER })
          .onClick(() => {
            this.testNotify();
          })
        Text('连接诊断（长按可复制）')
          .fontSize(13)
          .fontColor(C_MUTED)
          .width('100%')
          .margin({ top: 26, bottom: 6 })
        Text(this.diagText.length > 0 ? this.diagText : Diag.snapshot(Api.base))
          .fontSize(11.5)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .borderRadius(10)
          .padding(10)
          .width('100%')
          .lineHeight(17)
          .copyOption(CopyOptions.LocalDevice)
        Button('刷新诊断')
          .fontSize(13)
          .height(34)
          .borderRadius(17)
          .margin({ top: 8, bottom: 20 })
          .backgroundColor(C_PANEL)
          .fontColor(C_TEXT)
          .border({ width: 1, color: C_BORDER })
          .onClick(() => {
            this.diagText = Diag.snapshot(Api.base);
          })
        }
        .width('100%')
        .padding(18)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }

  @Builder
  newDialog() {
    Column() {
      Column() {
        Text('在「' + this.newWs + '」新建会话')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
          .margin({ bottom: 12 })
        TextInput({ text: this.newText, placeholder: '第一句话（可留空只新建）' })
          .placeholderColor(C_MUTED)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .height(44)
          .borderRadius(10)
          .onChange((v: string) => {
            this.newText = v;
          })
        Row() {
          Button('取消')
            .fontSize(14)
            .height(38)
            .borderRadius(19)
            .backgroundColor(C_BORDER)
            .fontColor(C_TEXT)
            .onClick(() => {
              this.dialogOn = false;
            })
          Button('创建并发送')
            .fontSize(14)
            .height(38)
            .borderRadius(19)
            .backgroundColor(C_ACCENT)
            .fontColor(C_USER_INK)
            .margin({ left: 10 })
            .onClick(() => {
              this.createSession();
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .margin({ top: 14 })
      }
      .width('86%')
      .padding(18)
      .backgroundColor(C_PANEL)
      .borderRadius(14)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#99000000')
    .justifyContent(FlexAlign.Center)
  }

  build() {
    Stack() {
      Column() {
        if (this.view === 'settings') {
          this.settingsView()
        } else if (this.view === 'chat') {
          ChatView({
            sid: this.currentSid,
            sessionTitle: this.currentTitle,
            onBack: () => {
              this.view = 'list';
              this.currentSid = '';
              this.loadLayout();
            },
            onOpenDev: (port: number) => {
              this.devPort = port;
              this.devFrom = 'chat';
              this.view = 'devweb';
            }
          })
        } else if (this.view === 'devweb') {
          DevWebView({
            port: this.devPort,
            onBack: () => {
              this.view = this.devFrom;
              if (this.view !== 'chat') {
                this.loadLayout();
              }
            }
          })
        } else {
          this.topBar()
          if (this.hint.length > 0) {
            Text(this.hint)
              .fontSize(12)
              .fontColor(C_ACCENT)
              .width('100%')
              .padding({ left: 14, right: 14, top: 4, bottom: 2 })
          }
          Column() {
            SessionList({
              layout: $layout,
              archived: $archived,
              showArchived: $showArchived,
              doneList: $doneList,
              onRefresh: (): Promise<void> => {
                return this.loadLayout();
              },
              onOpen: (sid: string, title: string) => {
                this.markOpened(sid);
                this.currentSid = sid;
                this.currentTitle = title;
                this.view = 'chat';
              },
              onNew: (ws: string) => {
                this.newWs = ws;
                this.newText = '';
                this.dialogOn = true;
              }
            })
          }
          .layoutWeight(1)
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(C_BG)

      if (this.dialogOn) {
        this.newDialog()
      }
    }
    .width('100%')
    .height('100%')
  }
}
