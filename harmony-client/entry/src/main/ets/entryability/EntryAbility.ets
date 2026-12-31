import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { connection } from '@kit.NetworkKit';
import { systemShare } from '@kit.ShareKit';
import { Diag } from '../util/Diag';
import { SharePayload } from '../model/Models';

const TAG: string = 'ClaudeDesktop';
let netConn: connection.NetConnection | null = null;

function bump(key: string): void {
  const cur: number = AppStorage.get<number>(key) ?? 0;
  AppStorage.setOrCreate(key, cur + 1);
}

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'Ability onCreate');
    AppStorage.setOrCreate('fgTick', 0);
    AppStorage.setOrCreate('netTick', 0);
    AppStorage.setOrCreate('openSid', '');
    AppStorage.setOrCreate('openTitle', '');
    AppStorage.setOrCreate('openTick', 0);
    AppStorage.setOrCreate('clickAction', '');
    AppStorage.setOrCreate('clickSid', '');
    AppStorage.setOrCreate('clickTitle', '');
    AppStorage.setOrCreate('clickNid', 0);
    AppStorage.setOrCreate('actionTick', 0);
    AppStorage.setOrCreate('sharePayload', '');
    AppStorage.setOrCreate('shareTick', 0);
    this.handleOpenWant(want);
    // 监听网络变化：页面据此立即重建 SSE 推送并补齐消息（Wi-Fi/5G 切换、断网恢复）
    try {
      netConn = connection.createNetConnection();
      netConn.on('netAvailable', (data: connection.NetHandle) => {
        Diag.note('网络可用');
        bump('netTick');
      });
      netConn.on('netCapabilitiesChange', (data: connection.NetCapabilityInfo) => {
        bump('netTick');
      });
      netConn.on('netLost', (data: connection.NetHandle) => {
        Diag.note('网络断开');
        bump('netTick');
      });
      netConn.register((err: BusinessError) => {
        if (err) {
          hilog.warn(0x0000, TAG, 'net register failed: %{public}s', JSON.stringify(err));
        }
      });
    } catch (e) {
      hilog.warn(0x0000, TAG, 'net monitor init failed');
    }
  }

  onForeground(): void {
    bump('fgTick');
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleOpenWant(want);
  }

  // 三类入口：① 通知操作按钮（click_action → 后台直接审批）② 点通知/服务卡片（sid → 打开对应会话）③ 系统分享（sendData）
  private handleOpenWant(want: Want): void {
    try {
      const action: string = want.action ?? '';
      if (action === 'ohos.want.action.sendData' || action === 'ohos.want.action.sendMultipleData') {
        this.handleShareWant(want);
        return;
      }
      const params: Record<string, Object> | undefined = want.parameters;
      if (params === undefined) {
        return;
      }
      const sidObj: Object | undefined = params['sid'];
      const titleObj: Object | undefined = params['title'];
      const sid: string = sidObj !== undefined ? sidObj as string : '';
      const title: string = titleObj !== undefined ? titleObj as string : '';
      const actObj: Object | undefined = params['click_action'];
      if (actObj !== undefined) {
        const act: string = actObj as string;
        if (act.length > 0) {
          const nidObj: Object | undefined = params['nid'];
          const nid: number = nidObj !== undefined ? nidObj as number : 0;
          AppStorage.setOrCreate('clickAction', act);
          AppStorage.setOrCreate('clickSid', sid);
          AppStorage.setOrCreate('clickTitle', title);
          AppStorage.setOrCreate('clickNid', nid);
          bump('actionTick');
          return;
        }
      }
      if (sid.length > 0) {
        AppStorage.setOrCreate('openSid', sid);
        AppStorage.setOrCreate('openTitle', title);
        bump('openTick');
      }
    } catch (e) {
      hilog.warn(0x0000, TAG, 'handleOpenWant failed');
    }
  }

  // 系统分享：优先用 Share Kit 的 getSharedData，失败时回退读取 want.parameters
  private async handleShareWant(want: Want): Promise<void> {
    try {
      let text: string = '';
      const uris: string[] = [];
      try {
        const data: systemShare.SharedData = await systemShare.getSharedData(want);
        const records: systemShare.SharedRecord[] = data.getRecords();
        for (const r of records) {
          if (r.content !== undefined && r.content.length > 0) {
            text += (text.length > 0 ? '\n' : '') + r.content;
          }
          if (r.uri !== undefined && r.uri.length > 0 && !uris.includes(r.uri)) {
            uris.push(r.uri);
          }
        }
      } catch (e) {
        // 回退到 want.parameters 解析
      }
      const params: Record<string, Object> | undefined = want.parameters;
      if (params !== undefined) {
        if (text.length === 0) {
          const keys: string[] = ['shareText', 'ohos.want.params.TEXT', 'ohos.extra.param.key.shareText', 'content'];
          for (const k of keys) {
            const v: Object | undefined = params[k];
            if (v !== undefined && typeof v === 'string' && (v as string).length > 0) {
              text = v as string;
              break;
            }
          }
        }
        const st: Object | undefined = params['ability.params.stream'];
        if (st !== undefined) {
          if (Array.isArray(st)) {
            const arr: string[] = st as string[];
            for (const u of arr) {
              if (u.length > 0 && !uris.includes(u)) {
                uris.push(u);
              }
            }
          } else if (typeof st === 'string' && (st as string).length > 0 && !uris.includes(st as string)) {
            uris.push(st as string);
          }
        }
      }
      if (text.length === 0 && uris.length === 0) {
        return;
      }
      const payload: SharePayload = { text: text, uris: uris };
      AppStorage.setOrCreate('sharePayload', JSON.stringify(payload));
      bump('shareTick');
    } catch (e) {
      hilog.warn(0x0000, TAG, 'handleShareWant failed');
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
    });
  }
}
