import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ActionsResp,
  AttachFile,
  NewResp,
  OkResp,
  ScheduleCreateReq,
  ScheduleOpResp,
  SchedulesResp,
  SendResp,
  SessionsResp,
  TranscriptResp
} from './Models';
import { Diag } from '../util/Diag';

interface SessionBody {
  session: string;
}

interface SendImage {
  data_b64: string;
}

interface SendFile {
  name: string;
  data_b64: string;
}

interface SendBody {
  session: string;
  text: string;
  images: SendImage[];
  files: SendFile[];
}

interface NewBody {
  ws: string;
  text: string;
}

interface NameBody {
  name: string;
}

interface ReqOpts {
  readTimeout?: number;
  retries?: number;
}

interface Attempt<T> {
  ok: boolean;
  value?: T;
  err?: string;
  retryable: boolean;
}

export class Api {
  static base: string = '';
  static token: string = '';
  static key: string = '';

  static request<T>(path: string, method: http.RequestMethod, body?: string, opts?: ReqOpts): Promise<T> {
    const readTimeout: number = opts !== undefined && opts.readTimeout !== undefined ? opts.readTimeout : 90000;
    const isGet: boolean = method === http.RequestMethod.GET;
    const retries: number = opts !== undefined && opts.retries !== undefined ? opts.retries : (isGet ? 1 : 0);
    return new Promise<T>((resolve: (value: T) => void, reject: (reason: Error) => void) => {
      let left: number = retries;
      const run = (): void => {
        Api.once<T>(path, method, body, readTimeout).then((r: Attempt<T>) => {
          if (r.ok) {
            resolve(r.value as T);
            return;
          }
          const msg: string = r.err !== undefined ? r.err : '未知错误';
          if (left > 0 && r.retryable) {
            left--;
            hilog.warn(0x0000, 'CDW', 'http %{public}s retry after failure: %{public}s', path, msg);
            setTimeout(() => {
              run();
            }, 800);
            return;
          }
          const cleanPath: string = path.split('?')[0];
          Diag.note((isGet ? 'GET ' : 'POST ') + cleanPath + ' 失败: ' + msg);
          reject(new Error(msg));
        }).catch(() => {
          reject(new Error('请求异常'));
        });
      };
      run();
    });
  }

  private static once<T>(path: string, method: http.RequestMethod, body: string | undefined,
    readTimeout: number): Promise<Attempt<T>> {
    const req = http.createHttp();
    const header: Record<string, string> = { 'X-Token': Api.token, 'X-Key': Api.key };
    if (body !== undefined) {
      header['Content-Type'] = 'application/json';
    }
    const options: http.HttpRequestOptions = {
      method: method,
      header: header,
      connectTimeout: 15000,
      readTimeout: readTimeout,
      expectDataType: http.HttpDataType.STRING
    };
    if (body !== undefined) {
      options.extraData = body;
    }
    return new Promise<Attempt<T>>((resolve: (value: Attempt<T>) => void, reject: (reason: Error) => void) => {
      req.request(Api.base + path, options).then((res: http.HttpResponse) => {
        const status: number = res.responseCode as number;
        const text: string = res.result as string;
        req.destroy();
        hilog.info(0x0000, 'CDW', 'http %{public}s -> %{public}d', path, status);
        if (status === 401) {
          resolve({ ok: false, err: '访问码或长密钥不正确（401）', retryable: false });
          return;
        }
        if (status === 429) {
          resolve({ ok: false, err: '请求过于频繁（429），请稍后再试', retryable: false });
          return;
        }
        if (status >= 500) {
          resolve({ ok: false, err: '服务器错误 (HTTP ' + status.toString() + ')', retryable: true });
          return;
        }
        try {
          const v: T = JSON.parse(text) as T;
          resolve({ ok: true, value: v, retryable: false });
        } catch (e) {
          resolve({ ok: false, err: '响应格式错误 (HTTP ' + status.toString() + ')', retryable: false });
        }
      }).catch((err: BusinessError) => {
        req.destroy();
        hilog.error(0x0000, 'CDW', 'http %{public}s FAIL code=%{public}d msg=%{public}s base=%{public}s',
          path, err.code, err.message ?? '', Api.base);
        resolve({ ok: false, err: Api.netHint(err.code, err.message ?? ''), retryable: true });
      });
    });
  }

  private static netHint(code: number, msg: string): string {
    const low: string = msg.toLowerCase();
    if (code === 2300028 || low.indexOf('timeout') >= 0 || low.indexOf('timed out') >= 0) {
      return '连接超时（' + code.toString() + '），请检查网络或服务器';
    }
    if (code === 2300006) {
      return '域名解析失败（' + code.toString() + '），请检查网络';
    }
    if (code === 2300007) {
      return '无法连接服务器（' + code.toString() + '）：地址不对或被拒绝';
    }
    if (code === 2300005) {
      return '代理连接失败（' + code.toString() + '）';
    }
    return '网络错误(' + code.toString() + '): ' + (msg.length > 0 ? msg : 'failed');
  }

  static ping(): Promise<OkResp> {
    const ro: ReqOpts = { readTimeout: 8000, retries: 0 };
    return Api.request<OkResp>('/api/ping', http.RequestMethod.GET, undefined, ro);
  }

  static getLayout(): Promise<SessionsResp> {
    return Api.request<SessionsResp>('/api/sessions', http.RequestMethod.GET);
  }

  static getSchedules(): Promise<SchedulesResp> {
    return Api.request<SchedulesResp>('/api/schedules', http.RequestMethod.GET);
  }

  // 新建/删除定时任务要经桌面端 Claude 助手会话调用官方工具，耗时可能 5~60 秒
  static createSchedule(body: ScheduleCreateReq): Promise<ScheduleOpResp> {
    const ro: ReqOpts = { readTimeout: 120000, retries: 0 };
    return Api.request<ScheduleOpResp>('/api/schedules/create', http.RequestMethod.POST, JSON.stringify(body), ro);
  }

  static deleteSchedule(id: string): Promise<ScheduleOpResp> {
    const body: string = JSON.stringify({ 'id': id });
    const ro: ReqOpts = { readTimeout: 120000, retries: 0 };
    return Api.request<ScheduleOpResp>('/api/schedules/delete', http.RequestMethod.POST, body, ro);
  }

  static getTranscript(sid: string, after: number): Promise<TranscriptResp> {
    return Api.request<TranscriptResp>(
      '/api/transcript?session=' + encodeURIComponent(sid) + '&after=' + after.toString(),
      http.RequestMethod.GET
    );
  }

  static getTranscriptBefore(sid: string, before: number, limit: number): Promise<TranscriptResp> {
    return Api.request<TranscriptResp>(
      '/api/transcript?session=' + encodeURIComponent(sid) + '&before=' + before.toString() +
        '&limit=' + limit.toString(),
      http.RequestMethod.GET
    );
  }

  static send(sid: string, text: string, images: string[], files: AttachFile[]): Promise<SendResp> {
    const imgs: SendImage[] = [];
    for (const b of images) {
      imgs.push({ data_b64: b });
    }
    const fout: SendFile[] = [];
    for (const f of files) {
      fout.push({ name: f.name, data_b64: f.data_b64 });
    }
    const body: SendBody = { session: sid, text: text, images: imgs, files: fout };
    // 带附件/图片时请求体可能几十 MB，弱网下传输较慢：单独放宽读超时（不自动重试，避免重复发送）
    const ro: ReqOpts = { readTimeout: 180000, retries: 0 };
    return Api.request<SendResp>('/api/send', http.RequestMethod.POST, JSON.stringify(body), ro);
  }

  static stopSess(sid: string): Promise<SendResp> {
    const body: SessionBody = { session: sid };
    return Api.request<SendResp>('/api/stop', http.RequestMethod.POST, JSON.stringify(body));
  }

  static openSess(sid: string): Promise<SendResp> {
    const body: SessionBody = { session: sid };
    return Api.request<SendResp>('/api/open', http.RequestMethod.POST, JSON.stringify(body));
  }

  static newSession(ws: string, text: string): Promise<NewResp> {
    const body: NewBody = { ws: ws, text: text };
    const ro: ReqOpts = { readTimeout: 120000 };
    return Api.request<NewResp>('/api/new', http.RequestMethod.POST, JSON.stringify(body), ro);
  }

  static getActions(): Promise<ActionsResp> {
    return Api.request<ActionsResp>('/api/actions', http.RequestMethod.GET);
  }

  static clickAction(name: string): Promise<SendResp> {
    const body: NameBody = { name: name };
    return Api.request<SendResp>('/api/click', http.RequestMethod.POST, JSON.stringify(body));
  }

  // 直接拉取文本/文件内容（非 JSON 响应，用于在 App 内查看 md 等文档）
  static fetchTextUrl(url: string, timeout: number = 30000): Promise<string> {
    const req = http.createHttp();
    return new Promise<string>((resolve: (value: string) => void, reject: (reason: Error) => void) => {
      req.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 15000,
        readTimeout: timeout,
        expectDataType: http.HttpDataType.STRING
      }).then((res: http.HttpResponse) => {
        const status: number = res.responseCode as number;
        const text: string = (res.result ?? '') as string;
        req.destroy();
        if (status >= 200 && status < 300) {
          resolve(text);
        } else {
          reject(new Error('HTTP ' + status.toString()));
        }
      }).catch((err: BusinessError) => {
        req.destroy();
        reject(new Error('网络错误(' + err.code.toString() + ')'));
      });
    });
  }

  static fileUrl(sid: string, p: string): string {
    return Api.base + '/api/file?session=' + encodeURIComponent(sid) +
      '&path=' + encodeURIComponent(p) + '&t=' + encodeURIComponent(Api.token) +
      '&k=' + encodeURIComponent(Api.key);
  }

  static embedUrl(sid: string, ref: string): string {
    return Api.base + '/api/embed?session=' + encodeURIComponent(sid) +
      '&ref=' + encodeURIComponent(ref) + '&t=' + encodeURIComponent(Api.token) +
      '&k=' + encodeURIComponent(Api.key);
  }

  // SSE 推送地址：streaming 请求无法带自定义头，凭据走查询参数 t/k（桥同样支持 X-Token/X-Key）
  static pushUrl(sid: string): string {
    let path: string = '/api/events?t=' + encodeURIComponent(Api.token) +
      '&k=' + encodeURIComponent(Api.key);
    if (sid.length > 0) {
      path += '&session=' + encodeURIComponent(sid) + '&sessions=0';
    }
    return Api.base + path;
  }
}
