interface RemindItem {
  id: string;
  title: string;
  when: string;
  at: string;
}

let remindStorage = new LocalStorage();

@Entry(remindStorage)
@Component
struct RemindCard {
  @LocalStorageProp('doing') doing: string = '空闲';
  @LocalStorageProp('sid') sid: string = '';
  @LocalStorageProp('title') title: string = '';
  @LocalStorageProp('remind') remind: string = '';
  @LocalStorageProp('remindWhen') remindWhen: string = '';
  @LocalStorageProp('remindId') remindId: string = '';
  @LocalStorageProp('remindAt') remindAt: string = '';
  @LocalStorageProp('remindList') remindList: string = '';
  @LocalStorageProp('lastRun') lastRun: string = '';

  private items(): RemindItem[] {
    try {
      const arr: RemindItem[] = JSON.parse(this.remindList) as RemindItem[];
      if (Array.isArray(arr) && arr.length > 0) {
        return arr;
      }
    } catch (e) {
      // 忽略解析错误
    }
    if (this.remind.length > 0) {
      const one: RemindItem = { id: this.remindId, title: this.remind, when: this.remindWhen, at: this.remindAt };
      return [one];
    }
    return [];
  }

  private hasItem(i: number): boolean {
    return this.items().length > i;
  }

  private titleAt(i: number): string {
    const a: RemindItem[] = this.items();
    return i < a.length ? a[i].title : '';
  }

  private whenAt(i: number): string {
    const a: RemindItem[] = this.items();
    return i < a.length ? a[i].when : '';
  }

  private idAt(i: number): string {
    const a: RemindItem[] = this.items();
    return i < a.length ? a[i].id : '';
  }

  private atAt(i: number): string {
    const a: RemindItem[] = this.items();
    return i < a.length ? a[i].at : '';
  }

  private headTitle(): string {
    const n: number = this.items().length;
    if (n > 1) {
      return '定时提醒 · ' + n.toString() + ' 个';
    }
    return '定时提醒';
  }

  build() {
    Column() {
      Row() {
        Text('⏰')
          .fontSize(14)
        Text(this.headTitle())
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor('#C96442')
          .margin({ left: 4 })
          .layoutWeight(1)
        Text('刷新')
          .fontSize(11)
          .fontColor('#8A8578')
          .padding({ left: 8, right: 2, top: 2, bottom: 2 })
          .onClick(() => {
            postCardAction(this, { action: 'message', params: { msg: 'refresh' } });
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.items().length === 0) {
        Column() {
          Text('暂无待触发的提醒')
            .fontSize(18)
            .fontWeight(FontWeight.Medium)
            .fontColor('#7A756A')
            .textAlign(TextAlign.Center)
          if (this.lastRun.length > 0) {
            Text(this.lastRun)
              .fontSize(11)
              .fontColor('#9A958C')
              .maxLines(2)
              .textAlign(TextAlign.Center)
              .margin({ top: 6 })
          }
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.items().length === 1) {
        Column() {
          Text(this.remind)
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor('#1F1E1C')
            .maxLines(3)
            .textAlign(TextAlign.Center)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.remindWhen)
            .fontSize(14)
            .fontColor('#C96442')
            .maxLines(2)
            .textAlign(TextAlign.Center)
            .margin({ top: 8 })
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        Column({ space: 6 }) {
        if (this.hasItem(0)) {
          Row() {
            Column() {
              Text(this.titleAt(0))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1F1E1C')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.whenAt(0))
                .fontSize(11)
                .fontColor('#C96442')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Button('知道了')
              .fontSize(11)
              .height(28)
              .padding({ left: 11, right: 11 })
              .backgroundColor('#C96442')
              .fontColor('#FFFFFF')
              .borderRadius(14)
              .margin({ left: 8 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { msg: 'ack', id: this.idAt(0), at: this.atAt(0) }
                });
              })
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 10, right: 8, top: 4, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .borderRadius(12)
          .border({ width: 1, color: '#E6E2D8' })
          .alignItems(VerticalAlign.Center)
        }
        if (this.hasItem(1)) {
          Row() {
            Column() {
              Text(this.titleAt(1))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1F1E1C')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.whenAt(1))
                .fontSize(11)
                .fontColor('#C96442')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Button('知道了')
              .fontSize(11)
              .height(28)
              .padding({ left: 11, right: 11 })
              .backgroundColor('#C96442')
              .fontColor('#FFFFFF')
              .borderRadius(14)
              .margin({ left: 8 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { msg: 'ack', id: this.idAt(1), at: this.atAt(1) }
                });
              })
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 10, right: 8, top: 4, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .borderRadius(12)
          .border({ width: 1, color: '#E6E2D8' })
          .alignItems(VerticalAlign.Center)
        }
        if (this.hasItem(2)) {
          Row() {
            Column() {
              Text(this.titleAt(2))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1F1E1C')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.whenAt(2))
                .fontSize(11)
                .fontColor('#C96442')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Button('知道了')
              .fontSize(11)
              .height(28)
              .padding({ left: 11, right: 11 })
              .backgroundColor('#C96442')
              .fontColor('#FFFFFF')
              .borderRadius(14)
              .margin({ left: 8 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { msg: 'ack', id: this.idAt(2), at: this.atAt(2) }
                });
              })
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 10, right: 8, top: 4, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .borderRadius(12)
          .border({ width: 1, color: '#E6E2D8' })
          .alignItems(VerticalAlign.Center)
        }
        if (this.hasItem(3)) {
          Row() {
            Column() {
              Text(this.titleAt(3))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1F1E1C')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.whenAt(3))
                .fontSize(11)
                .fontColor('#C96442')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Button('知道了')
              .fontSize(11)
              .height(28)
              .padding({ left: 11, right: 11 })
              .backgroundColor('#C96442')
              .fontColor('#FFFFFF')
              .borderRadius(14)
              .margin({ left: 8 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { msg: 'ack', id: this.idAt(3), at: this.atAt(3) }
                });
              })
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 10, right: 8, top: 4, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .borderRadius(12)
          .border({ width: 1, color: '#E6E2D8' })
          .alignItems(VerticalAlign.Center)
        }
        if (this.hasItem(4)) {
          Row() {
            Column() {
              Text(this.titleAt(4))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1F1E1C')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.whenAt(4))
                .fontSize(11)
                .fontColor('#C96442')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Button('知道了')
              .fontSize(11)
              .height(28)
              .padding({ left: 11, right: 11 })
              .backgroundColor('#C96442')
              .fontColor('#FFFFFF')
              .borderRadius(14)
              .margin({ left: 8 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { msg: 'ack', id: this.idAt(4), at: this.atAt(4) }
                });
              })
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 10, right: 8, top: 4, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .borderRadius(12)
          .border({ width: 1, color: '#E6E2D8' })
          .alignItems(VerticalAlign.Center)
        }
        if (this.hasItem(5)) {
          Row() {
            Column() {
              Text(this.titleAt(5))
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1F1E1C')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
              Text(this.whenAt(5))
                .fontSize(11)
                .fontColor('#C96442')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 2 })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Button('知道了')
              .fontSize(11)
              .height(28)
              .padding({ left: 11, right: 11 })
              .backgroundColor('#C96442')
              .fontColor('#FFFFFF')
              .borderRadius(14)
              .margin({ left: 8 })
              .onClick(() => {
                postCardAction(this, {
                  action: 'message',
                  params: { msg: 'ack', id: this.idAt(5), at: this.atAt(5) }
                });
              })
          }
          .layoutWeight(1)
          .width('100%')
          .padding({ left: 10, right: 8, top: 4, bottom: 4 })
          .backgroundColor('#FFFFFF')
          .borderRadius(12)
          .border({ width: 1, color: '#E6E2D8' })
          .alignItems(VerticalAlign.Center)
        }
          if (this.items().length > 6) {
            Text('还有 ' + (this.items().length - 6).toString() + ' 个，打开 App 查看')
              .fontSize(10.5)
              .fontColor('#9A958C')
              .width('100%')
              .textAlign(TextAlign.Center)
          }
        }
        .layoutWeight(1)
        .width('100%')
        .margin({ top: 8 })
        .justifyContent(FlexAlign.SpaceBetween)
      }

      if (this.items().length === 1) {
        Row() {
          Button('知道了')
            .fontSize(13)
            .height(34)
            .layoutWeight(1)
            .backgroundColor('#C96442')
            .fontColor('#FFFFFF')
            .borderRadius(17)
            .onClick(() => {
              postCardAction(this, {
                action: 'message',
                params: { msg: 'ack', id: this.remindId, at: this.remindAt }
              });
            })
          Text('打开 ›')
            .fontSize(12)
            .fontColor('#C96442')
            .padding({ left: 12, right: 4, top: 6, bottom: 6 })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        Row() {
          Text(this.doing)
            .fontSize(11)
            .fontColor('#C96442')
            .layoutWeight(1)
          Text('打开 ›')
            .fontSize(12)
            .fontColor('#C96442')
            .padding({ left: 8, top: 4, bottom: 4 })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
    .padding(14)
    .backgroundColor('#FAF9F5')
    .borderRadius(16)
    .onClick(() => {
      postCardAction(this, {
        action: 'router',
        bundleName: 'com.juzika.claudedesktop',
        abilityName: 'EntryAbility',
        params: { sid: this.sid, title: this.title }
      });
    })
  }
}
