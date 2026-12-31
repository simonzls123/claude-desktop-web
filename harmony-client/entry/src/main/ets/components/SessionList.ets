import { preferences } from '@kit.ArkData';
import { promptAction } from '@kit.ArkUI';
import { Api } from '../model/Api';
import {
  DoneInfo,
  LayoutSection,
  ScheduleCreateReq,
  ScheduleOpResp,
  ScheduleRun,
  ScheduleTask,
  SessionNode,
  Workspace
} from '../model/Models';
import {
  baseName,
  countAll,
  countNodes,
  fmtTime,
  liveCount,
  pad2,
  statusColor,
  statusText,
  workingCount
} from '../util/Fmt';
import { C_ACCENT, C_BG, C_BORDER, C_BUSY, C_MUTED, C_OK, C_PANEL, C_TAG_BG, C_TEXT } from '../util/Theme';

const EMPTY_NODE: SessionNode = {
  id: '', cliSessionId: '', title: '', cwd: '', originCwd: '', workspace: '',
  lastActivityAt: 0, sortAt: 0, archived: false, status: 'offline', model: '',
  permissionMode: '', children: []
};

const LIST_TABS: string[] = ['active', 'all', 'pinned', 'sched'];
const WEEK_CN: string[] = ['日', '一', '二', '三', '四', '五', '六', '日'];

interface ListItem {
  isHeader: boolean;
  key: string;
  gkey: string;
  title: string;
  tag: string;
  wsName: string;
  count: number;
  working: number;
  closed: boolean;
  node: SessionNode;
  depth: number;
  showWs: boolean;
}

@Component
export struct SessionList {
  @Link layout: LayoutSection[];
  @Link archived: SessionNode[];
  @Link showArchived: boolean;
  @Link doneList: DoneInfo[];
  @Link @Watch('onSchedulesUpdated') schedules: ScheduleTask[];
  onOpen: (sid: string, title: string) => void = (sid: string, title: string) => {};
  onNew: (ws: string) => void = (ws: string) => {};
  onSchedOpen: () => void = () => {};
  onRefresh: () => Promise<void> = () => Promise.resolve();
  @State closedGroups: string[] = [];
  @State openNodes: string[] = [];
  @State pinnedIds: string[] = [];
  @State keyword: string = '';
  @State filterMode: string = 'active';
  @State refreshing: boolean = false;
  @State newText: string = '';
  @State newBusy: boolean = false;
  @State newErr: string = '';
  @State hiddenSchedIds: string[] = [];
  @State swipeId: string = '';
  @State swipeX: number = 0;
  private swipeStart: number = 0;
  private prefs: preferences.Preferences | null = null;
  // 后台已确认桌面端删除的任务，仍隐藏直到列表刷新不再包含它，避免卡片闪回
  private confirmedSchedIds: string[] = [];
  private deletingSchedIds: string[] = [];
  private lastSchedRetryAt: number = 0;

  aboutToAppear(): void {
    try {
      this.prefs = preferences.getPreferencesSync(getContext(this), { name: 'cdw' });
      const cg: string = this.prefs.getSync('closedGroups', '[]') as string;
      this.closedGroups = JSON.parse(cg) as string[];
      const on: string = this.prefs.getSync('openNodes', '[]') as string;
      this.openNodes = JSON.parse(on) as string[];
      const pn: string = this.prefs.getSync('pinnedSessions', '[]') as string;
      this.pinnedIds = JSON.parse(pn) as string[];
      const lt: string = this.prefs.getSync('listTab', 'active') as string;
      this.filterMode = LIST_TABS.includes(lt) ? lt : 'active';
    } catch (e) {
      this.closedGroups = [];
      this.openNodes = [];
      this.pinnedIds = [];
      this.filterMode = 'active';
    }
    this.loadHiddenScheds();
    this.retryPendingSchedDeletes(true);
  }

  private loadHiddenScheds(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const raw: string = this.prefs.getSync('hiddenSchedIds', '[]') as string;
      const arr: string[] = JSON.parse(raw) as string[];
      this.hiddenSchedIds = Array.isArray(arr) ? arr.filter((x: string) => typeof x === 'string' && x.length > 0) : [];
    } catch (e) {
      this.hiddenSchedIds = [];
    }
  }

  private saveHiddenScheds(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync('hiddenSchedIds', JSON.stringify(this.hiddenSchedIds));
      this.prefs.flush();
    } catch (e) {
      // 忽略存储错误
    }
  }

  private visibleSchedules(): ScheduleTask[] {
    return this.schedules.filter((t: ScheduleTask) => !this.hiddenSchedIds.includes(t.id));
  }

  private schedCount(): number {
    return this.visibleSchedules().length;
  }

  private saveListTab(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync('listTab', this.filterMode);
      this.prefs.flush();
    } catch (e) {
      // 忽略存储错误
    }
  }

  private selectTab(mode: string): void {
    this.filterMode = mode;
    this.saveListTab();
    if (mode === 'sched') {
      this.retryPendingSchedDeletes(true);
    }
  }

  private saveFolds(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync('closedGroups', JSON.stringify(this.closedGroups));
      this.prefs.putSync('openNodes', JSON.stringify(this.openNodes));
      this.prefs.flush();
    } catch (e) {
      // 忽略存储错误
    }
  }

  private savePinned(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync('pinnedSessions', JSON.stringify(this.pinnedIds));
      this.prefs.flush();
    } catch (e) {
      // 忽略存储错误
    }
  }

  private togglePin(id: string): void {
    if (this.pinnedIds.includes(id)) {
      this.pinnedIds = this.pinnedIds.filter((x: string) => x !== id);
    } else {
      this.pinnedIds = this.pinnedIds.concat([id]);
    }
    this.savePinned();
  }

  private doRefresh(): void {
    this.onRefresh().then(() => {
      this.refreshing = false;
      this.retryPendingSchedDeletes(true);
    }).catch(() => {
      this.refreshing = false;
      this.retryPendingSchedDeletes(true);
    });
  }

  private pushNode(out: ListItem[], n: SessionNode, depth: number, showWs: boolean, prefix: string): void {
    out.push({
      isHeader: false, key: prefix + '|' + depth.toString() + '|' + n.id, gkey: '', title: '', tag: '',
      wsName: '', count: 0, working: 0, closed: false, node: n, depth: depth, showWs: showWs
    });
    if (this.openNodes.includes(n.id)) {
      for (const c of n.children) {
        this.pushNode(out, c, depth + 1, showWs, prefix);
      }
    }
  }

  private pushHeader(out: ListItem[], gkey: string, title: string, tag: string, wsName: string,
    nodes: SessionNode[]): boolean {
    const closed: boolean = this.closedGroups.includes(gkey);
    out.push({
      isHeader: true, key: 'h|' + gkey, gkey: gkey, title: title, tag: tag, wsName: wsName,
      count: countAll(nodes), working: workingCount(nodes), closed: closed, node: EMPTY_NODE,
      depth: 0, showWs: false
    });
    return !closed;
  }

  private searchWalk(n: SessionNode, q: string, out: ListItem[]): void {
    const hay: string = (n.title + ' ' + n.workspace + ' ' + n.cwd).toLowerCase();
    if (hay.includes(q)) {
      out.push({
        isHeader: false, key: 's|' + n.id, gkey: '', title: '', tag: '', wsName: n.workspace,
        count: 0, working: 0, closed: false, node: n, depth: 0, showWs: true
      });
    }
    for (const c of n.children) {
      this.searchWalk(c, q, out);
    }
  }

  private buildItems(): ListItem[] {
    const out: ListItem[] = [];
    if (this.keyword.trim().length === 0 && this.filterMode === 'pinned') {
      const map: Map<string, SessionNode> = new Map<string, SessionNode>();
      this.mapNodes(this.layout, map);
      for (const id of this.pinnedIds) {
        const n: SessionNode | undefined = map.get(id);
        if (n !== undefined) {
          out.push({
            isHeader: false, key: 'p|' + n.id, gkey: '', title: '', tag: '', wsName: n.workspace,
            count: 0, working: 0, closed: false, node: n, depth: 0, showWs: true
          });
        }
      }
      return out;
    }
    if (this.filterMode === 'active' && this.keyword.trim().length === 0) {
      this.collectWorking(this.layout, out);
      if (this.doneList.length > 0) {
        const map: Map<string, SessionNode> = new Map<string, SessionNode>();
        this.mapNodes(this.layout, map);
        const doneRows: ListItem[] = [];
        for (const d of this.doneList) {
          const n: SessionNode | undefined = map.get(d.id);
          if (n !== undefined && n.status !== 'working') {
            doneRows.push({
              isHeader: false, key: 'd|' + n.id, gkey: '', title: '', tag: '', wsName: n.workspace,
              count: 0, working: 0, closed: false, node: n, depth: 0, showWs: true
            });
          }
        }
        if (doneRows.length > 0) {
          out.push({
            isHeader: true, key: 'h|@doneheader', gkey: '@doneheader', title: '刚完成', tag: '',
            wsName: '', count: doneRows.length, working: 0, closed: false, node: EMPTY_NODE,
            depth: 0, showWs: false
          });
          for (const r of doneRows) {
            out.push(r);
          }
        }
      }
      return out;
    }
    const q: string = this.keyword.trim().toLowerCase();
    if (q.length > 0) {
      for (const sec of this.layout) {
        if (sec.kind === 'sessions') {
          const wsList: Workspace[] = sec.workspaces ?? [];
          for (const w of wsList) {
            for (const n of w.sessions) {
              this.searchWalk(n, q, out);
            }
          }
        } else {
          for (const n of (sec.sessions ?? [])) {
            this.searchWalk(n, q, out);
          }
        }
      }
      return out;
    }
    for (const sec of this.layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          const open: boolean = this.pushHeader(out, 'ws:' + w.path, w.name, '', w.name, w.sessions);
          if (open) {
            for (const n of w.sessions) {
              this.pushNode(out, n, 0, false, 'ws');
            }
          }
        }
      } else {
        const tag: string = sec.kind === 'manual' ? '分组' : '置顶';
        const open: boolean = this.pushHeader(out, 'sec:' + sec.id, sec.name, tag, '', sec.sessions ?? []);
        if (open) {
          for (const n of (sec.sessions ?? [])) {
            this.pushNode(out, n, 0, true, 'sec');
          }
        }
      }
    }
    if (this.showArchived && this.archived.length > 0) {
      const open: boolean = this.pushHeader(out, 'archived', '已归档', '', '', this.archived);
      if (open) {
        for (const n of this.archived) {
          out.push({
            isHeader: false, key: 'a|' + n.id, gkey: '', title: '', tag: '', wsName: n.workspace,
            count: 0, working: 0, closed: false, node: n, depth: 0, showWs: true
          });
        }
      }
    }
    return out;
  }

  private subLine(it: ListItem): string {
    const n: SessionNode = it.node;
    const doneAt: number = this.doneAt(n.id);
    const bits: string[] = [];
    if (it.showWs) {
      bits.push(n.workspace.length > 0 ? n.workspace : baseName(n.cwd));
    }
    bits.push(fmtTime(n.lastActivityAt));
    bits.push(statusText(n.status));
    if (doneAt > 0 && n.status !== 'working') {
      bits.push('✓ 已完成 · ' + fmtTime(doneAt));
    }
    if (n.children.length > 0) {
      bits.push((countNodes(n) - 1).toString() + ' 个子会话');
    }
    if (n.archived) {
      bits.push('已归档');
    }
    return bits.join(' · ');
  }

  private workingTotal(): number {
    let c: number = 0;
    for (const sec of this.layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          c += workingCount(w.sessions);
        }
      } else {
        c += workingCount(sec.sessions ?? []);
      }
    }
    return c;
  }

  private hasWorkingChild(n: SessionNode): boolean {
    for (const c of n.children) {
      if (c.status === 'working') {
        return true;
      }
    }
    return false;
  }

  private isActiveRow(it: ListItem): boolean {
    return it.key.startsWith('w|') || it.key.startsWith('d|') || it.key.startsWith('p|');
  }

  // 进行中列表保留父子层级：工作中的子会话缩进挂在父会话下面
  private walkWorking(n: SessionNode, out: ListItem[], depth: number): void {
    if (n.status === 'working') {
      out.push({
        isHeader: false, key: 'w|' + n.id, gkey: '', title: '', tag: '', wsName: n.workspace,
        count: 0, working: 0, closed: false, node: n, depth: depth, showWs: true
      });
      for (const c of n.children) {
        this.walkWorking(c, out, depth + 1);
      }
    } else {
      for (const c of n.children) {
        this.walkWorking(c, out, depth);
      }
    }
  }

  private collectWorking(layout: LayoutSection[], out: ListItem[]): void {
    for (const sec of layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          for (const n of w.sessions) {
            this.walkWorking(n, out, 0);
          }
        }
      } else {
        for (const n of (sec.sessions ?? [])) {
          this.walkWorking(n, out, 0);
        }
      }
    }
  }

  private doneAt(id: string): number {
    for (const d of this.doneList) {
      if (d.id === id) {
        return d.at;
      }
    }
    return 0;
  }

  private walkMapNode(n: SessionNode, m: Map<string, SessionNode>): void {
    m.set(n.id, n);
    for (const c of n.children) {
      this.walkMapNode(c, m);
    }
  }

  private mapNodes(layout: LayoutSection[], m: Map<string, SessionNode>): void {
    for (const sec of layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          for (const n of w.sessions) {
            this.walkMapNode(n, m);
          }
        }
      } else {
        for (const n of (sec.sessions ?? [])) {
          this.walkMapNode(n, m);
        }
      }
    }
  }

  private emptyText(): string {
    if (this.keyword.trim().length > 0) {
      return '没有匹配的会话';
    }
    if (this.filterMode === 'active') {
      return '没有进行中的任务';
    }
    if (this.filterMode === 'pinned') {
      return '还没有固定的会话，在会话右侧点 ☆ 固定';
    }
    if (this.filterMode === 'sched') {
      return '还没有定时任务，在聊天里让 Claude 设置一个即可';
    }
    return '没有会话';
  }

  private hintLine(): string {
    if (this.filterMode === 'sched' && this.keyword.trim().length === 0) {
      return this.schedCount().toString() + ' 个定时任务';
    }
    let total: number = 0;
    let online: number = 0;
    for (const sec of this.layout) {
      if (sec.kind === 'sessions') {
        for (const w of (sec.workspaces ?? [])) {
          total += countAll(w.sessions);
          online += liveCount(w.sessions);
        }
      } else {
        const ss: SessionNode[] = sec.sessions ?? [];
        total += countAll(ss);
        online += liveCount(ss);
      }
    }
    const filtering: string = this.keyword.trim().length > 0 ? ' · 筛选中' : '';
    return total.toString() + ' 个会话 · ' + online.toString() + ' 个在线' + filtering;
  }

  private fmtNext(ms: number): string {
    const d: Date = new Date(ms);
    const now: Date = new Date();
    if (d.getTime() <= now.getTime()) {
      return '即将';
    }
    const hm: string = pad2(d.getHours()) + ':' + pad2(d.getMinutes());
    if (d.toDateString() === now.toDateString()) {
      return '今天 ' + hm;
    }
    const tmr: Date = new Date(now.getTime() + 86400000);
    if (d.toDateString() === tmr.toDateString()) {
      return '明天 ' + hm;
    }
    return (d.getMonth() + 1).toString() + '/' + d.getDate().toString() + ' ' + hm;
  }

  private fmtDateMs(ms: number): string {
    const d: Date = new Date(ms);
    const now: Date = new Date();
    const prefix: string = d.getFullYear() !== now.getFullYear() ? d.getFullYear().toString() + '-' : '';
    return prefix + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) + ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes());
  }

  private cronText(t: ScheduleTask): string {
    if (t.cron.length > 0) {
      const p: string[] = t.cron.trim().split(/\s+/);
      if (p.length === 5) {
        const mi: string = p[0];
        const hh: string = p[1];
        const dom: string = p[2];
        const mon: string = p[3];
        const dow: string = p[4];
        const numeric: boolean = /^\d+$/.test(mi) && /^\d+$/.test(hh);
        const hm: string = numeric ? pad2(Number.parseInt(hh, 10)) + ':' + pad2(Number.parseInt(mi, 10)) : '';
        if (numeric && dom === '*' && mon === '*') {
          if (dow === '*') {
            return '每天 ' + hm;
          }
          if (dow === '1-5' || dow === '1,2,3,4,5') {
            return '工作日 ' + hm;
          }
          if (dow === '0,6' || dow === '6,0') {
            return '周末 ' + hm;
          }
          if (/^[0-7]$/.test(dow)) {
            return '每周' + WEEK_CN[Number.parseInt(dow, 10)] + ' ' + hm;
          }
        }
        if (numeric && mon === '*' && dow === '*' && /^\d+$/.test(dom)) {
          return '每月 ' + dom + ' 日 ' + hm;
        }
      }
      return 'cron ' + t.cron;
    }
    if (t.fireAt > 0) {
      return '一次性 · ' + this.fmtDateMs(t.fireAt);
    }
    return '手动';
  }

  private runMark(st: string): string {
    if (st === 'running') {
      return '◐';
    }
    if (st === 'succeeded') {
      return '✓';
    }
    if (st === 'needs_input') {
      return '!';
    }
    return '×';
  }

  private runColor(st: string): string {
    if (st === 'running') {
      return C_BUSY;
    }
    if (st === 'succeeded') {
      return C_OK;
    }
    if (st === 'needs_input') {
      return C_ACCENT;
    }
    return C_MUTED;
  }

  private runStatusText(st: string): string {
    if (st === 'running') {
      return '运行中';
    }
    if (st === 'succeeded') {
      return '成功';
    }
    if (st === 'needs_input') {
      return '待处理';
    }
    return '已停止';
  }

  private schedKey(t: ScheduleTask): string {
    let s: string = t.id + '|' + (t.enabled ? '1' : '0') + '|' + t.nextRunAt.toString() + '|' +
      t.runs.length.toString();
    for (const r of t.runs) {
      s += '|' + r.session + ':' + r.status + ':' + (r.lastActivityAt ?? 0).toString() + ':' +
        (r.summary ?? '').length.toString();
    }
    return s;
  }

  private async submitNew(): Promise<void> {
    if (this.newBusy) {
      return;
    }
    const text: string = this.newText.trim();
    if (text.length === 0) {
      this.newErr = '先输入要做啥';
      return;
    }
    this.newBusy = true;
    this.newErr = '';
    const req: ScheduleCreateReq = { text: text };
    try {
      const res: ScheduleOpResp = await Api.createSchedule(req);
      if (!res.ok) {
        this.newErr = res.error ?? '创建失败';
        this.newBusy = false;
        return;
      }
      this.newText = '';
      this.newBusy = false;
      promptAction.showToast({ message: '已创建定时任务' });
      this.onSchedOpen();
    } catch (e) {
      this.newErr = '创建失败: ' + (e as Error).message;
      this.newBusy = false;
    }
  }

  // 本地先记入 hiddenSchedIds 并立即隐藏，桌面端删除放到后台；失败保留记录等下次刷新/打开定时页重试
  private doDeleteSchedule(t: ScheduleTask): void {
    const id: string = t.id;
    if (id.length === 0 || this.hiddenSchedIds.includes(id)) {
      return;
    }
    this.hiddenSchedIds = this.hiddenSchedIds.concat([id]);
    this.saveHiddenScheds();
    promptAction.showToast({ message: '已删除' });
    this.deleteSchedRemote(id);
  }

  private deleteSchedRemote(id: string): void {
    if (this.deletingSchedIds.includes(id)) {
      return;
    }
    this.deletingSchedIds = this.deletingSchedIds.concat([id]);
    Api.deleteSchedule(id).then((res: ScheduleOpResp) => {
      this.deletingSchedIds = this.deletingSchedIds.filter((x: string) => x !== id);
      if (res.ok || this.looksSchedGone(res.error)) {
        if (!this.confirmedSchedIds.includes(id)) {
          this.confirmedSchedIds = this.confirmedSchedIds.concat([id]);
        }
        this.onSchedOpen();
      }
    }).catch(() => {
      this.deletingSchedIds = this.deletingSchedIds.filter((x: string) => x !== id);
    });
  }

  private looksSchedGone(err: string | undefined): boolean {
    if (err === undefined || err.length === 0) {
      return false;
    }
    const low: string = err.toLowerCase();
    return low.includes('不存在') || low.includes('not found') || low.includes('no such') || low.includes('already');
  }

  private retryPendingSchedDeletes(force: boolean): void {
    if (this.hiddenSchedIds.length === 0) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.lastSchedRetryAt < 60000) {
      return;
    }
    this.lastSchedRetryAt = now;
    for (const id of this.hiddenSchedIds) {
      if (this.confirmedSchedIds.includes(id) || this.deletingSchedIds.includes(id)) {
        continue;
      }
      this.deleteSchedRemote(id);
    }
  }

  // 定时列表刷新后：桌面端已不存在（已删/他处删除）的隐藏记录清理掉；仍存在的失败记录自动重试
  private onSchedulesUpdated(): void {
    if (this.hiddenSchedIds.length === 0) {
      return;
    }
    const present: string[] = this.schedules.map((t: ScheduleTask) => t.id);
    const keep: string[] = this.hiddenSchedIds.filter((id: string) => present.includes(id));
    if (keep.length !== this.hiddenSchedIds.length) {
      this.hiddenSchedIds = keep;
      this.saveHiddenScheds();
    }
    // 已不在 keep 里的确认记录随上面一并忘掉；仍在列表里的“已确认删除”任务说明上次没真删掉（或列表是旧的），
    // 清掉确认标记重新排队重试
    this.confirmedSchedIds = [];
    this.retryPendingSchedDeletes(false);
  }

  @Builder
  headerRow(it: ListItem) {
    Row() {
      Text(it.gkey === '@doneheader' ? '✓' : (it.closed ? '▶' : '▼'))
        .fontSize(it.gkey === '@doneheader' ? 13 : 9)
        .fontColor(it.gkey === '@doneheader' ? C_OK : C_MUTED)
        .width(16)
      Text(it.title).fontSize(13).fontWeight(FontWeight.Bold).fontColor(C_MUTED)
        .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (it.tag.length > 0) {
        Text(it.tag).fontSize(10).fontColor(C_MUTED).backgroundColor(C_TAG_BG)
          .borderRadius(6).padding({ left: 6, right: 6, top: 1, bottom: 1 })
      }
      if (it.working > 0) {
        Text('● ' + it.working.toString() + ' 工作中').fontSize(11).fontColor(C_BUSY).margin({ left: 6 })
      }
      if (it.wsName.length > 0) {
        Text('＋').fontSize(17).fontColor(C_MUTED).padding({ left: 10, right: 8 })
          .onClick(() => { this.onNew(it.wsName); })
      }
      Text(it.count.toString()).fontSize(12).fontColor(C_MUTED).margin({ left: 4 })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 4 })
    .onClick(() => {
      if (it.gkey === '@doneheader') {
        return;
      }
      if (this.closedGroups.includes(it.gkey)) {
        this.closedGroups = this.closedGroups.filter((k: string) => k !== it.gkey);
      } else {
        this.closedGroups = this.closedGroups.concat([it.gkey]);
      }
      this.saveFolds();
    })
  }

  @Builder
  sessionRow(it: ListItem) {
    Row() {
      if (this.isActiveRow(it)) {
        if (it.key.startsWith('w|') && this.hasWorkingChild(it.node)) {
          Text('▼')
            .fontSize(9).fontColor(C_MUTED).width(22).height(26).textAlign(TextAlign.Center)
        } else {
          Text('').width(18)
        }
      } else if (it.node.children.length > 0) {
        Text(this.openNodes.includes(it.node.id) ? '▼' : '▶')
          .fontSize(9).fontColor(C_MUTED).width(22).height(26).textAlign(TextAlign.Center)
          .onClick(() => {
            if (this.openNodes.includes(it.node.id)) {
              this.openNodes = this.openNodes.filter((k: string) => k !== it.node.id);
            } else {
              this.openNodes = this.openNodes.concat([it.node.id]);
            }
            this.saveFolds();
          })
      } else {
        Text('').width(18)
      }
      Text('●')
        .fontSize(11)
        .fontColor(this.doneAt(it.node.id) > 0 && it.node.status !== 'working' ? C_OK : statusColor(it.node.status))
        .margin({ right: 6 })
      Column() {
        Text(it.node.title)
          .fontSize(it.depth > 0 ? 14 : 15)
          .fontWeight(it.depth > 0 ? FontWeight.Medium : FontWeight.Bold)
          .fontColor(C_TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(this.subLine(it))
          .fontSize(12)
          .fontColor(C_MUTED)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text(this.pinnedIds.includes(it.node.id) ? '★' : '☆')
        .fontSize(19)
        .fontColor(this.pinnedIds.includes(it.node.id) ? C_BUSY : C_MUTED)
        .width(36)
        .height(36)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.togglePin(it.node.id);
        })
    }
    .width('100%')
    .padding({ left: 14 + it.depth * 16, right: 14, top: it.depth > 0 ? 8 : 10, bottom: it.depth > 0 ? 8 : 10 })
    .border({ width: { bottom: 1 }, color: C_BORDER })
    .onClick(() => { this.onOpen(it.node.id, it.node.title); })
  }

  @Builder
  deleteAction(t: ScheduleTask) {
    Row() {
      Text('删除')
        .fontSize(14)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
    }
    .width(88)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#D9534F')
    .borderRadius(14)
    .onClick(() => {
      this.doDeleteSchedule(t);
    })
  }

  @Builder
  scheduleCard(t: ScheduleTask) {
    Row() {
      Column() {
        Row() {
          Text('⏰ ' + t.title)
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(t.enabled ? '启用' : '已暂停')
            .fontSize(11)
            .fontColor(t.enabled ? C_OK : C_MUTED)
            .backgroundColor(C_TAG_BG)
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .margin({ left: 6 })
        }
        .alignSelf(ItemAlign.Stretch)
        .alignItems(VerticalAlign.Center)
        if (t.description.length > 0) {
          Text(t.description)
            .fontSize(12.5)
            .fontColor(C_MUTED)
            .lineHeight(18)
            .margin({ top: 3 })
        }
        Row() {
          Text('计划：' + this.cronText(t))
            .fontSize(12.5)
            .fontColor(C_TEXT)
            .layoutWeight(1)
          if (t.nextRunAt > 0) {
            Text('下次 ' + this.fmtNext(t.nextRunAt))
              .fontSize(12)
              .fontColor(C_MUTED)
          } else if (t.enabled) {
            Text('无下次运行')
              .fontSize(12)
              .fontColor(C_MUTED)
          }
        }
        .alignSelf(ItemAlign.Stretch)
        .margin({ top: 6 })
        if (t.runs.length > 0) {
          Column() {
            ForEach(t.runs, (r: ScheduleRun, ri: number) => {
              Row() {
                Text(this.runMark(r.status))
                  .fontSize(12)
                  .fontColor(this.runColor(r.status))
                  .width(18)
                  .textAlign(TextAlign.Center)
                  .margin({ top: 1 })
                Column() {
                  Row() {
                    Text(r.title.length > 0 ? r.title : '运行')
                      .fontSize(13)
                      .fontColor(C_TEXT)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    Text(this.runStatusText(r.status))
                      .fontSize(11)
                      .fontColor(this.runColor(r.status))
                      .margin({ left: 6 })
                    Text(fmtTime(r.lastActivityAt))
                      .fontSize(11)
                      .fontColor(C_MUTED)
                      .margin({ left: 6 })
                  }
                  .width('100%')
                  if (r.summary.length > 0) {
                    Text(r.summary)
                      .fontSize(12)
                      .fontColor(C_MUTED)
                      .lineHeight(17)
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .margin({ top: 1 })
                      .width('100%')
                  }
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
              }
              .alignSelf(ItemAlign.Stretch)
              .alignItems(VerticalAlign.Top)
              .padding({ top: 6, bottom: 2 })
              .onClick(() => {
                this.onOpen(r.session, r.title.length > 0 ? r.title : t.title);
              })
            }, (r: ScheduleRun, ri: number) => r.session + '|' + r.status + '|' + (r.lastActivityAt ?? 0).toString())
          }
          .alignSelf(ItemAlign.Stretch)
          .margin({ top: 6 })
          .padding({ top: 4 })
          .border({ width: { top: 1 }, color: C_BORDER })
        } else {
          Text('还没有运行记录')
            .fontSize(12)
            .fontColor(C_MUTED)
            .margin({ top: 6 })
        }
      }
      .layoutWeight(1)
      .padding(12)
      .backgroundColor(C_PANEL)
      .borderRadius(14)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8 })
  }

  build() {
    Column() {
      TextInput({ placeholder: '搜索会话标题 / 工作区…', text: this.keyword })
        .placeholderColor(C_MUTED)
        .fontColor(C_TEXT)
        .backgroundColor(C_PANEL)
        .height(40)
        .borderRadius(10)
        .fontSize(14)
        .margin({ left: 12, right: 12, top: 8 })
        .onChange((v: string) => { this.keyword = v; })
      Row() {
        Row() {
          Text('固定' + (this.pinnedIds.length > 0 ? ' ' + this.pinnedIds.length.toString() : ''))
            .fontSize(13)
            .fontWeight(this.filterMode === 'pinned' ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.filterMode === 'pinned' ? C_TEXT : C_MUTED)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .backgroundColor(this.filterMode === 'pinned' ? C_PANEL : Color.Transparent)
            .borderRadius(8)
            .onClick(() => { this.selectTab('pinned'); })
          Text('进行中 ' + this.workingTotal().toString() +
            (this.doneList.length > 0 ? ' · 完成 ' + this.doneList.length.toString() : ''))
            .fontSize(13)
            .fontWeight(this.filterMode === 'active' ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.filterMode === 'active' ? C_ACCENT : C_MUTED)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .backgroundColor(this.filterMode === 'active' ? C_PANEL : Color.Transparent)
            .borderRadius(8)
            .onClick(() => { this.selectTab('active'); })
          Text('默认')
            .fontSize(13)
            .fontWeight(this.filterMode === 'all' ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.filterMode === 'all' ? C_TEXT : C_MUTED)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .backgroundColor(this.filterMode === 'all' ? C_PANEL : Color.Transparent)
            .borderRadius(8)
            .onClick(() => { this.selectTab('all'); })
          Text('定时' + (this.schedCount() > 0 ? ' ' + this.schedCount().toString() : ''))
            .fontSize(13)
            .fontWeight(this.filterMode === 'sched' ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.filterMode === 'sched' ? C_TEXT : C_MUTED)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor(this.filterMode === 'sched' ? C_PANEL : Color.Transparent)
            .borderRadius(8)
            .onClick(() => { this.selectTab('sched'); this.onSchedOpen(); })
        }
        .backgroundColor(C_TAG_BG)
        .borderRadius(10)
        .padding(3)
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8 })
      .justifyContent(FlexAlign.Start)
      Row() {
        Text(this.hintLine()).fontSize(12).fontColor(C_MUTED).layoutWeight(1)
        Checkbox()
          .select(this.showArchived)
          .selectedColor(C_ACCENT)
          .width(18)
          .height(18)
          .onChange((v: boolean) => { this.showArchived = v; })
        Text('已归档').fontSize(12).fontColor(C_MUTED).margin({ left: 4 })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 8, bottom: 2 })
      .alignItems(VerticalAlign.Center)
      if (this.filterMode === 'sched' && this.keyword.trim().length === 0) {
        Row() {
          TextInput({ placeholder: '用一句话说要做啥，如：每天早上9点帮我整理待办', text: this.newText })
            .placeholderColor(C_MUTED)
            .fontColor(C_TEXT)
            .fontSize(14)
            .height(40)
            .layoutWeight(1)
            .backgroundColor(C_PANEL)
            .borderRadius(10)
            .onChange((v: string) => {
              this.newText = v;
            })
          Button(this.newBusy ? '创建中…' : '创建')
            .fontSize(13)
            .height(36)
            .margin({ left: 8 })
            .backgroundColor(C_ACCENT)
            .fontColor(C_PANEL)
            .borderRadius(18)
            .enabled(!this.newBusy)
            .onClick(() => {
              this.submitNew();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6, bottom: 2 })
        .alignItems(VerticalAlign.Center)
        if (this.newBusy) {
          Text('已交给桌面端 Claude 解析并创建（约 5~30 秒）…')
            .fontSize(11.5)
            .fontColor(C_MUTED)
            .width('100%')
            .padding({ left: 14, right: 14, top: 2 })
        }
        if (this.newErr.length > 0) {
          Text(this.newErr)
            .fontSize(12)
            .fontColor(C_ACCENT)
            .width('100%')
            .padding({ left: 14, right: 14, top: 2 })
        }
      }
      Refresh({ refreshing: $$this.refreshing }) {
        if (this.filterMode === 'sched' && this.keyword.trim().length === 0) {
          if (this.schedCount() === 0) {
            Column() {
              Text(this.emptyText())
                .fontSize(14)
                .fontColor(C_MUTED)
                .margin({ top: 48 })
            }
            .width('100%')
            .height('100%')
            .alignItems(HorizontalAlign.Center)
          } else {
            List() {
              ForEach(this.visibleSchedules(), (t: ScheduleTask) => {
                ListItem() {
                  this.scheduleCard(t)
                }
                .swipeAction({
                  end: {
                    builder: (): void => { this.deleteAction(t) },
                    onAction: (): void => { this.doDeleteSchedule(t); },
                    actionAreaDistance: 80
                  }
                })
              }, (t: ScheduleTask) => this.schedKey(t))
            }
            .width('100%')
            .height('100%')
            .scrollBar(BarState.Off)
            .padding({ bottom: 20 })
          }
        } else {
          Scroll() {
            Column() {
              if (this.buildItems().length === 0) {
                Text(this.emptyText())
                  .fontSize(14)
                  .fontColor(C_MUTED)
                  .margin({ top: 48 })
              } else {
                ForEach(this.buildItems(), (it: ListItem) => {
                  if (it.isHeader) {
                    this.headerRow(it)
                  } else {
                    this.sessionRow(it)
                  }
                }, (it: ListItem) => it.key)
              }
            }
            .width('100%')
            .padding({ bottom: 20 })
          }
          .width('100%')
          .height('100%')
          .scrollBar(BarState.Off)
          .align(Alignment.Top)
        }
      }
      .layoutWeight(1)
      .onRefreshing(() => {
        this.doRefresh();
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
