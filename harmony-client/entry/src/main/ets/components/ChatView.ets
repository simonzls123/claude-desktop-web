import { util } from '@kit.ArkTS';
import { common, Want } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { promptAction } from '@kit.ArkUI';
import { Api } from '../model/Api';
import { FileRef, ImgRef, Msg, SendResp, TranscriptResp } from '../model/Models';
import { MdBlock, MdSpan, parseMd } from '../util/Md';
import { statusColor } from '../util/Fmt';
import {
  C_ACCENT,
  C_BG,
  C_BORDER,
  C_BUBBLE_A,
  C_BUSY,
  C_CODE_BG,
  C_LINK,
  C_MUTED,
  C_PANEL,
  C_TAG_BG,
  C_TEXT,
  C_USER_INK
} from '../util/Theme';

@Component
export struct ChatView {
  @Prop sid: string = '';
  @Prop sessionTitle: string = '';
  onBack: () => void = () => {};
  onOpenDev: (port: number) => void = (port: number) => {};
  @State msgs: Msg[] = [];
  @State status: string = 'offline';
  @State title: string = '';
  @State actions: string[] = [];
  @State inputText: string = '';
  @State pendingText: string = '';
  @State pendingImgs: string[] = [];
  @State sending: boolean = false;
  @State loading: boolean = true;
  private base: number = 0;
  private userCountAtSend: number = 0;
  private pollTimer: number = -1;
  private actionsTimer: number = -1;
  private scroller: Scroller = new Scroller();
  private follow: boolean = true;
  private lastOffset: number = 0;

  aboutToAppear(): void {
    this.loadInitial();
  }

  aboutToDisappear(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    if (this.actionsTimer >= 0) {
      clearInterval(this.actionsTimer);
      this.actionsTimer = -1;
    }
  }

  private countUser(): number {
    let c: number = 0;
    for (const m of this.msgs) {
      if (m.role === 'user') {
        c++;
      }
    }
    return c;
  }

  private scrollBottom(force: boolean = false): void {
    if (!force && !this.follow) {
      return;
    }
    this.follow = true;
    setTimeout(() => {
      this.scroller.scrollEdge(Edge.Bottom);
    }, 80);
  }

  private onScrolled(yOffset: number): void {
    if (yOffset + 2 < this.lastOffset) {
      this.follow = false;
    }
    this.lastOffset = yOffset;
  }

  async loadInitial(): Promise<void> {
    this.loading = true;
    try {
      const data: TranscriptResp = await Api.getTranscript(this.sid, 0);
      this.base = data.start;
      this.msgs = data.messages ?? [];
      this.status = data.status ?? 'offline';
      if (data.session !== undefined && data.session.title !== undefined && data.session.title.length > 0) {
        this.title = data.session.title;
      }
      this.loading = false;
      this.follow = true;
      this.lastOffset = 0;
      this.scrollBottom(true);
      this.pollTimer = setInterval(() => {
        this.poll();
      }, 900);
      this.actionsTimer = setInterval(() => {
        this.pollActions();
      }, 2200);
      this.pollActions();
    } catch (e) {
      this.loading = false;
      promptAction.showToast({ message: '加载失败: ' + (e as Error).message });
    }
  }

  async poll(): Promise<void> {
    if (this.loading) {
      return;
    }
    try {
      const after: number = this.msgs.length > 0 ? this.base + this.msgs.length : 0;
      const data: TranscriptResp = await Api.getTranscript(this.sid, after);
      const incoming: Msg[] = data.messages ?? [];
      const start: number = data.start;
      let changed: boolean = false;
      let merged: Msg[] = [];
      if (this.msgs.length === 0 && this.base === 0) {
        this.base = start;
        merged = incoming;
        changed = incoming.length > 0;
      } else if (start < this.base || start > this.base + this.msgs.length) {
        this.base = start;
        merged = incoming;
        changed = true;
      } else {
        const cut: number = start - this.base;
        merged = this.msgs.slice(0, cut).concat(incoming);
        changed = merged.length !== this.msgs.length;
        if (!changed && merged.length > 0 && this.msgs.length > 0) {
          const nl: Msg = merged[merged.length - 1];
          const ol: Msg = this.msgs[this.msgs.length - 1];
          if ((nl.text ?? '') !== (ol.text ?? '') || (nl.caption ?? '') !== (ol.caption ?? '')) {
            changed = true;
          }
        }
      }
      if (changed) {
        this.msgs = merged;
      }
      if (this.pendingText.length > 0 && this.countUser() > this.userCountAtSend) {
        this.pendingText = '';
      }
      const newStatus: string = data.status ?? 'offline';
      if (newStatus !== this.status) {
        this.status = newStatus;
      }
      if (data.session !== undefined && data.session.title !== undefined &&
        data.session.title.length > 0 && data.session.title !== this.title) {
        this.title = data.session.title;
      }
      if (changed) {
        this.scrollBottom();
      }
    } catch (e) {
      // 忽略轮询瞬时错误
    }
  }

  async pollActions(): Promise<void> {
    if (this.status !== 'working') {
      if (this.actions.length > 0) {
        this.actions = [];
      }
      return;
    }
    try {
      const data = await Api.getActions();
      const acts: string[] = data.actions ?? [];
      if (JSON.stringify(acts) !== JSON.stringify(this.actions)) {
        this.actions = acts;
      }
    } catch (e) {
      // 忽略
    }
  }

  async doSend(): Promise<void> {
    const text: string = this.inputText.trim();
    const imgs: string[] = this.pendingImgs.slice();
    if (this.sending || (text.length === 0 && imgs.length === 0)) {
      return;
    }
    this.sending = true;
    this.pendingText = text.length > 0 ? text : '［图片］';
    this.userCountAtSend = this.countUser();
    this.scrollBottom(true);
    try {
      const res: SendResp = await Api.send(this.sid, text, imgs);
      if (!res.ok) {
        throw new Error(res.error ?? '发送失败');
      }
      this.inputText = '';
      this.pendingImgs = [];
      promptAction.showToast({ message: imgs.length > 0 ? '已发送（含图片）' : '已发送到桌面端' });
      setTimeout(() => {
        this.poll();
      }, 350);
      setTimeout(() => {
        this.poll();
      }, 1400);
    } catch (e) {
      this.pendingText = '';
      promptAction.showToast({ message: '发送失败: ' + (e as Error).message });
    } finally {
      this.sending = false;
    }
  }

  async doStop(): Promise<void> {
    try {
      const res: SendResp = await Api.stopSess(this.sid);
      if (!res.ok) {
        throw new Error(res.error ?? '停止失败');
      }
      promptAction.showToast({ message: '已请求停止' });
      setTimeout(() => {
        this.poll();
      }, 500);
    } catch (e) {
      promptAction.showToast({ message: '停止失败: ' + (e as Error).message });
    }
  }

  async clickAct(name: string): Promise<void> {
    try {
      const res: SendResp = await Api.clickAction(name);
      if (!res.ok) {
        throw new Error(res.error ?? '操作失败');
      }
      promptAction.showToast({ message: '已点击: ' + name });
      setTimeout(() => {
        this.poll();
      }, 400);
      setTimeout(() => {
        this.pollActions();
      }, 900);
    } catch (e) {
      promptAction.showToast({ message: '操作失败: ' + (e as Error).message });
    }
  }

  async pickImages(): Promise<void> {
    try {
      const remain: number = 4 - this.pendingImgs.length;
      if (remain <= 0) {
        promptAction.showToast({ message: '一次最多 4 张图片' });
        return;
      }
      const opt = new photoAccessHelper.PhotoSelectOptions();
      opt.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      opt.maxSelectNumber = remain;
      const picker = new photoAccessHelper.PhotoViewPicker();
      const result = await picker.select(opt);
      const added: string[] = [];
      for (const uri of result.photoUris) {
        try {
          const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
          const stat = fs.statSync(file.fd);
          if (stat.size > 20 * 1024 * 1024) {
            promptAction.showToast({ message: '图片过大（上限 20MB）' });
            fs.closeSync(file);
            continue;
          }
          const buf = new ArrayBuffer(stat.size);
          fs.readSync(file.fd, buf);
          fs.closeSync(file);
          const helper = new util.Base64Helper();
          added.push(helper.encodeToStringSync(new Uint8Array(buf)));
        } catch (e) {
          promptAction.showToast({ message: '读取图片失败' });
        }
      }
      if (added.length > 0) {
        this.pendingImgs = this.pendingImgs.concat(added);
      }
    } catch (e) {
      promptAction.showToast({ message: '选择图片失败' });
    }
  }

  private resolveLink(href: string): string {
    const h: string = href.trim();
    let port: number = 0;
    let path: string = '';
    let isDev: boolean = false;
    const dm: RegExpMatchArray | null = h.match(/^devweb:\/\/(\d{2,5})(\/.*)?$/i);
    if (dm !== null) {
      port = Number.parseInt(dm[1], 10);
      path = dm[2] ?? '/';
      isDev = true;
    } else {
      const lm: RegExpMatchArray | null =
        h.match(/^https?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d{2,5})(\/.*)?$/i);
      if (lm !== null) {
        port = Number.parseInt(lm[1], 10);
        path = lm[2] ?? '/';
        isDev = true;
      }
    }
    if (isDev) {
      const sep: string = path.indexOf('?') >= 0 ? '&' : '?';
      const auth: string = sep + 't=' + encodeURIComponent(Api.token) + '&k=' + encodeURIComponent(Api.key);
      if (port === 8787) {
        return Api.base + path + auth;
      }
      if (port < 1024 || port > 65535) {
        return '';
      }
      return Api.base + '/web/' + port.toString() + path + auth;
    }
    if (h.startsWith('http://') || h.startsWith('https://')) {
      return h;
    }
    if (h.startsWith('/web/')) {
      const sep: string = h.indexOf('?') >= 0 ? '&' : '?';
      return Api.base + h + sep + 't=' + encodeURIComponent(Api.token) + '&k=' + encodeURIComponent(Api.key);
    }
    return '';
  }

  private devPortOf(href: string): number {
    const h: string = href.trim();
    let m: RegExpMatchArray | null = h.match(/^devweb:\/\/(\d{2,5})(?:[\/?#]|$)/i);
    if (m !== null) {
      return this.validDevPort(Number.parseInt(m[1], 10));
    }
    m = h.match(/^https?:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d{2,5})(?:[\/?#]|$)/i);
    if (m !== null) {
      return this.validDevPort(Number.parseInt(m[1], 10));
    }
    m = h.match(/^\/web\/(\d{2,5})(?:[\/?#]|$)/i);
    if (m !== null) {
      return this.validDevPort(Number.parseInt(m[1], 10));
    }
    return 0;
  }

  private validDevPort(p: number): number {
    if (p >= 1024 && p <= 65535 && p !== 8787) {
      return p;
    }
    return 0;
  }

  private openLink(href: string): void {
    const dp: number = this.devPortOf(href);
    if (dp > 0) {
      this.onOpenDev(dp);
      return;
    }
    const url: string = this.resolveLink(href);
    if (url.length === 0) {
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url
    };
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    ctx.startAbility(want).then(() => {
    }).catch((err: Error) => {
      promptAction.showToast({ message: '打开失败: ' + (err.message ?? '') });
    });
  }

  @Builder
  spansText(spans: MdSpan[], fsSize: number, fw: FontWeight, color: string) {
    Text() {
      ForEach(spans, (s: MdSpan) => {
        Span(s.text)
          .fontWeight(s.bold ? FontWeight.Bold : FontWeight.Normal)
          .fontColor(s.code ? C_ACCENT : (s.link ? C_LINK : color))
          .textBackgroundStyle({ color: s.code ? C_TAG_BG : Color.Transparent, radius: 4 })
          .decoration({ type: s.link ? TextDecorationType.Underline : TextDecorationType.None })
          .onClick(() => {
            if (s.link && s.href.length > 0) {
              this.openLink(s.href);
            }
          })
      }, (s: MdSpan, si: number) => si.toString() + '|' + s.text)
    }
    .fontSize(fsSize)
    .fontWeight(fw)
    .fontColor(color)
    .lineHeight(fsSize + 8)
  }

  @Builder
  mdBlock(b: MdBlock) {
    if (b.kind === 'code') {
      Text(b.text)
        .fontSize(12.5)
        .fontColor(C_TEXT)
        .fontFamily('monospace')
        .backgroundColor(C_CODE_BG)
        .borderRadius(8)
        .padding(10)
        .margin({ top: 4, bottom: 6 })
    } else if (b.kind === 'hr') {
      Divider().color(C_BORDER).margin({ top: 6, bottom: 6 })
    } else if (b.kind === 'li') {
      Row() {
        Text('•').fontSize(15).fontColor(C_MUTED).width(14).margin({ top: 2 })
        Column() {
          this.spansText(b.spans, 15, FontWeight.Normal, C_TEXT)
        }
        .alignItems(HorizontalAlign.Start)
      }
      .alignItems(VerticalAlign.Top)
      .margin({ top: 2, bottom: 2 })
    } else {
      Column() {
        this.spansText(
          b.spans,
          b.kind === 'h1' ? 17 : (b.kind === 'h2' ? 16 : 15),
          b.kind.startsWith('h') ? FontWeight.Bold : FontWeight.Normal,
          b.kind === 'quote' ? C_MUTED : C_TEXT
        )
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ top: b.kind.startsWith('h') ? 8 : 2, bottom: 4 })
    }
  }

  @Builder
  filesView(m: Msg) {
    Column() {
      ForEach(m.files ?? [], (f: FileRef) => {
        if (f.image) {
          Image(Api.fileUrl(this.sid, f.path))
            .width('100%')
            .aspectRatio(1.6)
            .objectFit(ImageFit.Contain)
            .borderRadius(10)
            .backgroundColor(C_CODE_BG)
            .margin({ bottom: 6 })
        } else {
          Text('📄 ' + f.name)
            .fontSize(13)
            .fontColor(C_TEXT)
            .backgroundColor(C_BUBBLE_A)
            .borderRadius(10)
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .width('100%')
            .margin({ bottom: 6 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }, (f: FileRef, i: number) => i.toString() + '|' + f.path)
      if ((m.caption ?? '').length > 0) {
        Text(m.caption ?? '').fontSize(12).fontColor(C_MUTED).width('100%')
      }
    }
    .width('92%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  userView(m: Msg) {
    Row() {
      Column() {
        if ((m.images ?? []).length > 0) {
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(m.images ?? [], (im: ImgRef) => {
              Image(Api.embedUrl(this.sid, im.ref))
                .width(110)
                .height(110)
                .objectFit(ImageFit.Cover)
                .borderRadius(10)
                .margin({ right: 4, bottom: 4 })
            }, (im: ImgRef) => im.ref)
          }
        }
        if ((m.text ?? '').length > 0) {
          Text(m.text ?? '')
            .fontSize(15)
            .fontColor(C_USER_INK)
            .lineHeight(22)
        }
      }
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(C_ACCENT)
      .borderRadius(16)
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '86%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.End)
    .margin({ top: 3, bottom: 3 })
  }

  @Builder
  assistantView(m: Msg) {
    Row() {
      Column() {
        ForEach(parseMd(m.text ?? ''), (b: MdBlock) => {
          this.mdBlock(b)
        }, (b: MdBlock, bi: number) => bi.toString() + '|' + b.kind + '|' + b.text.length.toString())
      }
      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      .backgroundColor(C_BUBBLE_A)
      .borderRadius(16)
      .border({ width: 1, color: C_BORDER })
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ maxWidth: '92%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 3, bottom: 3 })
  }

  @Builder
  msgItem(m: Msg) {
    if (m.kind === 'files') {
      Row() {
        this.filesView(m)
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)
      .margin({ top: 3, bottom: 3 })
    } else if (m.role === 'user') {
      this.userView(m)
    } else {
      this.assistantView(m)
    }
  }

  build() {
    Column() {
      Row() {
        Text('‹').fontSize(30).fontColor(C_TEXT).width(36).height(36).textAlign(TextAlign.Center)
          .onClick(() => {
            this.onBack();
          })
        Text(this.title.length > 0 ? this.title : this.sessionTitle)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.status === 'working') {
          Text('■').fontSize(13).fontColor(C_BUSY).width(34).height(34).textAlign(TextAlign.Center)
            .onClick(() => {
              this.doStop();
            })
        }
        Text('●').fontSize(12).fontColor(statusColor(this.status)).margin({ left: 4, right: 10 })
      }
      .width('100%')
      .height(50)
      .padding({ left: 6, right: 4 })
      .backgroundColor(C_PANEL)
      .border({ width: { bottom: 1 }, color: C_BORDER })
      .alignItems(VerticalAlign.Center)

      if (this.loading) {
        Text('加载中…').fontSize(14).fontColor(C_MUTED).margin({ top: 40 })
        Blank()
      } else {
        Scroll(this.scroller) {
          Column() {
            ForEach(this.msgs, (m: Msg) => {
              this.msgItem(m)
            }, (m: Msg, i: number) => i.toString() + '|' + m.role + '|' + m.kind + '|' +
            (m.text ?? '').substring(0, 24) + '|' + (m.text ?? '').length.toString())
            if (this.pendingText.length > 0) {
              Row() {
                Text(this.pendingText)
                  .fontSize(15)
                  .fontColor(C_USER_INK)
                  .lineHeight(22)
                  .constraintSize({ maxWidth: '86%' })
                  .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                  .backgroundColor(C_ACCENT)
                  .borderRadius(16)
                  .opacity(0.6)
              }
              .width('100%')
              .justifyContent(FlexAlign.End)
              .margin({ top: 3, bottom: 3 })
            }
            if (this.status === 'working') {
              Text('● Claude 正在处理…').fontSize(12).fontColor(C_MUTED).width('100%').margin({ top: 6, bottom: 6 })
            }
          }
          .width('100%')
          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
        .backgroundColor(C_BG)
        .onScroll((xOffset: number, yOffset: number) => {
          this.onScrolled(yOffset);
        })
        .onScrollEdge((side: Edge) => {
          if (side === Edge.Bottom) {
            this.follow = true;
          }
        })
      }

      if (this.actions.length > 0) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.actions, (a: string) => {
            Button(a)
              .fontSize(13)
              .height(32)
              .backgroundColor(Color.Transparent)
              .fontColor(C_ACCENT)
              .border({ width: 1, color: C_ACCENT })
              .borderRadius(16)
              .margin({ right: 6, bottom: 6 })
              .onClick(() => {
                this.clickAct(a);
              })
          }, (a: string) => a)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6 })
        .backgroundColor(C_PANEL)
      }

      if (this.pendingImgs.length > 0) {
        Row() {
          ForEach(this.pendingImgs, (b: string, idx: number) => {
            Image('data:image/jpeg;base64,' + b)
              .width(52)
              .height(52)
              .borderRadius(8)
              .objectFit(ImageFit.Cover)
              .margin({ right: 8 })
              .onClick(() => {
                const copy: string[] = this.pendingImgs.slice();
                copy.splice(idx, 1);
                this.pendingImgs = copy;
              })
          }, (b: string, idx: number) => idx.toString() + '|' + b.length.toString())
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6 })
        .backgroundColor(C_PANEL)
      }

      Row() {
        Button('📷')
          .fontSize(18)
          .width(40)
          .height(40)
          .backgroundColor(Color.Transparent)
          .fontColor(C_TEXT)
          .onClick(() => {
            this.pickImages();
          })
        TextInput({ text: this.inputText, placeholder: '给桌面端的这个会话发消息…' })
          .placeholderColor(C_MUTED)
          .fontColor(C_TEXT)
          .backgroundColor(C_CODE_BG)
          .borderRadius(18)
          .layoutWeight(1)
          .height(40)
          .margin({ left: 2, right: 8 })
          .onChange((v: string) => {
            this.inputText = v;
          })
        Button(this.sending ? '发送中…' : '发送')
          .fontSize(14)
          .height(40)
          .borderRadius(20)
          .backgroundColor(C_ACCENT)
          .fontColor(C_USER_INK)
          .enabled(!this.sending)
          .onClick(() => {
            this.doSend();
          })
      }
      .width('100%')
      .padding({ left: 6, right: 10, top: 6, bottom: 8 })
      .backgroundColor(C_PANEL)
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
