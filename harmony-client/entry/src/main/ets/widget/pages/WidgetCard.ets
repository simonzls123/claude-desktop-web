let storage = new LocalStorage();

@Entry(storage)
@Component
struct WidgetCard {
  @LocalStorageProp('doing') doing: string = '空闲';
  @LocalStorageProp('latest') latest: string = '点击打开 Claude 桌面';
  @LocalStorageProp('sid') sid: string = '';
  @LocalStorageProp('title') title: string = '';
  @LocalStorageProp('remind') remind: string = '';
  @LocalStorageProp('remindWhen') remindWhen: string = '';
  @LocalStorageProp('remindId') remindId: string = '';
  @LocalStorageProp('remindAt') remindAt: string = '';
  @LocalStorageProp('lastRun') lastRun: string = '';

  build() {
    Column() {
      Row() {
        Text('Claude 桌面')
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor('#1F1E1C')
          .layoutWeight(1)
        Text(this.doing)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#C96442')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Text(this.latest)
        .fontSize(12)
        .fontColor('#6B6860')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 3 })
        .width('100%')

      if (this.remind.length > 0) {
        Row() {
          Text('⏰')
            .fontSize(12)
            .margin({ right: 4 })
          Column() {
            Text(this.remind)
              .fontSize(12.5)
              .fontWeight(FontWeight.Bold)
              .fontColor('#1F1E1C')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
            Text(this.remindWhen)
              .fontSize(10)
              .fontColor('#C96442')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Button('知道了')
            .fontSize(10)
            .height(22)
            .padding({ left: 8, right: 8 })
            .backgroundColor('#C96442')
            .fontColor('#FFFFFF')
            .borderRadius(11)
            .margin({ left: 6 })
            .onClick(() => {
              postCardAction(this, {
                action: 'message',
                params: { msg: 'ack', id: this.remindId, at: this.remindAt }
              });
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .margin({ top: 5 })
      }

      if (this.lastRun.length > 0) {
        Text(this.lastRun)
          .fontSize(10.5)
          .fontColor('#7A756A')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 3 })
          .width('100%')
      }

      Row() {
        Button('刷新')
          .fontSize(11)
          .height(24)
          .backgroundColor('#EFEBE1')
          .fontColor('#1F1E1C')
          .onClick(() => {
            postCardAction(this, { action: 'message', params: { msg: 'refresh' } });
          })
        Blank()
        Text('打开 ›')
          .fontSize(11)
          .fontColor('#C96442')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .margin({ top: 4 })
    }
    .width('100%')
    .height('100%')
    .padding(12)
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
