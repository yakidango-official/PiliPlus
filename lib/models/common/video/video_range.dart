/// 画面的亮度和颜色怎样表示
enum VideoRange {
  sdr,

  /// 包括能当普通的 HDR 显示的杜比视界
  hdr,

  /// 杜比视界 Profile 5。颜色要按每一帧附带的说明还原，只有支持它的解码器和屏幕会，
  /// 播放器不会，显示出来发绿发紫
  dolbyVision5;

  bool get isHdr => this != sdr;
}
