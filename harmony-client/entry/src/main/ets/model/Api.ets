import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ActionsResp,
  AttachFile,
  NewResp,
  OkResp,
  SendResp,
  SessionsResp,
  TranscriptResp
} from './Models';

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

export class Api {
  static base: string = '';
  static token: string = '';
  static key: string = '';

  static request<T>(path: string, method: http.RequestMethod, body?: string): Promise<T> {
    const req = http.createHttp();
    const header: Record<string, string> = { 'X-Token': Api.token, 'X-Key': Api.key };
    if (body !== undefined) {
      header['Content-Type'] = 'application/json';
    }
    const options: http.HttpRequestOptions = {
      method: method,
      header: header,
      connectTimeout: 15000,
      readTimeout: 90000,
      expectDataType: http.HttpDataType.STRING
    };
    if (body !== undefined) {
      options.extraData = body;
    }
    return new Promise<T>((resolve: (value: T) => void, reject: (reason: Error) => void) => {
      req.request(Api.base + path, options).then((res: http.HttpResponse) => {
        const status: number = res.responseCode as number;
        const text: string = res.result as string;
        req.destroy();
        hilog.info(0x0000, 'CDW', 'http %{public}s -> %{public}d', path, status);
        if (status === 401) {
          reject(new Error('访问码或长密钥不正确（401）'));
          return;
        }
        try {
          resolve(JSON.parse(text) as T);
        } catch (e) {
          reject(new Error('响应格式错误 (HTTP ' + status + ')'));
        }
      }).catch((err: BusinessError) => {
        req.destroy();
        hilog.error(0x0000, 'CDW', 'http %{public}s FAIL code=%{public}d msg=%{public}s base=%{public}s',
          path, err.code, err.message ?? '', Api.base);
        reject(new Error('网络错误(' + err.code + '): ' + (err.message ?? 'failed')));
      });
    });
  }

  static ping(): Promise<OkResp> {
    return Api.request<OkResp>('/api/ping', http.RequestMethod.GET);
  }

  static getLayout(): Promise<SessionsResp> {
    return Api.request<SessionsResp>('/api/sessions', http.RequestMethod.GET);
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
    return Api.request<SendResp>('/api/send', http.RequestMethod.POST, JSON.stringify(body));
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
    return Api.request<NewResp>('/api/new', http.RequestMethod.POST, JSON.stringify(body));
  }

  static getActions(): Promise<ActionsResp> {
    return Api.request<ActionsResp>('/api/actions', http.RequestMethod.GET);
  }

  static clickAction(name: string): Promise<SendResp> {
    const body: NameBody = { name: name };
    return Api.request<SendResp>('/api/click', http.RequestMethod.POST, JSON.stringify(body));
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
