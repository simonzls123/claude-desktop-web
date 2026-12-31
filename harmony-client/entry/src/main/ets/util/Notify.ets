import { notificationManager } from '@kit.NotificationKit';
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ScheduleRun } from '../model/Models';

const NOTIFY_BUNDLE: string = 'com.juzika.claudedesktop';

// 本地通知：任务完成 / 出现审批按钮时提醒。
// 点击通知本体：打开 App 并直达对应会话（WantAgent parameters: sid/title）。
// 点击通知上的「允许/拒绝」等操作按钮：带 click_action/nid 参数，由 App 后台直接调桥 /api/click 完成审批。
export class Notify {
  static enabled: boolean = true;
  static lastActionsKey: string = '';

  static async ensurePermission(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      const ok: boolean = await notificationManager.isNotificationEnabled();
      if (ok) {
        return true;
      }
      await notificationManager.requestEnableNotification(ctx);
      return await notificationManager.isNotificationEnabled();
    } catch (e) {
      hilog.warn(0x0000, 'CDW', 'notify permission request failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  private static async makeAgent(sid: string, sessionTitle: string, action: string, nid: number,
    reqCode: number): Promise<WantAgent> {
    const params: Record<string, Object> = { 'sid': sid, 'title': sessionTitle, 'nid': nid };
    if (action.length > 0) {
      params['click_action'] = action;
    }
    const want: Want = {
      bundleName: NOTIFY_BUNDLE,
      abilityName: 'EntryAbility',
      parameters: params
    };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      operationType: wantAgent.OperationType.START_ABILITY,
      requestCode: reqCode,
      wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    return await wantAgent.getWantAgent(info);
  }

  static async publish(id: number, title: string, text: string, sid: string, sessionTitle: string,
    buttons?: notificationManager.NotificationActionButton[]): Promise<void> {
    try {
      const agent: WantAgent = await Notify.makeAgent(sid, sessionTitle, '', id, 100);
      const content: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text,
          additionalText: sessionTitle
        }
      };
      const req: notificationManager.NotificationRequest = {
        id: id,
        content: content,
        wantAgent: agent,
        tapDismissed: true
      };
      if (buttons !== undefined && buttons.length > 0) {
        req.actionButtons = buttons;
      }
      await notificationManager.publish(req);
    } catch (e) {
      hilog.warn(0x0000, 'CDW', 'notify publish failed: %{public}s', JSON.stringify(e));
    }
  }

  static async cancel(id: number): Promise<void> {
    try {
      await notificationManager.cancel(id);
    } catch (e) {
      // 忽略取消失败
    }
  }

  private static hashNum(s: string): number {
    let h: number = 0;
    for (let i: number = 0; i < s.length; i++) {
      h = (h * 31 + s.charCodeAt(i)) % 100000;
    }
    return h < 0 ? -h : h;
  }

  // 会话从 working 变为完成时调用（由布局状态变化触发，每次转换只调用一次）
  static notifyDone(sid: string, title: string): void {
    if (!Notify.enabled || sid.length === 0) {
      return;
    }
    const nid: number = 1000 + (Notify.hashNum(sid) % 8000);
    const t: string = title.length > 0 ? title : '会话';
    Notify.publish(nid, 'Claude 任务已完成', t + ' · 点击查看结果', sid, t);
  }

  // 定时任务的一次运行结束（成功/待确认等）：提醒并点击直达该次运行的会话
  static notifySchedule(taskTitle: string, run: ScheduleRun): void {
    if (!Notify.enabled || run.session.length === 0) {
      return;
    }
    const nid: number = 12000 + (Notify.hashNum(run.session) % 4000);
    const t: string = taskTitle.length > 0 ? taskTitle : '定时任务';
    let detail: string = run.summary ?? '';
    if (detail.length === 0) {
      if (run.status === 'needs_input') {
        detail = '需要你的处理';
      } else if (run.status === 'succeeded') {
        detail = '运行完成';
      } else {
        detail = '运行结束';
      }
    }
    if (detail.length > 110) {
      detail = detail.substring(0, 110) + '…';
    }
    const head: string = run.status === 'needs_input' ? '⏰ 定时任务待处理' : '⏰ 定时任务完成';
    Notify.publish(nid, head, t + '：' + detail, run.session, run.title.length > 0 ? run.title : t);
  }

  // 审批按钮（Allow/Deny 等）出现时提醒；按钮集合变化才再次提醒，清空后重置。
  // 通知上直接附「允许/拒绝」等操作按钮，点一下即可审批，无需进入 App。
  static notifyActions(acts: string[], sid: string, title: string): void {
    if (!Notify.enabled) {
      return;
    }
    if (acts.length === 0) {
      Notify.lastActionsKey = '';
      return;
    }
    const key: string = sid + '|' + acts.join('|');
    if (Notify.lastActionsKey === key) {
      return;
    }
    Notify.lastActionsKey = key;
    const nid: number = 9000 + (Notify.hashNum(sid.length > 0 ? sid : 'active') % 900);
    const t: string = title.length > 0 ? title : '当前会话';
    Notify.publishWithActions(nid, 'Claude 需要你的确认', acts.join(' / '), sid, t, acts);
  }

  private static async publishWithActions(id: number, title: string, text: string, sid: string,
    sessionTitle: string, acts: string[]): Promise<void> {
    try {
      const buttons: notificationManager.NotificationActionButton[] = [];
      const n: number = Math.min(acts.length, 3);
      for (let i: number = 0; i < n; i++) {
        const agent: WantAgent = await Notify.makeAgent(sid, sessionTitle, acts[i], id, 101 + i);
        const b: notificationManager.NotificationActionButton = { title: acts[i], wantAgent: agent };
        buttons.push(b);
      }
      await Notify.publish(id, title, text, sid, sessionTitle, buttons);
    } catch (e) {
      hilog.warn(0x0000, 'CDW', 'notify actions publish failed: %{public}s', JSON.stringify(e));
    }
  }

  static async test(ctx: common.UIAbilityContext): Promise<void> {
    await Notify.ensurePermission(ctx);
    await Notify.publish(9999, 'Claude 桌面', '测试通知：通知功能正常', '', '');
  }
}
