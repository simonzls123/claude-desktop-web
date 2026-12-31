import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { connection } from '@kit.NetworkKit';
import { Diag } from '../util/Diag';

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

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
    });
  }
}
