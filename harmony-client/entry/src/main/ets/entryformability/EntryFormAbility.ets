import { FormExtensionAbility, formBindingData } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Widget } from '../util/Widget';

interface CardMsg {
  msg?: string;
  id?: string;
  at?: number | string;
}

// 桌面服务卡片的提供方：负责下发初始数据、响应卡片上的“刷新”按钮与系统定时更新。
export default class EntryFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    try {
      let formId: string = '';
      const params: Record<string, Object> | undefined = want.parameters;
      if (params !== undefined) {
        const v: Object | undefined = params['ohos.extra.param.key.form_identity'];
        if (v !== undefined) {
          formId = v as string;
        }
      }
      if (formId.length > 0) {
        Widget.rememberFormId(this.context, formId);
      }
      return formBindingData.createFormBindingData(Widget.cachedCardData(this.context));
    } catch (e) {
      hilog.warn(0x0000, 'CDW', 'onAddForm failed: %{public}s', JSON.stringify(e));
      const def: Record<string, string> = { 'doing': '空闲', 'latest': '点击打开 Claude 桌面', 'sid': '', 'title': '', 'remind': '', 'remindWhen': '', 'remindId': '', 'remindAt': '', 'remindList': '', 'lastRun': '' };
      return formBindingData.createFormBindingData(def);
    }
  }

  onFormEvent(formId: string, message: string): void {
    const raw: string = message ?? '';
    if (raw.indexOf('ack') >= 0) {
      let id: string = '';
      let at: number = 0;
      try {
        const o: CardMsg = JSON.parse(raw) as CardMsg;
        if (o.id !== undefined) {
          id = String(o.id);
        }
        if (o.at !== undefined) {
          at = Number(o.at);
        }
      } catch (e) {
        id = '';
      }
      if (id.length > 0) {
        Widget.ackReminder(this.context, id, at);
        return;
      }
    }
    if (raw.length === 0 || raw.indexOf('refresh') >= 0) {
      Widget.refreshForm(this.context, formId);
    }
  }

  onUpdateForm(formId: string, wantParams?: Record<string, Object>): void {
    Widget.refreshForm(this.context, formId);
  }

  onRemoveForm(formId: string): void {
    Widget.forgetFormId(this.context, formId);
  }
}
