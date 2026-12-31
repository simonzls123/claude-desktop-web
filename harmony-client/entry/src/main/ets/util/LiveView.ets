import { liveViewManager } from '@kit.LiveViewKit';
import { wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Diag } from './Diag';

// 实况窗（Live View Kit）：有会话在「进行中」时在状态栏胶囊/通知中心显示进度；
// 全部空闲时收起。event 需在华为 AGC 申请对应实况窗权益（未开通时 startLiveView 报
// 1003500005，这里会置 unsupported 并优雅降级，不影响其他功能）。
export class LiveView {
  static readonly EVENT: string = 'CLAUDE_TASK';
  static readonly ID: number = 20270101;
  private static seq: number = 0;
  private static active: boolean = false;
  private static unsupported: boolean = false;
  private static lastKey: string = '';
  private static iconPm: image.PixelMap | null = null;
  // 96x96 透明底橙色对话气泡小图标（PNG base64），实况窗胶囊必需 icon
  private static readonly ICON_B64: string = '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';

  private static async getIcon(): Promise<image.PixelMap> {
    if (LiveView.iconPm !== null) {
      return LiveView.iconPm;
    }
    const helper = new util.Base64Helper();
    const bytes: Uint8Array = helper.decodeSync(LiveView.ICON_B64);
    const src: image.ImageSource = image.createImageSource(bytes.buffer as ArrayBuffer);
    const pm: image.PixelMap = await src.createPixelMap();
    LiveView.iconPm = pm;
    return pm;
  }

  private static trim(s: string, n: number): string {
    return s.length > n ? s.substring(0, n - 1) + '…' : s;
  }

  private static async makeClick(): Promise<WantAgent> {
    const want: Want = { bundleName: 'com.juzika.claudedesktop', abilityName: 'EntryAbility' };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      operationType: wantAgent.OperationType.START_ABILITY,
      requestCode: 200,
      wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    return await wantAgent.getWantAgent(info);
  }

  static async sync(working: number, title: string): Promise<void> {
    if (LiveView.unsupported) {
      return;
    }
    try {
      const enabled: boolean = await liveViewManager.isLiveViewEnabled();
      if (!enabled) {
        LiveView.unsupported = true;
        Diag.note('实况窗未启用（isLiveViewEnabled=false）');
        return;
      }
      if (working > 0) {
        const shortTitle: string = LiveView.trim(title.length > 0 ? title : 'Claude 任务', 18);
        const key: string = working.toString() + '|' + shortTitle;
        if (LiveView.active && LiveView.lastKey === key) {
          return;
        }
        LiveView.seq++;
        const stateText: string = working > 1 ? ('进行中 ' + working.toString() + ' 个任务') : '进行中';
        const texts: liveViewManager.RichText[] = [];
        const t1: liveViewManager.RichText = { text: stateText };
        texts.push(t1);
        if (shortTitle.length > 0) {
          const t2: liveViewManager.RichText = { text: ' · ' + shortTitle };
          texts.push(t2);
        }
        const click: WantAgent = await LiveView.makeClick();
        const iconPm: image.PixelMap = await LiveView.getIcon();
        const capsule: liveViewManager.TextCapsule = {
          type: liveViewManager.CapsuleType.CAPSULE_TYPE_TEXT,
          status: 1,
          icon: iconPm,
          title: working > 1 ? ('进行中 ' + working.toString()) : '进行中',
          content: shortTitle,
          backgroundColor: '#FFC96442'
        };
        const layout: liveViewManager.PickupLayout = {
          layoutType: liveViewManager.LayoutType.LAYOUT_TYPE_PICKUP,
          title: stateText,
          content: shortTitle.length > 0 ? shortTitle : '点击查看',
          descPic: iconPm
        };
        const lv: liveViewManager.LiveView = {
          id: LiveView.ID,
          event: LiveView.EVENT,
          sequence: LiveView.seq,
          isMute: true,
          liveViewData: {
            primary: {
              title: 'Claude 桌面',
              content: texts,
              clickAction: click,
              layoutData: layout
            },
            capsule: capsule
          }
        };
        if (!LiveView.active) {
          const res: liveViewManager.LiveViewResult = await liveViewManager.startLiveView(lv);
          hilog.info(0x0000, 'CDW', 'liveview start resultCode=%{public}d msg=%{public}s', res.resultCode,
            JSON.stringify(res.message));
          LiveView.active = true;
        } else {
          const res: liveViewManager.LiveViewResult = await liveViewManager.updateLiveView(lv);
          hilog.info(0x0000, 'CDW', 'liveview update resultCode=%{public}d msg=%{public}s', res.resultCode,
            JSON.stringify(res.message));
        }
        LiveView.lastKey = key;
      } else if (LiveView.active) {
        LiveView.seq++;
        const stopClick: WantAgent = await LiveView.makeClick();
        const stopIcon: image.PixelMap = await LiveView.getIcon();
        const stopLayout: liveViewManager.PickupLayout = {
          layoutType: liveViewManager.LayoutType.LAYOUT_TYPE_PICKUP,
          title: '已空闲',
          content: '点击打开 Claude 桌面',
          descPic: stopIcon
        };
        const stop: liveViewManager.LiveView = {
          id: LiveView.ID,
          event: LiveView.EVENT,
          sequence: LiveView.seq,
          liveViewData: {
            primary: {
              title: 'Claude 桌面',
              clickAction: stopClick,
              layoutData: stopLayout
            }
          }
        };
        await liveViewManager.stopLiveView(stop);
        LiveView.active = false;
        LiveView.lastKey = '';
      }
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      hilog.warn(0x0000, 'CDW', 'liveview failed code=%{public}d msg=%{public}s', be.code, be.message ?? '');
      if (be.code === 1003500005 || be.code === 1003500004 || be.code === 1003500003 || be.code === 401) {
        LiveView.unsupported = true;
        Diag.note('实况窗不可用（' + be.code.toString() + '）：' + (be.message ?? ''));
      } else {
        Diag.note('实况窗失败（' + be.code.toString() + '）：' + (be.message ?? ''));
      }
    }
  }
}
