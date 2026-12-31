import { common } from '@kit.AbilityKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { preferences } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Api } from '../model/Api';
import { LayoutSection, ScheduleTask, SessionNode } from '../model/Models';

interface RemindEntry {
  id: string;
  title: string;
  when: string;
  at: string;
}

// 服务卡片数据：App 在前台时把最新布局/定时任务推给卡片；卡片自己也能在收到“刷新”事件时直接请求桥。
// 绑定字段：doing（进行中 N / 空闲）、latest（最新进行中或最近会话标题）、sid/title（点击卡片直达的会话）、
// remind/remindWhen/remindId/remindAt（下一个待触发提醒与「知道了」所需参数）、lastRun（上次运行结果）。
export class Widget {
  private static prefsOf(ctx: common.Context): preferences.Preferences | null {
    try {
      return preferences.getPreferencesSync(ctx, { name: 'cdw' });
    } catch (e) {
      return null;
    }
  }

  private static pad2(n: number): string {
    return n < 10 ? '0' + n.toString() : n.toString();
  }

  // 下次运行时间的友好文案（今天/明天 HH:mm，其他 M/D HH:mm）
  private static fmtWhen(ms: number, now: number): string {
    const d: Date = new Date(ms);
    const n: Date = new Date(now);
    const hm: string = Widget.pad2(d.getHours()) + ':' + Widget.pad2(d.getMinutes());
    if (d.toDateString() === n.toDateString()) {
      return '今天 ' + hm;
    }
    const tmr: Date = new Date(now + 86400000);
    if (d.toDateString() === tmr.toDateString()) {
      return '明天 ' + hm;
    }
    return (d.getMonth() + 1).toString() + '/' + d.getDate().toString() + ' ' + hm;
  }

  private static fmtLeft(ms: number, now: number): string {
    const diff: number = ms - now;
    if (diff <= 0) {
      return '即将';
    }
    const mins: number = Math.floor(diff / 60000);
    if (mins < 1) {
      return '不到 1 分钟';
    }
    if (mins < 60) {
      return '还有 ' + mins.toString() + ' 分钟';
    }
    const hours: number = Math.floor(mins / 60);
    if (hours < 24) {
      return '还有 ' + hours.toString() + ' 小时 ' + (mins % 60).toString() + ' 分';
    }
    const days: number = Math.floor(hours / 24);
    return '还有 ' + days.toString() + ' 天 ' + (hours % 24).toString() + ' 小时';
  }

  // 已点「知道了」的记录：任务 id -> 当时的下次运行时间（下次时间变了提醒会重新出现）。
  // 用独立 JSON 文件而不是 prefs：卡片扩展进程与 App 进程共享 prefs 会互相覆盖缓存。
  private static acksPath(ctx: common.Context): string {
    return ctx.filesDir + '/remind_acks.json';
  }

  private static schedPath(ctx: common.Context): string {
    return ctx.filesDir + '/remind_sched.json';
  }

  static loadAcks(ctx: common.Context): Record<string, number> {
    try {
      const s: string = fs.readTextSync(Widget.acksPath(ctx));
      const o: Record<string, number> = JSON.parse(s) as Record<string, number>;
      return o;
    } catch (e) {
      return {};
    }
  }

  private static saveAcks(ctx: common.Context, acks: Record<string, number>): void {
    try {
      const file = fs.openSync(Widget.acksPath(ctx),
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, JSON.stringify(acks));
      fs.closeSync(file);
    } catch (e) {
      // 忽略存储错误
    }
  }

  private static loadSchedCache(ctx: common.Context): ScheduleTask[] {
    try {
      const s: string = fs.readTextSync(Widget.schedPath(ctx));
      const arr: ScheduleTask[] = JSON.parse(s) as ScheduleTask[];
      return Array.isArray(arr) ? arr : [];
    } catch (e) {
      return [];
    }
  }

  private static saveSchedCache(ctx: common.Context, tasks: ScheduleTask[]): void {
    try {
      const file = fs.openSync(Widget.schedPath(ctx),
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, JSON.stringify(tasks));
      fs.closeSync(file);
    } catch (e) {
      // 忽略存储错误
    }
  }

  // 从定时任务里挑出未被「知道了」消掉的待触发提醒（按时间排序；remind* 为最近一条，remindList 为列表 JSON）
  static computeRemind(schedules: ScheduleTask[], acks: Record<string, number>): Record<string, string> {
    const now: number = Date.now();
    const pending: ScheduleTask[] = [];
    for (const t of (schedules ?? [])) {
      if (!t.enabled || t.nextRunAt <= now) {
        continue;
      }
      const acked: number | undefined = acks[t.id];
      if (acked !== undefined && acked === t.nextRunAt) {
        continue;
      }
      pending.push(t);
    }
    pending.sort((a: ScheduleTask, b: ScheduleTask): number => a.nextRunAt - b.nextRunAt);
    const entries: RemindEntry[] = [];
    for (const t of pending.slice(0, 20)) {
      entries.push({
        id: t.id,
        title: t.title,
        when: Widget.fmtWhen(t.nextRunAt, now) + ' · ' + Widget.fmtLeft(t.nextRunAt, now),
        at: t.nextRunAt.toString()
      });
    }
    const out: Record<string, string> = {
      'remind': '', 'remindWhen': '', 'remindId': '', 'remindAt': '',
      'remindList': JSON.stringify(entries)
    };
    if (pending.length > 0) {
      const first: ScheduleTask = pending[0];
      out['remind'] = first.title;
      out['remindWhen'] = Widget.fmtWhen(first.nextRunAt, now) + ' · ' + Widget.fmtLeft(first.nextRunAt, now) +
        (pending.length > 1 ? ' · 共 ' + pending.length.toString() + ' 个' : '');
      out['remindId'] = first.id;
      out['remindAt'] = first.nextRunAt.toString();
    }
    return out;
  }

  private static lastRunText(schedules: ScheduleTask[]): string {
    let text: string = '';
    let lastAt: number = -1;
    for (const t of (schedules ?? [])) {
      for (const r of (t.runs ?? [])) {
        if (r.status === 'running') {
          continue;
        }
        if (r.lastActivityAt > lastAt) {
          lastAt = r.lastActivityAt;
          let sm: string = r.summary ?? '';
          if (sm.length > 24) {
            sm = sm.substring(0, 24) + '…';
          }
          if (sm.length > 0) {
            text = '上次：' + t.title + ' · ' + sm;
          } else {
            text = '上次：' + t.title + ' · 已运行';
          }
        }
      }
    }
    return text;
  }

  static computeRecord(layout: LayoutSection[], schedules?: ScheduleTask[],
    acks?: Record<string, number>): Record<string, string> {
    let working: number = 0;
    let topSid: string = '';
    let topTitle: string = '';
    let recentSid: string = '';
    let recentTitle: string = '';
    let recentAt: number = -1;
    const stack: SessionNode[] = [];
    for (const sec of layout) {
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
    while (stack.length > 0) {
      const n: SessionNode = stack.pop() as SessionNode;
      if (n.status === 'working') {
        working++;
        if (topSid.length === 0) {
          topSid = n.id;
          topTitle = n.title;
        }
      }
      if (n.sortAt > recentAt) {
        recentAt = n.sortAt;
        recentSid = n.id;
        recentTitle = n.title;
      }
      for (const c of n.children) {
        stack.push(c);
      }
    }
    const tasks: ScheduleTask[] = schedules ?? [];
    const ackMap: Record<string, number> = acks ?? {};
    const rm: Record<string, string> = Widget.computeRemind(tasks, ackMap);
    const rec: Record<string, string> = {
      'doing': working > 0 ? ('进行中 ' + working.toString()) : '空闲',
      'latest': working > 0 ? (topTitle.length > 0 ? topTitle : '点击查看') :
        (recentTitle.length > 0 ? ('最近：' + recentTitle) : '暂无会话'),
      'sid': working > 0 ? topSid : recentSid,
      'title': working > 0 ? topTitle : recentTitle,
      'remind': rm['remind'],
      'remindWhen': rm['remindWhen'],
      'remindId': rm['remindId'],
      'remindAt': rm['remindAt'],
      'remindList': rm['remindList'],
      'lastRun': Widget.lastRunText(tasks)
    };
    return rec;
  }

  private static formIdsOf(prefs: preferences.Preferences): string[] {
    try {
      const idsJson: string = prefs.getSync('formIds', '[]') as string;
      return JSON.parse(idsJson) as string[];
    } catch (e) {
      return [];
    }
  }

  private static async updateForms(ids: string[], rec: Record<string, string>): Promise<void> {
    for (const id of ids) {
      try {
        await formProvider.updateForm(id, formBindingData.createFormBindingData(rec));
      } catch (e) {
        hilog.warn(0x0000, 'CDW', 'widget updateForm failed: %{public}s', JSON.stringify(e));
      }
    }
  }

  private static async pushToForms(prefs: preferences.Preferences, rec: Record<string, string>): Promise<void> {
    try {
      prefs.putSync('card_cache', JSON.stringify(rec));
      prefs.flush();
    } catch (e) {
      // 忽略缓存错误
    }
    await Widget.updateForms(Widget.formIdsOf(prefs), rec);
  }

  // App 收到会话布局/定时任务更新（推送/轮询）后调用：更新缓存并刷新桌面卡片
  static refreshAll(ctx: common.Context, layout: LayoutSection[], schedules?: ScheduleTask[]): void {
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null) {
      return;
    }
    const acks: Record<string, number> = Widget.loadAcks(ctx);
    const rec: Record<string, string> = Widget.computeRecord(layout, schedules ?? [], acks);
    Widget.saveSchedCache(ctx, schedules ?? []);
    Widget.pushToForms(prefs, rec);
  }

  // 卡片上点「知道了」：记住该任务这次的下次运行时间，立即从所有卡片消掉，并把下一个未读提醒顶上来
  static async ackReminder(ctx: common.Context, id: string, at: number): Promise<void> {
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null || id.length === 0) {
      return;
    }
    const acks: Record<string, number> = Widget.loadAcks(ctx);
    acks[id] = at;
    Widget.saveAcks(ctx, acks);
    const rec: Record<string, string> = Widget.cachedCardData(ctx);
    const tasks: ScheduleTask[] = Widget.loadSchedCache(ctx);
    const rm: Record<string, string> = Widget.computeRemind(tasks, acks);
    rec['remind'] = rm['remind'];
    rec['remindWhen'] = rm['remindWhen'];
    rec['remindId'] = rm['remindId'];
    rec['remindAt'] = rm['remindAt'];
    rec['remindList'] = rm['remindList'];
    await Widget.updateForms(Widget.formIdsOf(prefs), rec);
  }

  static cachedCardData(ctx: common.Context): Record<string, string> {
    const def: Record<string, string> = {
      'doing': '空闲', 'latest': '点击打开 Claude 桌面', 'sid': '', 'title': '',
      'remind': '', 'remindWhen': '', 'remindId': '', 'remindAt': '', 'remindList': '', 'lastRun': ''
    };
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null) {
      return def;
    }
    try {
      const s: string = prefs.getSync('card_cache', '') as string;
      if (s.length > 0) {
        return JSON.parse(s) as Record<string, string>;
      }
    } catch (e) {
      // 忽略缓存解析错误
    }
    return def;
  }

  static rememberFormId(ctx: common.Context, formId: string): void {
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null) {
      return;
    }
    try {
      const idsJson: string = prefs.getSync('formIds', '[]') as string;
      const ids: string[] = JSON.parse(idsJson) as string[];
      if (!ids.includes(formId)) {
        ids.push(formId);
        prefs.putSync('formIds', JSON.stringify(ids));
        prefs.flush();
      }
    } catch (e) {
      // 忽略
    }
  }

  static forgetFormId(ctx: common.Context, formId: string): void {
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null) {
      return;
    }
    try {
      const idsJson: string = prefs.getSync('formIds', '[]') as string;
      const ids: string[] = JSON.parse(idsJson) as string[];
      const next: string[] = ids.filter((x: string) => x !== formId);
      prefs.putSync('formIds', JSON.stringify(next));
      prefs.flush();
    } catch (e) {
      // 忽略
    }
  }

  // 卡片自己在 FormExtensionAbility 里刷新：读取 App 保存的服务器地址与凭据，直接请求桥的 /api/sessions 与 /api/schedules
  static async refreshForm(ctx: common.Context, formId: string): Promise<void> {
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null) {
      return;
    }
    const base: string = prefs.getSync('base', '') as string;
    const token: string = prefs.getSync('token', '') as string;
    const key: string = prefs.getSync('key', '') as string;
    let rec: Record<string, string>;
    if (base.length === 0 || token.length === 0 || key.length === 0) {
      rec = {
        'doing': '未配置', 'latest': '请先打开 App 完成设置', 'sid': '', 'title': '',
        'remind': '', 'remindWhen': '', 'remindId': '', 'remindAt': '', 'remindList': '', 'lastRun': ''
      };
    } else {
      Api.base = base;
      Api.token = token;
      Api.key = key;
      try {
        const resp = await Api.getLayout();
        let tasks: ScheduleTask[] = [];
        try {
          const sr = await Api.getSchedules();
          tasks = sr.tasks ?? [];
        } catch (e) {
          tasks = [];
        }
        const acks: Record<string, number> = Widget.loadAcks(ctx);
        rec = Widget.computeRecord(resp.layout ?? [], tasks, acks);
        Widget.saveSchedCache(ctx, tasks);
      } catch (e) {
        rec = {
          'doing': '未连接', 'latest': '点击打开 App 或稍后点刷新', 'sid': '', 'title': '',
          'remind': '', 'remindWhen': '', 'remindId': '', 'remindAt': '', 'remindList': '', 'lastRun': ''
        };
      }
    }
    try {
      await formProvider.updateForm(formId, formBindingData.createFormBindingData(rec));
    } catch (e) {
      hilog.warn(0x0000, 'CDW', 'widget refreshForm update failed: %{public}s', JSON.stringify(e));
    }
  }
}
