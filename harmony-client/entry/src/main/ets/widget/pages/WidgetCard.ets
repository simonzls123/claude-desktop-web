let storage = new LocalStorage();

@Entry(storage)
@Component
struct WidgetCard {
  @LocalStorageProp('doing') doing: string = '空闲';
  @LocalStorageProp('latest') latest: string = '点击打开 Claude 桌面';
  @LocalStorageProp('sid') sid: string = '';
  @LocalStorageProp('title') title: string = '';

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
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 6 })
        .width('100%')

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
      .margin({ top: 8 })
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
