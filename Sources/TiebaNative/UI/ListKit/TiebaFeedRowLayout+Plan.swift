// TiebaFeedRowLayout 帧计划（S3 千行拆分：从 TiebaFeedRowLayout.swift 逐字搬出，纯搬运）。
// 职责：plan(blocks:geometry:) —— 把测量块落成行内各子视图帧与内容高度。
// 测量期算总高、绘制期摆子视图共用这一个函数，保证「测画一致」；纯算术、无状态。

import UIKit

extension TiebaFeedRowLayout {
  /// 帧计划（纯算术）。测量期用它算总高，绘制期用它摆子视图 —— 同一函数，
  /// 保证"测多少、画多少"。
  static func plan(blocks: TiebaFeedRowBlocks, geometry: Geometry) -> TiebaFeedRowLayoutPlan {
    let cardX = geometry.surface.marginH
    let cardY = geometry.surface.marginV
    let innerX = cardX + geometry.surface.paddingX
    // 正文列与头像左对齐（不缩进），宽度取整内容宽度；issue #16 搜索卡起头，
    // 之后推广到所有帖子卡（行字典 `flushContent` + 偏好 `cardContentFlush`）。
    // 关闭该档或未标记的行保持「正文列缩进到头像右侧」的既有排版。
    let contentX = blocks.flushContent ? innerX : innerX + contentIndent
    let contentW = blocks.flushContent ? geometry.contentWidth : geometry.textColumnWidth
    let cardW = geometry.cardWidth

    if blocks.isBanner {
      let height = blocks.bannerHeight
      // TopBanner.marginVertical = 2（与卡片行不同，勿共用 cardMarginV）。
      let frame = CGRect(x: 0, y: 2, width: geometry.containerWidth, height: height)
      let midY = frame.midY
      let iconX = bannerPaddingH
      let iconFrame = CGRect(
        x: iconX,
        y: midY - bannerIconSize / 2,
        width: bannerIconSize,
        height: bannerIconSize
      )
      let badgeWidth = blocks.bannerBadgeWidth
      let badgeHeight = geometry.lineHeights.quoteForum + 4
      let badgeFrame = CGRect(
        x: iconFrame.maxX + bannerGap,
        y: midY - badgeHeight / 2,
        width: badgeWidth,
        height: badgeHeight
      )
      let textX = badgeFrame.maxX + bannerGap
      let textFrame = CGRect(
        x: textX,
        y: frame.minY,
        width: max(frame.maxX - bannerPaddingH - textX, 0),
        height: height
      )
      return TiebaFeedRowLayoutPlan(
        rowHeight: height + 4,
        cardFrame: frame,
        avatarFrame: nil,
        displayNameFrame: nil,
        metaFrame: nil,
        titleFrame: nil,
        abstractFrame: nil,
        showMoreFrame: nil,
        showMoreTextFrame: nil,
        mediaFrame: nil,
        mediaItemFrames: [],
        mediaContentWidth: 0,
        quoteFrame: nil,
        quoteForumFrame: nil,
        quoteTitleFrame: nil,
        quoteContentFrame: nil,
        naturalTitleHeight: nil,
        naturalAbstractHeight: nil,
        naturalQuoteContentHeight: nil,
        chipFrame: nil,
        chipAvatarFrame: nil,
        chipTextFrame: nil,
        actions: nil,
        menuButtonFrame: nil,
        bannerIconFrame: iconFrame,
        bannerBadgeFrame: badgeFrame,
        bannerTextFrame: textFrame
      )
    }

    // ── 头部 ──
    let headerTop = cardY + cardPaddingTop
    let nameRowHeight = geometry.lineHeights.subhead
    let avatarFrame = CGRect(x: innerX, y: headerTop, width: avatarSize, height: avatarSize)
    let menuButtonFrame: CGRect? = blocks.showsMenu
      ? CGRect(
          x: innerX + geometry.contentWidth - menuButtonSize,
          y: headerTop,
          width: menuButtonSize,
          height: menuButtonSize
        )
      : nil
    // 通栏/缩进档的头像、名字列相同。先扣掉菜单，再按元信息自然宽度分配昵称。
    let nameX = innerX + contentIndent
    let header = TiebaFeedHeaderSizing(
      column: geometry.textColumnWidth, menuSide: menuButtonFrame?.width ?? 0,
      gap: headerTextGap, name: blocks.displayNameWidth,
      nameSize: geometry.fonts.displayName.pointSize, lineHeight: nameRowHeight,
      meta: blocks.metaWidth, search: blocks.searchStyle
    )
    let nameTop = header.stacked ? headerTop : headerTop + max((blocks.headerHeight - nameRowHeight) / 2, 0)
    let displayNameFrame = CGRect(
      x: nameX, y: nameTop, width: header.nameWidth, height: nameRowHeight
    )
    var metaFrame: CGRect?
    if blocks.metaWidth != nil {
      // 同行保持原来的基线修正，拆行则从名字和菜单下方开始。
      let shift = header.stacked ? header.metaTop : max(
        baselineOffsetFromTop(font: geometry.fonts.displayName, lineHeight: nameRowHeight)
          - baselineOffsetFromTop(font: geometry.fonts.time, lineHeight: nameRowHeight),
        0
      )
      metaFrame = CGRect(
        x: header.stacked ? nameX : displayNameFrame.maxX + headerTextGap,
        y: nameTop + shift, width: header.metaWidth, height: blocks.metaHeight
      )
    }

    // 正文从实际排版的最下沿起排，包括跨行的绝对时间。通栏还要避让头像。
    let textBottom = max(displayNameFrame.maxY, metaFrame?.maxY ?? 0)
    var cursor: CGFloat
    if blocks.flushContent {
      cursor = max(avatarFrame.maxY, textBottom) + flushContentTopGap
    } else if header.stacked {
      cursor = textBottom + 8
    } else {
      cursor = max(headerTop + blocks.headerHeight + contentColumnTopOffset, textBottom)
    }
    var placedAny = false
    func nextChildY() -> CGFloat {
      if placedAny { cursor += contentColumnGap }
      placedAny = true
      return cursor
    }

    var titleFrame: CGRect?
    var abstractFrame: CGRect?
    var showMoreFrame: CGRect?
    var showMoreTextFrame: CGRect?
    if blocks.hasBody {
      var bodyY = nextChildY()
      if let titleHeight = blocks.titleHeight {
        titleFrame = CGRect(x: contentX, y: bodyY, width: contentW, height: titleHeight)
        bodyY += titleHeight
      }
      if let abstractHeight = blocks.abstractHeight {
        abstractFrame = CGRect(x: contentX, y: bodyY + 4, width: contentW, height: abstractHeight)
        bodyY += 4 + abstractHeight
      }
      if let showMoreHeight = blocks.showMoreHeight {
        let width = min(blocks.showMoreWidth ?? contentW, contentW)
        // 文本矩形 + 命中外扩（旧实现 showMore 的 hitSlop=6）：命中框不得越出文本
        // 上下相邻块（上为摘要、下为 chip/操作栏，两侧各 6pt 的既有间距），
        // 故外扩 6 后按卡片左右界裁剪。
        let textFrame = CGRect(x: contentX, y: bodyY + 2, width: width, height: showMoreHeight)
        showMoreTextFrame = textFrame
        let slop: CGFloat = 6
        let clip = CGRect(
          x: innerX, y: textFrame.minY - slop,
          width: geometry.contentWidth, height: textFrame.height + slop * 2
        )
        showMoreFrame = textFrame.insetBy(dx: -slop, dy: -slop).intersection(clip)
        bodyY += 2 + showMoreHeight
      }
      cursor += blocks.bodyHeight
    }

    var mediaFrame: CGRect?
    var mediaItemFrames: [CGRect] = []
    var mediaContentWidth: CGFloat = 0
    if let mediaHeight = blocks.mediaHeight {
      let y = nextChildY()
      if blocks.mediaIsGrid {
        // Issue #5 网格：整块收进正文列（与单图同左界），格子在块内坐标里排。
        // 高度与格子尺寸都由 gridMetrics 算，和模型测量同源。
        let metrics = TiebaFeedRowLayout.gridMetrics(
          forCount: blocks.mediaGridCells,
          columnWidth: contentW
        )
        mediaFrame = CGRect(x: contentX, y: y, width: contentW, height: mediaHeight)
        let spacing = TiebaPostRowLayout.gridSpacing
        for index in 0..<blocks.mediaGridCells {
          mediaItemFrames.append(
            CGRect(
              x: CGFloat(index % metrics.columns) * (metrics.side + spacing),
              y: CGFloat(index / metrics.columns) * (metrics.side + spacing),
              width: metrics.side,
              height: metrics.side
            )
          )
        }
        mediaContentWidth = contentW
      } else if blocks.mediaIsStrip {
        // 多图带：视口贴卡片左右边（可滑入头像列空白区，卡片 overflow 裁切）；
        // 内容左内边距 = leadInset，首图与文本列左界对齐（搜索卡正文列贴头像边
        // ⇒ 首图也从卡片内边距起）。
        mediaFrame = CGRect(x: cardX, y: y, width: cardW, height: mediaHeight)
        var x = blocks.flushContent ? geometry.surface.paddingX : geometry.stripLeadInset
        for itemWidth in blocks.mediaItemWidths {
          mediaItemFrames.append(CGRect(x: x, y: 0, width: itemWidth, height: mediaHeight))
          x += itemWidth + stripGap
        }
        mediaContentWidth = mediaItemFrames.isEmpty
          ? 0
          : x - stripGap // 末图后无间距
      } else {
        // 单图 / 视频 poster 与正文左边界对齐，宽度也收进正文列；
        // 不再横跨头像列，避免图片和正文像两套无关的栅格。
        mediaFrame = CGRect(x: contentX, y: y, width: contentW, height: mediaHeight)
      }
      cursor += mediaHeight
    }

    var quoteFrame: CGRect?
    var quoteForumFrame: CGRect?
    var quoteTitleFrame: CGRect?
    var quoteContentFrame: CGRect?
    if let quoteHeight = blocks.quoteHeight {
      let y = nextChildY()
      quoteFrame = CGRect(x: contentX, y: y, width: contentW, height: quoteHeight)
      let innerWidth = max(contentW - quotePadding * 2, 0)
      var lineY = y + quotePadding
      if blocks.quoteForumHeight != nil {
        quoteForumFrame = CGRect(
          x: contentX + quotePadding,
          y: lineY,
          width: innerWidth,
          height: geometry.lineHeights.quoteForum
        )
        lineY += geometry.lineHeights.quoteForum + quoteGap
      }
      if blocks.quoteTitleHeight != nil {
        quoteTitleFrame = CGRect(
          x: contentX + quotePadding,
          y: lineY,
          width: innerWidth,
          height: geometry.lineHeights.quoteTitle
        )
        lineY += geometry.lineHeights.quoteTitle + quoteGap
      }
      if let contentHeight = blocks.quoteContentHeight {
        quoteContentFrame = CGRect(
          x: contentX + quotePadding,
          y: lineY,
          width: innerWidth,
          height: contentHeight
        )
      }
      cursor += quoteHeight
    }

    var chipFrame: CGRect?
    var chipAvatarFrame: CGRect?
    var chipTextFrame: CGRect?
    if let chipHeight = blocks.chipHeight, let naturalWidth = blocks.chipWidth {
      let chipWidth = min(naturalWidth, contentW)
      let y = nextChildY()
      chipFrame = CGRect(x: contentX, y: y, width: chipWidth, height: chipHeight)
      let avatarY = y + (chipHeight - chipAvatarSize) / 2
      chipAvatarFrame = CGRect(x: contentX + chipPadding, y: avatarY, width: chipAvatarSize, height: chipAvatarSize)
      chipTextFrame = CGRect(
        x: chipAvatarFrame!.maxX + chipGap,
        y: y + (chipHeight - geometry.lineHeights.chipText) / 2,
        width: max(chipWidth - chipPadding * 2 - chipAvatarSize - chipGap, 0),
        height: geometry.lineHeights.chipText
      )
      cursor += chipHeight
    }

    var actions: TiebaFeedActions?
    if let actionHeight = blocks.actionHeight {
      let layout = TiebaFeedActions(
        x: innerX, visualTop: nextChildY() + actionRowTopGap, width: geometry.contentWidth,
        iconSize: actionIconSize, iconGap: actionIconGap, textHeight: actionHeight,
        reply: blocks.replyWidth, share: blocks.shareWidth, like: blocks.likeWidth
      )
      actions = layout
      let hitTop = layout.row.minY
      if let more = showMoreFrame, more.maxY > hitTop {
        showMoreFrame = CGRect(x: more.minX, y: more.minY, width: more.width, height: max(0, hitTop - more.minY))
      }
      cursor += layout.visualHeight + actionRowTopGap
    }

    let cardHeight = cursor + geometry.surface.paddingBottom - cardY
    return TiebaFeedRowLayoutPlan(
      rowHeight: cardHeight + cardY * 2,
      cardFrame: CGRect(x: cardX, y: cardY, width: cardW, height: cardHeight),
      avatarFrame: avatarFrame,
      displayNameFrame: displayNameFrame,
      metaFrame: metaFrame,
      titleFrame: titleFrame,
      abstractFrame: abstractFrame,
      showMoreFrame: showMoreFrame,
      showMoreTextFrame: showMoreTextFrame,
      mediaFrame: mediaFrame,
      mediaItemFrames: mediaItemFrames,
      mediaContentWidth: mediaContentWidth,
      quoteFrame: quoteFrame,
      quoteForumFrame: quoteForumFrame,
      quoteTitleFrame: quoteTitleFrame,
      quoteContentFrame: quoteContentFrame,
      naturalTitleHeight: blocks.naturalTitleHeight,
      naturalAbstractHeight: blocks.naturalAbstractHeight,
      naturalQuoteContentHeight: blocks.naturalQuoteContentHeight,
      chipFrame: chipFrame,
      chipAvatarFrame: chipAvatarFrame,
      chipTextFrame: chipTextFrame,
      actions: actions,
      menuButtonFrame: menuButtonFrame,
      bannerIconFrame: nil,
      bannerBadgeFrame: nil,
      bannerTextFrame: nil
    )
  }
}
