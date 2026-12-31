import { preferences } from '@kit.ArkData';
import { DoneInfo, LayoutSection, SessionNode, Workspace } from '../model/Models';
import {
  baseName,
  countAll,
  countNodes,
  fmtTime,
  liveCount,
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
  onOpen: (sid: string, title: string) => void = (sid: string, title: string) => {};
  onNew: (ws: string) => void = (ws: string) => {};
  onRefresh: () => Promise<void> = () => Promise.resolve();
  @State closedGroups: string[] = [];
  @State openNodes: string[] = [];
  @State keyword: string = '';
  @State filterMode: string = 'active';
  @State refreshing: boolean = false;
  private prefs: preferences.Preferences | null = null;

  aboutToAppear(): void {
    try {
      this.prefs = preferences.getPreferencesSync(getContext(this), { name: 'cdw' });
      const cg: string = this.prefs.getSync('closedGroups', '[]') as string;
      this.closedGroups = JSON.parse(cg) as string[];
      const on: string = this.prefs.getSync('openNodes', '[]') as string;
      this.openNodes = JSON.parse(on) as string[];
    } catch (e) {
      this.closedGroups = [];
      this.openNodes = [];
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

  private doRefresh(): void {
    this.onRefresh().then(() => {
      this.refreshing = false;
    }).catch(() => {
      this.refreshing = false;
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
    return it.key.startsWith('w|') || it.key.startsWith('d|');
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
    return '没有会话';
  }

  private hintLine(): string {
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
        if (this.hasWorkingChild(it.node)) {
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
    }
    .width('100%')
    .padding({ left: 14 + it.depth * 16, right: 14, top: it.depth > 0 ? 8 : 10, bottom: it.depth > 0 ? 8 : 10 })
    .border({ width: { bottom: 1 }, color: C_BORDER })
    .onClick(() => { this.onOpen(it.node.id, it.node.title); })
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
          Text('进行中 ' + this.workingTotal().toString() +
            (this.doneList.length > 0 ? ' · 完成 ' + this.doneList.length.toString() : ''))
            .fontSize(13)
            .fontWeight(this.filterMode === 'active' ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.filterMode === 'active' ? C_ACCENT : C_MUTED)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .backgroundColor(this.filterMode === 'active' ? C_PANEL : Color.Transparent)
            .borderRadius(8)
            .onClick(() => { this.filterMode = 'active'; })
          Text('默认')
            .fontSize(13)
            .fontWeight(this.filterMode === 'all' ? FontWeight.Bold : FontWeight.Normal)
            .fontColor(this.filterMode === 'all' ? C_TEXT : C_MUTED)
            .padding({ left: 14, right: 14, top: 6, bottom: 6 })
            .backgroundColor(this.filterMode === 'all' ? C_PANEL : Color.Transparent)
            .borderRadius(8)
            .onClick(() => { this.filterMode = 'all'; })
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
      Refresh({ refreshing: $$this.refreshing }) {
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
