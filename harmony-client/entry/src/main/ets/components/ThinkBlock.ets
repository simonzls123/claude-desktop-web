import { Msg } from '../model/Models';
import { C_BORDER, C_MUTED } from '../util/Theme';

// 一个 assistant 回合的合并「思考过程」块：
//  - 默认折叠：单行显示最新思考内容（末尾约 90 字）预览；
//  - 点击展开完整内容，默认跟随滚动到底部；用户上滑阅读时不强制拉回，回到底部恢复跟随；
//  - 通过 @Link 订阅 msgs：文本增长只更新内容，组件实例（展开状态 / 滚动位置）不重建。
@Component
export struct ThinkBlock {
  @Link msgs: Msg[];
  @Prop ts: string = '';
  @State open: boolean = false;
  private scroller: Scroller = new Scroller();
  private follow: boolean = true;

  private cur(): Msg | undefined {
    for (const m of this.msgs) {
      if (m.kind === 'thinking' && (m.ts ?? '') === this.ts) {
        return m;
      }
    }
    return undefined;
  }

  private preview(m: Msg | undefined): string {
    const s: string = (m?.text ?? '').replace(/\s+/g, ' ').trim();
    if (s.length === 0) {
      return '（无内容）';
    }
    // 从末尾向前按显示宽度取约一行（半角=1、全角=2），保证单行里能看到最新内容
    let units: number = 0;
    let start: number = s.length;
    while (start > 0) {
      const c: number = s.charCodeAt(start - 1);
      const w: number = c > 0x2e7f ? 2 : 1;
      if (units + w > 52) {
        break;
      }
      units += w;
      start--;
    }
    if (start > 0 && start < s.length) {
      const c2: number = s.charCodeAt(start);
      if (c2 >= 0xDC00 && c2 <= 0xDFFF) {
        start++;
      }
    }
    return start > 0 ? '…' + s.substring(start) : s;
  }

  private toggle(): void {
    this.open = !this.open;
    if (this.open) {
      this.follow = true;
      setTimeout(() => {
        this.scroller.scrollEdge(Edge.Bottom);
      }, 60);
    }
  }

  build() {
    Row() {
      // 注意：外层 Column 不设左右 padding（ArkUI 在「带 padding 的 Column + 百分比宽度子项」下会把
      // 内容宽度算成 约束宽 - paddingLeft，导致文字超出/被裁切）；左右留白放到各子节点自身。
      Column() {
        Row() {
          Text(this.open ? '▾' : '▸')
            .fontSize(11)
            .fontColor(C_MUTED)
            .width(14)
            .textAlign(TextAlign.Center)
          Text('思考过程')
            .fontSize(12.5)
            .fontColor(C_MUTED)
            .fontWeight(FontWeight.Medium)
          Text(this.preview(this.cur()))
            .fontSize(12)
            .fontColor(C_MUTED)
            .opacity(0.8)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .margin({ left: 6 })
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 7, bottom: 7 })
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.toggle();
        })
        if (this.open) {
          Scroll(this.scroller) {
            Text(this.cur()?.text ?? '')
              .fontSize(12.5)
              .fontColor(C_MUTED)
              .lineHeight(19)
              .copyOption(CopyOptions.LocalDevice)
              .onAreaChange((oldValue: Area, newValue: Area) => {
                if (this.follow) {
                  this.scroller.scrollEdge(Edge.Bottom);
                }
              })
          }
          .margin({ left: 10, right: 10, bottom: 7 })
          .constraintSize({ maxHeight: 260 })
          .scrollBar(BarState.Auto)
          .align(Alignment.TopStart)
          .onScroll((xOffset: number, yOffset: number) => {
            if (yOffset < -1) {
              this.follow = false;
            }
          })
          .onReachEnd(() => {
            this.follow = true;
          })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .border({ width: 1, color: C_BORDER, style: BorderStyle.Dashed })
      .borderRadius(12)
      .constraintSize({ maxWidth: '92%' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 3, bottom: 3 })
  }
}
