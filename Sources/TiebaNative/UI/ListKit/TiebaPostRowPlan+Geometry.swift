// TiebaPostRowPlan 分片 · 基础几何与作者区（S3 千行拆分：从 TiebaPostRowPlan.swift 逐字搬出，纯搬运）。
// 阶段 1：基础几何（role/头像列/内容列/cardTop/y → LayoutContext）；
// 阶段 2：标题；阶段 3：作者行 / 徽章 / meta / 操作组 / 作者行底。
// 阶段体与原单片 init 逐字一致；跨阶段局部量用 LayoutContext（inout）承载，不新增实例存储。

import UIKit

extension TiebaPostRowPlan {
  /// 排版期的共享几何，卡片与所有子视图都使用行坐标。
  struct LayoutContext {
    var role: Role
    var isReply: Bool
    var isContext: Bool
    var isAX: Bool
    var avatarSide: CGFloat
    var avatarX: CGFloat
    var paddingV: CGFloat
    var cardW: CGFloat
    var contentX: CGFloat
    var contentW: CGFloat
    var cardTop: CGFloat
    var y: CGFloat
    var blockGap: CGFloat
    var gap: CGFloat
  }

  /// 阶段 1/12：卡片、头像和内容列。
  /// 顺带完成 role / contentMaxLines / 两个 lineSpacing 的实例赋值，其余跨阶段量装进 LayoutContext。
  mutating func setupLayout(_ inputs: TiebaPostRowPlanInputs) -> LayoutContext {
    let width = inputs.containerWidth
    let role: Role = inputs.isMain
      ? (inputs.toolbar == nil ? .context : .hero)
      : .reply
    self.role = role
    let isReply = role == .reply
    let isContext = role == .context
    // 用真实字体大小触发堆叠，兼顾系统和应用内的字号设置。
    let isAX = TiebaPostRowLayout.nameFont.pointSize >= 19
    let compact = isReply && inputs.compactReply
    let avatarSide = role == .hero
      ? TiebaPostRowLayout.avatarSideMain
      : (compact ? TiebaPostRowLayout.subReplyAvatarSide : TiebaPostRowLayout.avatarSide)
    // 只在这里扣卡片外边和内边。传给缓存的 containerWidth 始终是完整的行宽。
    let cardW = max(width - TiebaPostRowLayout.cardMarginH * 2, 0)
    let avatarX = TiebaPostRowLayout.cardMarginH + TiebaPostRowLayout.cardPadding
    let bodyIndent = role == .hero ? 0 : avatarSide + TiebaPostRowLayout.avatarGap
    let contentX = avatarX + bodyIndent
    let contentW = max(cardW - TiebaPostRowLayout.cardPadding * 2 - bodyIndent, 0)
    // 父楼摘要默认最多 5 行，点「展开全文」后原地不限行。
    // hero / 回复仍不限行。
    contentMaxLines = isContext ? (inputs.contextExpanded ? 0 : 5) : 0
    // 正文/楼中楼的行距因子：TextNode 不读段落样式的 minimumLineHeight，只能按「基准字体 + 目标行高」反推
    //（唯一换算在 TiebaTextLineMetrics）。字号/行高与 buildContent 同源：主贴 17pt/26pt、楼中楼 14pt/21pt，都乘字号缩放。
    let textScale = CGFloat(inputs.fontScale)
    contentLineSpacing = TiebaTextLineMetrics.lineSpacingFactor(
      for: UIFont.systemFont(ofSize: 17 * textScale, weight: .regular),
      targetLineHeight: 26 * textScale
    )
    subPostLineSpacing = TiebaTextLineMetrics.lineSpacingFactor(
      for: UIFont.systemFont(ofSize: 14 * textScale, weight: .regular),
      targetLineHeight: 21 * textScale
    )

    let cardTop = TiebaPostRowLayout.cardMarginV
    let paddingV = role == .hero
      ? TiebaPostRowLayout.heroPaddingV
      : (compact ? TiebaPostRowLayout.subReplyPadding : TiebaPostRowLayout.cardPadding)
    return LayoutContext(
      role: role,
      isReply: isReply,
      isContext: isContext,
      isAX: isAX,
      avatarSide: avatarSide,
      avatarX: avatarX,
      paddingV: paddingV,
      cardW: cardW,
      contentX: contentX,
      contentW: contentW,
      cardTop: cardTop,
      y: cardTop + paddingV,
      blockGap: 0,
      gap: 0
    )
  }

  /// 阶段 2/12：直接测量模型构建的标题，显示时复用同一份富文本。
  mutating func layoutTitle(_ inputs: TiebaPostRowPlanInputs, _ state: inout LayoutContext) {
    guard state.role == .hero, let title = inputs.titleText, title.length > 0 else { return }
    let height = TiebaSimpleText.measureHeight(
      title,
      width: state.contentW,
      maxLines: TiebaPostRowLayout.titleLineLimit
    )
    titleFrame = CGRect(x: state.contentX, y: state.y, width: state.contentW, height: height)
    state.y += height + TiebaPostRowLayout.authorBottom
  }

  /// 阶段 3/12：作者行、徽章、元信息与操作。
  mutating func layoutHeaderActions(_ inputs: TiebaPostRowPlanInputs, _ state: inout LayoutContext) {
    let role = state.role
    let isReply = state.isReply
    let isContext = state.isContext
    let isAX = state.isAX
    let avatarSide = state.avatarSide
    let avatarX = state.avatarX
    let contentX = state.contentX
    let contentW = state.contentW
    var y = state.y
    // ── 作者行 / 元信息 / 操作 ──
    // AX 下不再把 name / badges / meta / actions 硬塞进同一横排：
    // 昵称与元信息按实际宽度换行，徽章另起一行，操作区保留 44pt 命中框。
    // 非 AX 保留紧凑横排；任何 badge 放不下就整体下移一行，不再消失或压在昵称上。
    avatarFrame = CGRect(x: avatarX, y: y, width: avatarSide, height: avatarSide)
    let nameFont = role == .hero ? TiebaPostRowLayout.nameFontMain : TiebaPostRowLayout.nameFont
    let nameX = (isReply || isContext)
      ? contentX
      : contentX + avatarSide + TiebaPostRowLayout.avatarGap

    let actionFont = TiebaPostRowLayout.likeCountFont
    let likeText = inputs.likeText
    let likeIconSide: CGFloat = 18
    let likeGap: CGFloat = 4
    let likeTextWidth = likeText.isEmpty
      ? 0
      : min(
        TiebaSimpleText.singleLineWidth(likeText, font: actionFont) + 4,
        max(0, contentW - likeIconSide - likeGap)
      )
    let actionHitHeight = max(44, ceil(actionFont.lineHeight) + 8)
    let menuSide = actionHitHeight
    let likeWidth = max(
      likeIconSide + (likeTextWidth > 0 ? likeGap + likeTextWidth : 0),
      44
    )
    // 用户要求：主贴（hero）右侧的「⋯更多 / 点赞 / 点踩」全部删除；回复与楼中楼
    // 只保留点赞，且点赞贴内容列最右；点踩在整个应用移除入口。
    let showsMenu = role != .hero && isReply == false && isContext == false
    let showsLike = role != .hero
    let actionsWidth = (showsMenu ? menuSide + TiebaPostRowLayout.actionGap : 0)
      + (showsLike ? likeWidth : 0)
    // 点赞与内容列右边对齐，视觉图标及 44pt 命中区均留在卡内。
    let actionsRight = contentX + contentW
    let fullNameMaxWidth = max(actionsRight - nameX, 0)
    let inlineNameMaxWidth = max(
      fullNameMaxWidth - actionsWidth - TiebaPostRowLayout.levelGap,
      0
    )
    let stackedActions = isAX || (showsLike && inlineNameMaxWidth < 44)
    let nameLayoutMaxWidth = stackedActions ? fullNameMaxWidth : inlineNameMaxWidth
    let nameNaturalWidth = TiebaSimpleText.singleLineWidth(inputs.nameText, font: nameFont)
    let nameLineHeight = ceil(nameFont.lineHeight)
    nameMaxLines = isAX ? 0 : 2
    let nameHeight: CGFloat
    let nameFrameWidth: CGFloat
    if isAX {
      // AX 昵称不限行：按真实宽度测高，避免 2 行 cap 再次裁切。
      nameFrameWidth = nameLayoutMaxWidth
      let attributed = TiebaSimpleText.makeAttributed(
        text: inputs.nameText,
        font: nameFont,
        lineHeight: nameLineHeight,
        truncating: false
      )
      let measured = TiebaSimpleText.measureHeight(
        attributed,
        width: max(nameFrameWidth, 1),
        maxLines: 0
      )
      nameHeight = max(measured, nameLineHeight)
    } else {
      nameFrameWidth = min(nameNaturalWidth, nameLayoutMaxWidth)
      let lines = nameNaturalWidth > nameLayoutMaxWidth && nameLayoutMaxWidth > 0
        ? 2
        : 1
      nameHeight = nameLineHeight * CGFloat(lines)
    }
    nameFrame = CGRect(
      x: nameX,
      y: y + 2,
      width: max(nameFrameWidth, 0),
      height: nameHeight
    )

    let badgeGap = TiebaPostRowLayout.levelGap
    let inlineBadgeRight = actionsRight - (stackedActions ? 0 : actionsWidth + 4)
    let maxBadgeWidth = max(inlineBadgeRight - nameX, 0)
    let badgePadding = TiebaPostRowLayout.badgePaddingX * 2
    let badgeFont = TiebaPostRowLayout.badgeFont
    let badgeHeight = max(16, ceil(badgeFont.lineHeight) + TiebaPostRowLayout.badgePaddingY * 2)
    var badgeSpecs: [(kind: String, text: String, width: CGFloat, height: CGFloat)] = []
    if let levelText = inputs.levelText {
      // 头衔先试全串；超过整行可用宽才退成 Lv.N。badge 高度随 Dynamic Type 长。
      var text = levelText
      var width = TiebaSimpleText.singleLineWidth(text, font: badgeFont) + badgePadding
      if width > maxBadgeWidth, let short = inputs.levelShortText {
        text = short
        width = TiebaSimpleText.singleLineWidth(short, font: badgeFont) + badgePadding
      }
      badgeSpecs.append(("level", text, min(width, maxBadgeWidth), badgeHeight))
      levelRenderText = text
    }
    if inputs.isLz || (isReply && inputs.post.agreeNum >= 20) {
      let text = inputs.isLz ? "楼主" : "高赞"
      let width = TiebaSimpleText.singleLineWidth(text, font: badgeFont) + badgePadding
      badgeSpecs.append((inputs.isLz ? "lz" : "hot", text, min(width, maxBadgeWidth), badgeHeight))
    }
    // 楼层号为等宽数字纯文本。
    // badge 宽度不再预留两侧胶囊内边距，高度按文本行高，视觉上就是一段信息文本。
    let floorText = inputs.post.floor > 0 ? "#\(inputs.post.floor)" : ""
    if isReply, inputs.post.floor > 0, isAX {
      let font = TiebaPostRowLayout.floorFont
      badgeSpecs.append((
        "floor",
        floorText,
        min(TiebaSimpleText.singleLineWidth(floorText, font: font) + 4, maxBadgeWidth),
        max(16, ceil(font.lineHeight))
      ))
    }

    let inlineBadgeStart = nameFrame.maxX + badgeGap
    let totalBadgeWidth = badgeSpecs.reduce(CGFloat(0)) { $0 + $1.width }
      + CGFloat(max(badgeSpecs.count - 1, 0)) * badgeGap
    let badgesInline = stackedActions == false
      && badgeSpecs.isEmpty == false
      && inlineBadgeStart + totalBadgeWidth <= inlineBadgeRight
    var badgeBottom = nameFrame.maxY
    if badgesInline {
      var badgeX = inlineBadgeStart
      for spec in badgeSpecs {
        let frame = CGRect(
          x: badgeX,
          y: y + 2 + max((nameFrame.height - spec.height) / 2, 0),
          width: spec.width,
          height: spec.height
        )
        switch spec.kind {
        case "level": levelFrame = frame
        case "lz": lzFrame = frame
        case "hot": hotFrame = frame
        case "floor": floorFrame = frame
        default: break
        }
        badgeBottom = max(badgeBottom, frame.maxY)
        badgeX += spec.width + badgeGap
      }
    } else if badgeSpecs.isEmpty == false {
      // 回退行也只占 name 可用的列（未堆叠 actions 时给右侧操作组留位）。
      let badgeRowRight = stackedActions ? actionsRight : inlineBadgeRight
      var badgeX = nameX
      var badgeRowY = nameFrame.maxY + 6
      var rowHeight: CGFloat = 0
      for spec in badgeSpecs {
        let width = min(spec.width, max(badgeRowRight - nameX, 0))
        if badgeX > nameX, badgeX + width > badgeRowRight {
          badgeRowY += rowHeight + 4
          badgeX = nameX
          rowHeight = 0
        }
        let frame = CGRect(x: badgeX, y: badgeRowY, width: width, height: spec.height)
        switch spec.kind {
        case "level": levelFrame = frame
        case "lz": lzFrame = frame
        case "hot": hotFrame = frame
        case "floor": floorFrame = frame
        default: break
        }
        rowHeight = max(rowHeight, spec.height)
        badgeX += width + badgeGap
      }
      badgeBottom = badgeRowY + rowHeight
    }

    // meta 文本（回复在非 AX 时仍把 floor 放在 meta 行首；AX 时 floor 已进入 badge 行）。
    var metaString = inputs.metaText
    if isReply, inputs.post.floor > 0 {
      let token = "\(inputs.post.floor)楼"
      metaString = metaString
        .replacingOccurrences(of: " · \(token)", with: "")
        .replacingOccurrences(of: "\(token) · ", with: "")
      if metaString == token { metaString = "" }
    }
    let metaFont = TiebaPostRowLayout.metaFont
    let metaLineHeight = ceil(metaFont.lineHeight)
    let maxMetaLines = isAX ? 0 : 2
    metaMaxLines = maxMetaLines
    let metaStartY = max(nameFrame.maxY + TiebaPostRowLayout.nameRowGap + 2, badgeBottom + 4)
    var metaX = nameX
    // meta 独占作者行**下方**一行，操作组（菜单/点赞）只压在作者行右侧，不会伸到这一行，
    // 所以这里能用整列宽度。上一版按 inlineNameMaxWidth 让位 actionsWidth：时间一旦从
    // 「3天前」退化成年月日（或用户选绝对时间），「 · IP属地：xx」就被挤到单行末尾截断，
    // 用户看到的是 IP 属地整块消失（有人反馈「时间变年月日会把 IP 的 UI 挤掉」）。
    var metaWidth = fullNameMaxWidth
    var floorHeight: CGFloat = 0
    if isReply, inputs.post.floor > 0, isAX == false {
      // 楼层号与 meta 同行，纯文本不画底：只在文本宽度外留 4pt 间距。
      let floorFont = TiebaPostRowLayout.floorFont
      let floorW = min(
        TiebaSimpleText.singleLineWidth(floorText, font: floorFont) + 4,
        max(metaWidth, 0)
      )
      floorHeight = max(ceil(floorFont.lineHeight), metaLineHeight)
      floorFrame = CGRect(x: metaX, y: metaStartY, width: floorW, height: floorHeight)
      metaX += floorW + 4
      metaWidth = max(metaWidth - floorW - 4, 0)
    }
    var metaHeight: CGFloat = 0
    if metaString.isEmpty == false, metaWidth > 0 {
      // meta 允许换行（非 AX 上限 2 行）：makeAttributed(truncating: true) 的段落样式
      // 是 byTruncatingTail，TextKit 在这种情况下**只排一行**（实测 maxLines=2 也返回
      // 1 行高），而 UILabel 拿纯文本 + numberOfLines=2 会换成两行 ⇒ 量出来 1 行、
      // 画出来 2 行，第二行（IP 属地）落到行高之外被裁掉。这里必须按「换行」量高，
      // 与 UILabel 的实际换行口径一致，量多少画多少。
      let attributed = TiebaSimpleText.makeAttributed(
        text: metaString,
        font: metaFont,
        lineHeight: metaLineHeight,
        truncating: false
      )
      metaHeight = TiebaSimpleText.measureHeight(
        attributed,
        width: metaWidth,
        maxLines: metaMaxLines
      )
    }
    metaFrame = CGRect(
      x: metaX,
      y: metaStartY,
      width: max(metaWidth, 0),
      height: max(metaHeight, floorHeight)
    )

    // 操作组：主贴不显示任何操作；回复只留点赞且贴最右（不再有 ⋯/踩 排队占位）。
    let actionY = stackedActions
      ? metaFrame.maxY + 8
      : max(nameFrame.midY - actionHitHeight / 2, state.cardTop)
    let actionsX = actionsRight - actionsWidth
    if showsMenu {
      menuFrame = CGRect(
        x: actionsX,
        y: actionY,
        width: menuSide,
        height: actionHitHeight
      )
    } else {
      menuFrame = .zero
    }
    if showsLike {
      let likeX = showsMenu
        ? actionsX + menuSide + TiebaPostRowLayout.actionGap
        : actionsRight - likeWidth
      likeFrame = CGRect(
        x: likeX,
        y: actionY,
        width: likeWidth,
        height: actionHitHeight
      )
      let likeContentWidth = likeIconSide + (likeTextWidth > 0 ? likeGap + likeTextWidth : 0)
      // 回复的图标靠右，点击区域向卡片内侧扩展。
      let likeContentX = role == .reply
        ? likeFrame.maxX - likeContentWidth
        : likeFrame.minX + (likeWidth - likeContentWidth) / 2
      likeIconFrame = CGRect(
        x: likeContentX,
        y: actionY + (actionHitHeight - likeIconSide) / 2,
        width: likeIconSide,
        height: likeIconSide
      )
      if likeText.isEmpty == false {
        let likeLabelHeight = ceil(actionFont.lineHeight)
        likeCountFrame = CGRect(
          x: likeIconFrame.maxX + likeGap,
          y: actionY + (actionHitHeight - likeLabelHeight) / 2,
          width: max(likeTextWidth, 0),
          height: likeLabelHeight
        )
      } else {
        likeCountFrame = nil
      }
    } else {
      likeFrame = .zero
      likeIconFrame = .zero
      likeCountFrame = nil
    }
    // 点踩按钮已从 UI 移除（全应用）：帧归零，视图层据此隐藏控件。
    disagreeFrame = .zero
    disagreeIconFrame = .zero
    disagreeCountFrame = nil

    let actionsBottom = (showsMenu || showsLike) ? actionY + actionHitHeight : 0
    let authorBottom = max(
      max(avatarFrame.maxY, metaFrame.maxY),
      max(badgeBottom, actionsBottom)
    )
    y = authorBottom + (role == .hero ? TiebaPostRowLayout.authorBottom : TiebaDesignSystem.Space.s)
    state.y = y
  }
}
