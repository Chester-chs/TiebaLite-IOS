// TiebaImageSettingsViewController —— 图片与流量
//
// 分组：图片加载（策略/清晰度）→ 图片显示（隐藏媒体/多图网格/渐显/暗化/搜索页比例）
// → 水印（样式/开关）→ 视频（自动播放 + 页脚）。
// [2026-12-10 设置页重排]「图片显示」里除「暗化」外的四项原在「媒体与隐私」页，随「图片的事
// 都在图片页」搬过来；键名、默认档、白名单都没变。
import UIKit

final class TiebaImageSettingsViewController: TiebaFormPageController {
  private static let loadTypes: [(value: String, label: String)] = [
    ("smart_origin", "智能省流量"), ("all_origin", "始终高质量"), ("all_no", "始终无图"),
  ]
  private static let dataSaver: [(value: String, label: String)] = [
    ("origin", "原图（最清晰，费流量）"), ("high", "高清（默认，省流量）"), ("lite", "省流（最省流量）"),
  ]
  private static let watermarks: [(value: String, label: String)] = [
    ("none", "不添加"), ("username", "用户名"), ("forum_name", "吧名"),
  ]
  /// 搜索结果卡图片比例（issue #16）：只影响显示宽高比，不额外下载字节。
  private static let searchImageRatios: [(value: String, label: String)] = [
    ("original", "原始比例"), ("square", "正方形 1:1"), ("portrait", "竖图 9:16"),
  ]

  /// 旧开关 searchImagePortrait916 只在新键缺失时用来推断默认档。
  private static func currentSearchImageRatio() -> String {
    TiebaPreferences.string(
      "searchImageRatio",
      allowed: searchImageRatios.map(\.value),
      default: TiebaPreferences.bool("searchImagePortrait916", default: false)
        ? "portrait" : "original")
  }

  /// 设置首页入口行的第二行：加载策略 + 大图清晰度。
  static func summary() -> String {
    let load = TiebaPreferences.string(
      "imageLoadType", allowed: loadTypes.map(\.value), default: "smart_origin")
    let quality = TiebaPreferences.string(
      "dataSaverMode", allowed: dataSaver.map(\.value), default: "high")
    let loadLabel = loadTypes.first { $0.value == load }?.label ?? load
    let qualityLabel: String
    switch quality {
    case "origin": qualityLabel = "原图"
    case "lite": qualityLabel = "省流"
    default: qualityLabel = "高清"
    }
    return "\(loadLabel) · 大图\(qualityLabel)"
  }

  /// 本页展示的全部偏好键（行 id 与键逐字同名；在屏时被别处改写要即时回推）。
  private static let preferenceKeys = [
    "imageLoadType", "dataSaverMode", "imageWatermark", "imageWatermarkEnabled",
    "imageDarkenWhenNight", "videoAutoplay",
    "hideMedia", "imageGridLayout", "imageFadeIn", "searchImageRatio", "searchImagePortrait916",
  ]

  /// 偏好订阅句柄：TiebaPreferenceObservation 释放即自动注销（RAII），
  /// 页面不再在 deinit 里手写 removeObserver。
  private var prefToken: TiebaPreferenceObservation?


  override func viewDidLoad() {
    super.viewDidLoad()
    // 在屏时被别处改写就就地回推行值（选择器仍过白名单，与 makeSections 同规则）。
    prefToken = TiebaPreferenceChange.observe(keys: Self.preferenceKeys) { [weak self] in
      self?.refreshDisplayedValues()
    }
  }

  /// 行 id 与偏好键同名，就地回推即可；本页行结构固定，不整表重建。
  private func refreshDisplayedValues() {
    form.setValue(
      id: "imageLoadType",
      value: TiebaPreferences.string(
        "imageLoadType", allowed: Self.loadTypes.map(\.value), default: "smart_origin"))
    form.setValue(
      id: "dataSaverMode",
      value: TiebaPreferences.string(
        "dataSaverMode", allowed: Self.dataSaver.map(\.value), default: "high"))
    form.setValue(
      id: "imageWatermark",
      value: TiebaPreferences.string(
        "imageWatermark", allowed: Self.watermarks.map(\.value), default: "none"))
    form.setValue(
      id: "imageWatermarkEnabled",
      value: TiebaPreferences.bool("imageWatermarkEnabled", default: false) ? "1" : "0")
    form.setValue(
      id: "imageDarkenWhenNight",
      value: TiebaPreferences.bool("imageDarkenWhenNight", default: true) ? "1" : "0")
    form.setValue(
      id: "videoAutoplay",
      value: TiebaPreferences.bool("videoAutoplay", default: false) ? "1" : "0")
    form.setValue(
      id: "hideMedia", value: TiebaPreferences.bool("hideMedia", default: false) ? "1" : "0")
    form.setValue(
      id: "imageGridLayout",
      value: TiebaPreferences.bool("imageGridLayout", default: false) ? "1" : "0")
    form.setValue(
      id: "imageFadeIn", value: TiebaPreferences.bool("imageFadeIn", default: true) ? "1" : "0")
    form.setValue(id: "searchImageRatio", value: Self.currentSearchImageRatio())
  }

  override func makeSections(dark: Bool) -> [TiebaFormSection] {
    func picker(_ id: String, _ title: String, _ table: [(value: String, label: String)], fallback: String) -> TiebaFormRow {
      TiebaFormRow(
        id: id,
        kind: .picker,
        title: title,
        value: TiebaPreferences.string(id, allowed: table.map(\.value), default: fallback),
        options: options(table)
      )
    }
    func toggle(
      _ id: String, _ title: String, _ icon: String, fallback: Bool, subtitle: String? = nil
    ) -> TiebaFormRow {
      TiebaFormRow(
        id: id,
        kind: .toggle,
        title: title,
        subtitle: subtitle,
        icon: icon,
        value: TiebaPreferences.bool(id, default: fallback) ? "1" : "0"
      )
    }

    return [
      TiebaFormSection(
        title: "图片加载",
        rows: [
          picker("imageLoadType", "图片加载策略", Self.loadTypes, fallback: "smart_origin"),
          picker("dataSaverMode", "大图清晰度", Self.dataSaver, fallback: "high"),
        ]
      ),
      TiebaFormSection(
        title: "图片显示",
        rows: [
          toggle("hideMedia", "隐藏媒体内容", "photo.on.rectangle.angled", fallback: false),
          toggle(
            "imageGridLayout", "多图网格", "square.grid.3x2", fallback: false,
            subtitle: "两张并排、三到四张四宫格、五张以上六宫格；超过 6 张时第 6 格显示 +N"),
          toggle(
            "imageFadeIn", "图片渐显动画", "sparkles", fallback: true,
            subtitle: "图片加载完成时淡入；关闭后直接就绪上屏，进帖看图更跟手"),
          toggle("imageDarkenWhenNight", "暗色模式下暗化图片", "moon.circle.fill", fallback: true),
          TiebaFormRow(
            id: "searchImageRatio",
            kind: .picker,
            title: "搜索页图片比例",
            subtitle: "搜索结果里的图片按原比例或固定比例裁切显示",
            icon: "aspectratio",
            value: Self.currentSearchImageRatio(),
            options: options(Self.searchImageRatios)
          ),
        ]
      ),
      TiebaFormSection(
        title: "图片水印",
        rows: [
          picker("imageWatermark", "水印样式", Self.watermarks, fallback: "none"),
          toggle("imageWatermarkEnabled", "图片右下角水印", "signature", fallback: false),
        ]
      ),
      TiebaFormSection(
        title: "视频",
        footer: "自动播放：帖内视频滚入视野即静音开播，滚出视野自动收起（滚回重播）；关闭后点按播放。WiFi 档需网络状态模块，暂不提供。",
        rows: [
          toggle("videoAutoplay", "帖内视频自动播放", "play.circle", fallback: false)
        ]
      ),
    ]
  }

  override func handle(_ event: TiebaFormEvent) {
    switch event {
    case .toggle(let id, let value):
      // 触觉统一由行内控件层发（cell.toggleChanged），页面层不补发；旧实现「水印开关没有
      // 触觉」的差异在当前分层下无法表达（见 36 号文档 R18-2）。
      switch id {
      case "imageWatermarkEnabled", "imageDarkenWhenNight", "videoAutoplay",
        "hideMedia", "imageGridLayout", "imageFadeIn":
        write(id, bool: value)
      default:
        break
      }
    default:
      // 选择器：行 id 与偏好键逐字同名（见 makeSections），走基类默认实现。
      super.handle(event)
    }
  }
}
