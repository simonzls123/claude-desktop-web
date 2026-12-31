import { common } from '@kit.AbilityKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Api } from '../model/Api';
import { LayoutSection, SessionNode } from '../model/Models';

// 服务卡片数据：App 在前台时把最新布局推给卡片；卡片自己也能在收到“刷新”事件时直接请求桥。
// 绑定字段：doing（进行中 N / 空闲）、latest（最新进行中或最近会话标题）、sid/title（点击卡片直达的会话）。
export class Widget {
  private static prefsOf(ctx: common.Context): preferences.Preferences | null {
    try {
      return preferences.getPreferencesSync(ctx, { name: 'cdw' });
    } catch (e) {
      return null;
    }
  }

  static computeRecord(layout: LayoutSection[]): Record<string, string> {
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
    const rec: Record<string, string> = {
      'doing': working > 0 ? ('进行中 ' + working.toString()) : '空闲',
      'latest': working > 0 ? (topTitle.length > 0 ? topTitle : '点击查看') :
        (recentTitle.length > 0 ? ('最近：' + recentTitle) : '暂无会话'),
      'sid': working > 0 ? topSid : recentSid,
      'title': working > 0 ? topTitle : recentTitle
    };
    return rec;
  }

  private static async pushToForms(prefs: preferences.Preferences, rec: Record<string, string>): Promise<void> {
    try {
      prefs.putSync('card_cache', JSON.stringify(rec));
      prefs.flush();
    } catch (e) {
      // 忽略缓存错误
    }
    let ids: string[] = [];
    try {
      const idsJson: string = prefs.getSync('formIds', '[]') as string;
      ids = JSON.parse(idsJson) as string[];
    } catch (e) {
      ids = [];
    }
    for (const id of ids) {
      try {
        await formProvider.updateForm(id, formBindingData.createFormBindingData(rec));
      } catch (e) {
        hilog.warn(0x0000, 'CDW', 'widget updateForm failed: %{public}s', JSON.stringify(e));
      }
    }
  }

  // App 收到会话布局更新（推送/轮询）后调用：更新缓存并刷新桌面卡片
  static refreshAll(ctx: common.Context, layout: LayoutSection[]): void {
    const prefs: preferences.Preferences | null = Widget.prefsOf(ctx);
    if (prefs === null) {
      return;
    }
    const rec: Record<string, string> = Widget.computeRecord(layout);
    Widget.pushToForms(prefs, rec);
  }

  static cachedCardData(ctx: common.Context): Record<string, string> {
    const def: Record<string, string> = { 'doing': '空闲', 'latest': '点击打开 Claude 桌面', 'sid': '', 'title': '' };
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

  // 卡片自己在 FormExtensionAbility 里刷新：读取 App 保存的服务器地址与凭据，直接请求桥的 /api/sessions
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
      rec = { 'doing': '未配置', 'latest': '请先打开 App 完成设置', 'sid': '', 'title': '' };
    } else {
      Api.base = base;
      Api.token = token;
      Api.key = key;
      try {
        const resp = await Api.getLayout();
        rec = Widget.computeRecord(resp.layout ?? []);
        try {
          prefs.putSync('card_cache', JSON.stringify(rec));
          prefs.flush();
        } catch (e) {
          // 忽略缓存错误
        }
      } catch (e) {
        rec = { 'doing': '未连接', 'latest': '点击打开 App 或稍后点刷新', 'sid': '', 'title': '' };
      }
    }
    try {
      await formProvider.updateForm(formId, formBindingData.createFormBindingData(rec));
    } catch (e) {
      hilog.warn(0x0000, 'CDW', 'widget refreshForm update failed: %{public}s', JSON.stringify(e));
    }
  }
}
