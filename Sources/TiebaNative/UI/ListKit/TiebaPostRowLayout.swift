// 从 TiebaPostRowMetrics.swift 拆出（H10 千行文件拆分）：行布局常量 + 时间文案。
// 纯搬运：整类型逐字搬走（不改访问级、不改一行逻辑）。

// MARK: - 布局常量

import UIKit
import Nuke

enum TiebaPostRowLayout {
  /// 帖内固定使用分组卡片。边距计入行高，独立于首页/吧列表的外观偏好。
  static let cardMarginH: CGFloat = 10
  static let cardMarginV: CGFloat = TiebaDesignSystem.Space.xs
  static let cardPadding: CGFloat = 12
  static let cardRadius: CGFloat = TiebaDesignSystem.Radius.card
  static let heroPaddingV: CGFloat = TiebaDesignSystem.Space.m
  static let avatarSideMain: CGFloat = 36
  static let avatarSide: CGFloat = 32
  static let subReplyAvatarSide: CGFloat = 28
  static let avatarGap: CGFloat = 10
  /// 子回复上下各留 8pt，28pt 头像加上命中扩展后仍在卡片内。
  static let subReplyPadding: CGFloat = TiebaDesignSystem.Space.s
  static let nameRowGap: CGFloat = 3
  static let authorBottom: CGFloat = 12
  static let levelGap: CGFloat = 5
  static let actionGap: CGFloat = 12
  static let mediaGap: CGFloat = 12
  /// 预取、实际解码和显示使用同一圆角，帖内图片不跟随信息流换档。
  static let imageRadius: CGFloat = TiebaDesignSystem.Radius.media
  static let stripHeight: CGFloat = 160
  static let stripSpacing: CGFloat = 6
  static let longImageHeight: CGFloat = 300
  static let singleImageMaxHeight: CGFloat = 520
  static let maxImages = 9
  /// Issue #5 网格：最多排 6 格（2 张并排 / 四宫格 / 六宫格）。
  /// 超过 6 张只排 6 格，第 6 格右下角挂 +N 角标（几何见 TiebaPostRowPlan 的网格分支）。
  static let gridMaxCells = 6
  static let gridSpacing: CGFloat = 6
  static let audioHeight: CGFloat = 52
  static let subPostTop: CGFloat = 10
  /// 楼中楼预览框：**条与条之间**留白 8pt（旧版 2×8=16 过松，E 队 2026-12 收紧）。
  /// 注意这是单份间距，plan 里不要再乘 2。
  static let subPostDividerGap: CGFloat = 8
  /// 楼中楼预览框：框内文字左右缩进（框本身与内容列同宽 x=contentX/width=contentW，
  /// 不再向外扩 10pt 贴边），以及框的圆角（media 档 10pt）。
  static let subPostBoxPadding: CGFloat = 10
  static let subPostBoxRadius: CGFloat = TiebaDesignSystem.Radius.inset
  /// 主贴回复工具栏（ThreadHeader.replyToolbar：paddingVertical 12×2 + 药丸 30）。
  static let toolbarHeight: CGFloat = 54
  /// 工具栏独立圆角：比外层卡小一档，避免“卡中卡”看起来像同层组件。
  static let toolbarRadius: CGFloat = 14
  /// 1px 设备的真实发际线（8pt 屏 = 1/3，2x/3x 都由 trait 给，不读 UIScreen.main）。
  static func hairline(_ displayScale: CGFloat) -> CGFloat {
    1 / max(displayScale, 1)
  }

  // ── 帖子卡字体（正文级 + 标题独立档）──
  // 用户口径 2026-10-06：「点进去帖子之后」的正文/回复/楼中楼都吃正文字号；
  // 而卡内作者名/时间/徽标/操作栏同属这张卡，跟着正文级一起缩放才不会出现
  // "字大了但名字还是小字"的断层。入口统一走 TiebaSimpleText.bodyFont。
  //
  static var nameFont: UIFont { TiebaSimpleText.bodyFont(size: 14, weight: .semibold) }
  static var nameFontMain: UIFont { TiebaSimpleText.bodyFont(size: 15, weight: .semibold) }

  /// 只读独立的帖子标题字号，真实标题与设置页实时预览共用。
  static func titleFont(scale: CGFloat) -> UIFont {
    TiebaSimpleText.scaledFont(
      size: CGFloat(TiebaTypography.titleReferenceSize),
      weight: .semibold,
      scale: max(scale, 0.1)
    )
  }
  /// 默认 24pt 字、31pt 行高。模型还会用实际字体行高兜住辅助功能大字号。
  static let titleLineHeightBase: CGFloat = 31
  static func titleLineHeight(scale: CGFloat) -> CGFloat {
    ceil(titleLineHeightBase * max(scale, 0.1))
  }
  static var titleLineHeight: CGFloat { titleLineHeight(scale: TiebaTypography.titleScale()) }
  /// 正文摘要行盒（基准 26pt，与 TiebaPostRowPlan 的 26×textScale 同源）。
  /// 注意：这是**正文级**，标题字号滑杆不能影响它。
  static var abstractLineHeight: CGFloat { ceil(26 * TiebaTypography.bodyScale()) }
  /// 标题**不限行**（0 = 不截断）：用户 2026-09-17 报"长标题被截断、显示不全"。
  static let titleLineLimit = 0
  static var metaFont: UIFont { TiebaSimpleText.bodyFont(size: 12, weight: .regular) }
  static var badgeFont: UIFont { TiebaSimpleText.bodyFont(size: 10, weight: .semibold) }
  static let badgePaddingX: CGFloat = 4
  static let badgePaddingY: CGFloat = 2
  static let badgeRadius: CGFloat = TiebaDesignSystem.Radius.micro
  /// 徽标描边令牌（ROUND2 U2）：等级/楼主/高赞共用 1 物理像素、同色 32% 描边，
  /// 与 badgeRadius 一起构成唯一一套「圆角 + 描边」口径。只在填充色外面**加一条线**，
  /// 不再叠第二层外框（去掉「方框套方框」）。
  static let badgeBorderAlpha: CGFloat = 0.32
  static func badgeBorderWidth(_ displayScale: CGFloat) -> CGFloat { hairline(displayScale) }
  static func badgeBorderColor(_ tint: UIColor) -> UIColor {
    tint.withAlphaComponent(badgeBorderAlpha)
  }
  static var lzFont: UIFont { badgeFont }
  /// 楼层号（「#3」）在 E4 里从灰底小方框改成纯文本：等宽数字 + 12pt + tertiaryLabel，
  /// 宽高都按文本自身算，不再预留胶囊内边距。
  static var floorFont: UIFont {
    let base = TiebaSimpleText.bodyFont(size: 12, weight: .regular)
    // 等宽数字走 featureSettings：kNumberSpacingType + kMonospacedNumbersSelector
    //（与 TiebaFont 里同一套键名，旧键名语义相反且已废弃）。
    let descriptor = base.fontDescriptor.addingAttributes([
      UIFontDescriptor.AttributeName.featureSettings: [
        [UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
         UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector]
      ]
    ])
    return UIFont(descriptor: descriptor, size: base.pointSize)
  }
  static var actionFont: UIFont { TiebaSimpleText.bodyFont(size: 13, weight: .medium) }
  /// 点赞数字用等宽字形，必须用同一份字体测量和绘制，尤其是包含多个 1 的数字。
  static var likeCountFont: UIFont { TiebaFont.tabular(actionFont) }
  static var moreFont: UIFont { TiebaSimpleText.bodyFont(size: 13, weight: .semibold) }
  static var pillFont: UIFont { TiebaSimpleText.bodyFont(size: 13, weight: .semibold) }
  /// 排序药丸尾部那个向下箭头（点开 = 热门/正序/倒序三档菜单）。
  static var pillChevronConfig: UIImage.SymbolConfiguration {
    UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
  }
  /// 箭头占的宽度（10pt 字形 + 与标题的 4pt 间距）：药丸宽度要算上它。
  static let pillChevronWidth: CGFloat = 14
  /// 楼中楼名字的字体。**必须与楼中楼正文同一个 pointSize**（14pt × 应用倍率）：
  /// 名字现在并进同一条富文本，字号不一致时 21pt 行盒里首行基线又会对不上。
  static func subPostNameFont(_ scale: Double) -> UIFont {
    UIFont.systemFont(ofSize: 14 * scale, weight: .semibold)
  }
  static var replyCountFont: UIFont { TiebaSimpleText.bodyFont(size: 15, weight: .semibold) }

  /// 楼中楼预览的行盒高度（14pt 字 / 21pt 行高，与 plan 的测量目标同值）。
  static func subPostLineHeight(_ scale: Double) -> CGFloat { ceil(21 * scale) }

  /// 名字标签必须与正文文本框共用同一行盒，否则正文首行会掉到名字右下角。
  /// 统一 21×scale：旧版 20×scale 与正文 23×scale 撕裂，首行会上下错位。
  static func subPostNameParagraph(_ scale: Double) -> NSParagraphStyle {
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = 21 * scale
    paragraph.maximumLineHeight = 21 * scale
    paragraph.lineBreakMode = .byTruncatingTail
    return paragraph
  }

  /// hideMedia / blockVideo 的占位条（无视频/未屏蔽 → nil）。
  static func mediaPlaceholder(
    hasVideo: Bool,
    preferences: TiebaPostPreferences
  ) -> TiebaPostMediaPlaceholder? {
    guard hasVideo else { return nil }
    if preferences.hideMedia { return TiebaPostMediaPlaceholder(icon: "video", text: "[视频]") }
    if preferences.blockVideo { return TiebaPostMediaPlaceholder(icon: "video.slash", text: "[视频已屏蔽]") }
    return nil
  }

  static func metaText(post: TiebaThreadPost, isMain: Bool, preferences: TiebaPostPreferences) -> String {
    let time = TiebaTimeText.label(ms: post.createTimeMs, style: preferences.timestampStyle)
    var parts: [String] = []
    if !time.isEmpty { parts.append(time) }
    if !isMain, post.floor > 0 { parts.append("\(post.floor)楼") }
    if preferences.showIpLocation, !post.ipLocation.isEmpty {
      parts.append("IP属地：\(post.ipLocation)")
    }
    return parts.joined(separator: " · ")
  }

  // MARK: - 帖内投票卡 / 点踩（F-B、F-C）

  /// 投票卡与主贴正文的间距（正文块已经 flushGap 过，这里再加一拍呼吸）。
  static let pollCardGap: CGFloat = 12
  /// 卡片内边距。
  static let pollCardPadding: CGFloat = 12
  /// 卡片圆角（与楼中楼预览框同档，低面积嵌套容器）。
  static let pollCardRadius: CGFloat = 12
  /// 选项行高（百分比条与文字同高）与行间距。
  static let pollOptionHeight: CGFloat = 30
  static let pollOptionSpacing: CGFloat = 8
  /// 题目：15pt semibold，最多 2 行。
  static let pollTitleFont = TiebaSimpleText.font(size: 15, weight: .semibold)
  static let pollTitleLineHeight: CGFloat = 20
  static let pollTitleLineLimit = 2
  /// 选项文字：14pt regular；右侧票数/百分比 12pt medium（小字号信息色）。
  static let pollOptionFont = TiebaSimpleText.font(size: 14, weight: .regular)
  static let pollOptionDetailFont = TiebaSimpleText.font(size: 12, weight: .medium)
  /// 底部元信息（共 N 人参与 · 截止时间 / tips）：11pt，metadata 色。
  static let pollMetaFont = TiebaSimpleText.font(size: 11, weight: .regular)
  static let pollMetaLineHeight: CGFloat = 15
  /// 选项文字左侧留白 / 右侧票数留白（进度条铺满行宽，文字叠在上面）。
  static let pollOptionTextInset: CGFloat = 10
  static let pollOptionDetailGap: CGFloat = 8

  /// 点踩按钮宽度：图标 18 + 间距 4 + 计数文本宽（无计数时只留图标命中区）。
  static func disagreeWidth(iconSide: CGFloat = 18, gap: CGFloat = 4, textWidth: CGFloat = 0) -> CGFloat {
    max(iconSide + (textWidth > 0 ? gap + textWidth + 4 : 0), 44)
  }

  /// 投票卡底部元信息：「1234 人参与 · 截止 3月2日 12:00」(或「已结束」) + tips。
  static func pollMetaText(_ poll: TiebaThreadPoll) -> String {
    var parts: [String] = []
    parts.append("\(poll.displayTotal) 人参与")
    if poll.isClosed {
      parts.append("已结束")
    } else if poll.endTime > 0 {
      parts.append("截止 \(pollDeadlineText(endTime: poll.endTime))")
    }
    if poll.isMulti { parts.append("多选") }
    if poll.tips.isEmpty == false { parts.append(poll.tips) }
    return parts.joined(separator: " · ")
  }

  /// 截止时间：同年只显示「M月d日 HH:mm」，跨年补年份（Unix 秒；POSIX localtime_r 零 Calendar/DateFormatter 开销）。
  static func pollDeadlineText(endTime: Int32) -> String {
    var target = time_t(endTime)
    var now = time_t(Date().timeIntervalSince1970)
    var tTm = tm()
    var nTm = tm()
    localtime_r(&target, &tTm)
    localtime_r(&now, &nTm)
    let month = Int(tTm.tm_mon) + 1
    let day = Int(tTm.tm_mday)
    let hour = Int(tTm.tm_hour)
    let minute = Int(tTm.tm_min)
    let hStr = hour < 10 ? "0\(hour)" : "\(hour)"
    let mStr = minute < 10 ? "0\(minute)" : "\(minute)"
    if tTm.tm_year == nTm.tm_year {
      return "\(month)月\(day)日 \(hStr):\(mStr)"
    }
    return "\(Int(tTm.tm_year) + 1900)年\(month)月\(day)日 \(hStr):\(mStr)"
  }

  /// 选项右侧明细：「45% · 123票」（总票数为 0 时只显示「0票」）。
  static func pollOptionDetailText(_ poll: TiebaThreadPoll, option: TiebaThreadPollOption) -> String {
    guard poll.displayTotal > 0 else { return "\(option.num)票" }
    let percent = Int((poll.ratio(of: option) * 100).rounded())
    return "\(percent)% · \(option.num)票"
  }

  /// 已选选项的无障碍/选中文案（读屏用）。
  static func pollOptionAccessibilityText(
    _ poll: TiebaThreadPoll,
    option: TiebaThreadPollOption
  ) -> String {
    var parts: [String] = [option.text]
    parts.append(pollOptionDetailText(poll, option: option))
    if poll.hasVoted(option.index) { parts.append("已选") }
    return parts.joined(separator: "，")
  }

  /// Kotlin getIconColorByLevel + greifyColor(0.2)（等级色字 + 25% 透明底）。
  static func levelColor(_ level: Int) -> UIColor? {
    guard level > 0 else { return nil }
    let base: (CGFloat, CGFloat, CGFloat)
    switch level {
    case ...3: base = (0x2F, 0xBE, 0xAB)
    case ...9: base = (0x3A, 0xA7, 0xE9)
    case ...15: base = (0xFF, 0xA1, 0x26)
    case ...18: base = (0xFF, 0x9C, 0x19)
    default: base = (0xB7, 0xBC, 0xB6)
    }
    var (h, s, v) = rgbToHSV(base)
    s = max(0, s - 0.2)
    v = max(0, v - 0.2 / 3)
    return hsvToColor(h, s, v)
  }

  private static func rgbToHSV(_ rgb: (CGFloat, CGFloat, CGFloat)) -> (CGFloat, CGFloat, CGFloat) {
    let (r, g, b) = (rgb.0 / 255, rgb.1 / 255, rgb.2 / 255)
    let maxValue = max(r, g, b), minValue = min(r, g, b), delta = maxValue - minValue
    var h: CGFloat = 0
    if delta != 0 {
      if maxValue == r { h = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
      else if maxValue == g { h = (b - r) / delta + 2 }
      else { h = (r - g) / delta + 4 }
      h *= 60
      if h < 0 { h += 360 }
    }
    return (h, maxValue == 0 ? 0 : delta / maxValue, maxValue)
  }

  private static func hsvToColor(_ h: CGFloat, _ s: CGFloat, _ v: CGFloat) -> UIColor {
    let c = v * s
    let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
    let m = v - c
    let rgb: (CGFloat, CGFloat, CGFloat)
    switch h {
    case ..<60: rgb = (c, x, 0)
    case ..<120: rgb = (x, c, 0)
    case ..<180: rgb = (0, c, x)
    case ..<240: rgb = (0, x, c)
    case ..<300: rgb = (x, 0, c)
    default: rgb = (c, 0, x)
    }
    return UIColor(red: rgb.0 + m, green: rgb.1 + m, blue: rgb.2 + m, alpha: 1)
  }
}

