// TiebaFeedRowModel 强类型直构入口（零 [String: Any] / 零 TiebaRowDict 字符串键查找）
// 直接消费 TiebaTypedFeedRowInput 值类型，几何与测量口径与旧字典构造逐像素一致。

import UIKit

extension TiebaFeedRowModel {
  convenience init(
    pageKey: String,
    index: Int,
    typed input: TiebaTypedFeedRowInput,
    containerWidth: CGFloat
  ) {
    let item = input.item
    let options = input.options
    let fontScale = min(max(CGFloat(options.fontScale), 0.7), 1.45)
    let geometry = TiebaFeedRowLayout.geometry(
      containerWidth: containerWidth, fontScale: fontScale, useCardLayout: options.useCardLayout
    )
    let fonts = geometry.fonts
    let lineHeights = geometry.lineHeights
    let highlightQuery = input.highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let searchStyle = input.searchCard && options.searchTwoLine
    let flushContent = searchStyle || (input.flushContent && options.alignsContent)
    let textWidth = flushContent ? geometry.contentWidth : geometry.textColumnWidth

    // ── 头部 ──
    let authorNameShow = item.authorNameShow.trimmingCharacters(in: .whitespacesAndNewlines)
    let authorName = item.authorName.trimmingCharacters(in: .whitespacesAndNewlines)
    let displayName = authorNameShow.isEmpty ? (authorName.isEmpty ? "吧友" : authorName) : authorNameShow

    var handleText: String?
    if options.showBothUsername, !authorName.isEmpty, authorName != displayName {
      handleText = "@\(TiebaRowDict.singleLine(authorName))"
    }

    var timeText: String?
    let rawTimeValue = input.timeType == "last" ? item.lastTime : item.createTime
    if rawTimeValue > 0 {
      let label = options.timestampStyle == "absolute"
        ? TiebaTimeText.absolute(ms: rawTimeValue)
        : TiebaTimeText.relative(ms: rawTimeValue)
      if !label.isEmpty {
        timeText = (input.timeType == "last" ? "回复于 " : "发帖于 ") + label
      }
    }

    let allowsIp = item.showIpLocationOverride ?? options.showIpLocation
    let ipRaw = item.authorIP.trimmingCharacters(in: .whitespacesAndNewlines)
    let ipText: String? = (allowsIp && !ipRaw.isEmpty) ? "IP属地：\(ipRaw)" : nil

    let avatarURL = TiebaRowDict.avatarURL(item.authorPortrait)
    let avatarInitial = displayName.first.map(String.init) ?? "?"

    // ── 正文 ──
    let titleText = TiebaRowDict.singleLine(item.title)
    let abstractText = TiebaRowDict.multiline(item.abstractText)
    let isGood = item.isGood
    let isTop = item.isTop
    let expanded = input.expanded
    let weighted = TiebaFeedRowParser.weightedTextLength(titleText, abstractText)
    let collapseCandidate = weighted > TiebaFeedRowLayout.longTextWeightedChars / max(fontScale, 0.1)
    let collapsed = collapseCandidate && !expanded
    let titleLineLimit = collapsed ? TiebaFeedRowLayout.titleMaxLines : 0
    let abstractLineLimit = collapsed
      ? TiebaFeedRowLayout.collapseLines - TiebaFeedRowLayout.titleMaxLines
      : 0

    var titleAttributed: NSAttributedString?
    let titleBadgeText: String? = (isGood && !titleText.isEmpty) ? "精" : nil
    if !titleText.isEmpty {
      let composed = NSMutableAttributedString()
      if let titleBadgeText {
        composed.append(TiebaFeedRowLayout.microBadge(
          text: titleBadgeText,
          color: .systemOrange,
          font: fonts.title,
          lineHeight: lineHeights.title
        ))
        composed.append(TiebaFeedRowLayout.makeAttributed(
          text: " ",
          font: fonts.title,
          color: .label,
          lineHeight: lineHeights.title
        ))
      }
      composed.append(TiebaFeedRowLayout.makeAttributed(
        text: titleText,
        font: fonts.title,
        color: .label,
        lineHeight: lineHeights.title
      ))
      titleAttributed = composed
    }
    if !highlightQuery.isEmpty {
      titleAttributed = TiebaFeedRowLayout.highlighted(titleAttributed, query: highlightQuery)
    }
    let titleMeasure = titleAttributed.map {
      TiebaRowText.measure($0, width: textWidth, maxLines: titleLineLimit)
    }
    let titleHeight = titleMeasure?.height
    let naturalTitleHeight = titleMeasure?.exactHeight

    var abstractAttributed: NSAttributedString?
    if !abstractText.isEmpty {
      abstractAttributed = TiebaFeedRowLayout.makeAttributed(
        text: abstractText,
        font: fonts.abstract,
        color: .secondaryLabel,
        lineHeight: lineHeights.abstract
      )
    }
    if !highlightQuery.isEmpty {
      abstractAttributed = TiebaFeedRowLayout.highlighted(abstractAttributed, query: highlightQuery)
    }
    let abstractMeasure = abstractAttributed.map {
      TiebaRowText.measure($0, width: textWidth, maxLines: abstractLineLimit)
    }
    let abstractHeight = abstractMeasure?.height
    let naturalAbstractHeight = abstractMeasure?.exactHeight

    // 普通行保留原来的 @用户名、时间、IP 顺序，搜索结果显示时间和吧名。
    let timestamp = timeText.map { text in
      !searchStyle && text.hasPrefix("发帖于 ") ? String(text.dropFirst("发帖于 ".count)) : text
    }
    let forum = item.forumName
    let forumText = forum.isEmpty ? nil : (forum.hasSuffix("吧") ? forum : "\(forum)吧")
    let leading = searchStyle ? nil : handleText
    let trailing = searchStyle ? forumText : ipText
    let separator = TiebaFeedRowLayout.metaSeparator
    let parts = [leading, timestamp, trailing].compactMap { $0 }
    let inline = parts.isEmpty ? nil : (searchStyle ? "" : "· ") + parts.joined(separator: separator)
    let metaWidth = inline.map { TiebaRowText.singleLineWidth($0, font: fonts.time) }
    var metaHeight = lineHeights.subhead
    var metaAttributed: NSAttributedString?
    if let inline, let metaWidth {
      func attributed(_ text: String) -> NSAttributedString {
        TiebaFeedRowLayout.makeAttributed(
          text: text, font: fonts.time, color: .secondaryLabel, lineHeight: lineHeights.subhead
        )
      }
      if let timestamp, metaWidth > geometry.textColumnWidth, geometry.textColumnWidth > 0 {
        // 整列也不够放时，优先给本地格式化的时间量高；外部用户名、吧名和 IP
        // 另给一行，避免超长文本无限撑高位图。宽度与绘制时的整列相同。
        let time = attributed(timestamp)
        let bounds = time.boundingRect(
          with: CGSize(width: geometry.textColumnWidth, height: .greatestFiniteMagnitude),
          options: [.usesLineFragmentOrigin], context: nil
        )
        metaHeight = max(metaHeight, ceil(bounds.height))
        let detail = [leading, trailing].compactMap { $0 }.joined(separator: separator)
        if detail.isEmpty {
          metaAttributed = time
        } else {
          metaAttributed = attributed(timestamp + "\n" + detail)
          metaHeight += lineHeights.subhead
        }
      } else {
        metaAttributed = attributed(inline)
      }
    }

    let truncated = (titleMeasure?.truncated ?? false) || (abstractMeasure?.truncated ?? false)
    let isCollapsible = expanded ? collapseCandidate : (collapseCandidate && truncated)
    let showMoreVisible = collapsed && truncated
    let showMoreText = "加载更多"
    let showMoreHeight: CGFloat? = showMoreVisible ? lineHeights.subhead + 4 : nil

    // ── 媒体 ──
    let media: [TiebaFeedRowMedia] = options.hideMedia ? [] : item.mediaList.map { $0.toRowMedia() }
    let poster: URL? = (!options.hideMedia && item.isVideo && !item.videoPoster.isEmpty)
      ? URL(string: item.videoPoster)
      : nil
    let mediaIsGrid = media.count >= 2 && options.imageGridLayout
    let mediaIsStrip = media.count >= 2 && !mediaIsGrid
    let shownMedia = Array(media.prefix(TiebaFeedRowLayout.maxImagesPerRow))
    var singleMediaHeight: CGFloat?
    var stripHeight: CGFloat?
    var gridHeight: CGFloat?
    var gridCells = 0
    if mediaIsGrid {
      let metrics = TiebaFeedRowLayout.gridMetrics(forCount: media.count, columnWidth: textWidth)
      gridCells = min(media.count, TiebaPostRowLayout.gridMaxCells)
      gridHeight = metrics.height
    } else if mediaIsStrip {
      stripHeight = TiebaFeedRowLayout.stripHeight(for: shownMedia, columnWidth: textWidth)
    } else if let first = media.first {
      singleMediaHeight = TiebaFeedRowLayout.singleMediaHeight(for: first, columnWidth: textWidth)
    } else if poster != nil {
      singleMediaHeight = TiebaFeedRowLayout.mediaFallbackHeight
    }
    let mediaHeight = gridHeight ?? stripHeight ?? singleMediaHeight
    let showsMedia = mediaHeight != nil
    let mediaItemWidths: [CGFloat] = {
      guard mediaIsStrip, let stripHeight else { return [] }
      return shownMedia.map { stripHeight * $0.aspectRatio }
    }()

    // ── 转发引用帖 ──
    var quoteForumText: String?
    var quoteTitleText: String?
    var quoteContentText: String?
    var quoteThreadId: String?
    if item.isShareThread, let origin = item.originThread {
      let qForum = TiebaRowDict.singleLine(origin.forumName)
      let qTitle = TiebaRowDict.singleLine(origin.title)
      let qContent = TiebaRowDict.multiline(origin.contentText)
      quoteForumText = qForum.isEmpty ? nil : qForum
      quoteTitleText = qTitle.isEmpty ? nil : qTitle
      quoteContentText = qContent.isEmpty ? nil : qContent
      quoteThreadId = origin.threadId.isEmpty ? nil : origin.threadId
    }

    var quoteForumAttributed: NSAttributedString?
    var quoteTitleAttributed: NSAttributedString?
    var quoteContentAttributed: NSAttributedString?
    var quoteForumLineHeight: CGFloat?
    var quoteTitleLineHeight: CGFloat?
    var quoteContentLineHeight: CGFloat?
    var naturalQuoteContentHeight: CGFloat?
    var quoteHeight: CGFloat?
    if quoteForumText != nil || quoteTitleText != nil || quoteContentText != nil {
      var stacked = TiebaFeedRowLayout.quotePadding * 2
      var lineCount = 0
      if let quoteForumText {
        quoteForumAttributed = TiebaFeedRowLayout.makeAttributed(
          text: quoteForumText,
          font: fonts.quoteForum,
          color: .secondaryLabel,
          lineHeight: lineHeights.quoteForum
        )
        quoteForumLineHeight = lineHeights.quoteForum
        stacked += lineHeights.quoteForum
        lineCount += 1
      }
      if let quoteTitleText {
        quoteTitleAttributed = TiebaFeedRowLayout.makeAttributed(
          text: quoteTitleText,
          font: fonts.quoteTitle,
          color: .label,
          lineHeight: lineHeights.quoteTitle
        )
        quoteTitleLineHeight = lineHeights.quoteTitle
        stacked += lineHeights.quoteTitle
        lineCount += 1
      }
      if let quoteContentText {
        let content = TiebaFeedRowLayout.makeAttributed(
          text: quoteContentText,
          font: fonts.quoteContent,
          color: .secondaryLabel,
          lineHeight: lineHeights.quoteContent
        )
        quoteContentAttributed = content
        let contentMeasure = TiebaRowText.measure(
          content,
          width: textWidth - TiebaFeedRowLayout.quotePadding * 2,
          maxLines: 2
        )
        quoteContentLineHeight = contentMeasure.height
        naturalQuoteContentHeight = contentMeasure.exactHeight
        stacked += contentMeasure.height
        lineCount += 1
      }
      quoteHeight = stacked + TiebaFeedRowLayout.quoteGap * CGFloat(max(lineCount - 1, 0))
    }

    // ── 吧名徽章 ──
    let forumName = item.forumName
    let showsForumChip = item.showForumPill && !forumName.isEmpty
    let chipText = forumName.isEmpty ? "" : "\(forumName)吧"
    let chipTextWidth = TiebaRowText.singleLineWidth(chipText, font: fonts.chipText)
    let chipHeight = TiebaFeedRowLayout.chipPadding * 2 + max(TiebaFeedRowLayout.chipAvatarSize, lineHeights.chipText)
    let chipWidth = TiebaFeedRowLayout.chipPadding * 2
      + TiebaFeedRowLayout.chipAvatarSize
      + TiebaFeedRowLayout.chipGap
      + chipTextWidth
      + 4
    let forumAvatarURL = TiebaRowDict.avatarURL(item.resolvedForumAvatar())
    let cleanForum = forumName.hasSuffix("吧") ? String(forumName.dropLast()) : forumName
    let forumChipInitial = cleanForum.first.map(String.init) ?? "吧"

    // ── 操作栏 ──
    let showsActions = !options.hideActions
    let replyText = TiebaForumFormat.count(item.replyNum)
    let shareText = item.shareNum > 0 ? TiebaForumFormat.count(item.shareNum) : "分享"
    let likeText = item.zanNum > 0 ? TiebaForumFormat.count(item.zanNum) : "赞"
    let isLiked = item.hasAgree

    let menuOptions = options.closeMenuOptions.filter {
      ["dislike", "block", "block-forum", "copy-title", "uncollect", "delete-history"].contains($0)
    }

    // ── 置顶横幅 ──
    let bannerText: String
    if isTop {
      let base = titleText.isEmpty ? "置顶帖子" : titleText
      bannerText = base.count <= TiebaFeedRowLayout.topTitleMax
        ? base
        : String(base.prefix(TiebaFeedRowLayout.topTitleMax)) + "…"
    } else {
      bannerText = ""
    }

    let nameRowHeight = lineHeights.subhead
    let headerHeight = max(TiebaFeedRowLayout.avatarSize, nameRowHeight)
    var bodyHeight: CGFloat = 0
    if let titleHeight { bodyHeight += titleHeight }
    if let abstractHeight { bodyHeight += 4 + abstractHeight }
    if let showMoreHeight { bodyHeight += 2 + showMoreHeight }

    let actionHeight: CGFloat? = showsActions
      ? max(TiebaFeedRowLayout.actionRowMinHeight, lineHeights.actionText)
      : nil

    let bannerBadgeWidth = isTop ? TiebaRowText.singleLineWidth("置顶", font: fonts.badge) + 16 : 0
    let bannerTextWidth = isTop
      ? max(
        geometry.containerWidth
          - TiebaFeedRowLayout.bannerPaddingH * 2
          - TiebaFeedRowLayout.bannerIconSize
          - TiebaFeedRowLayout.bannerGap * 2
          - bannerBadgeWidth,
        1
      )
      : 0
    let bannerTextHeight = isTop
      ? TiebaSimpleText.measureHeight(
        TiebaFeedRowLayout.makeAttributed(
          text: bannerText,
          font: fonts.bannerText,
          color: .label,
          lineHeight: lineHeights.bannerText
        ),
        width: bannerTextWidth,
        maxLines: 0
      )
      : 0

    let blocks = TiebaFeedRowBlocks(
      isBanner: isTop,
      showsMenu: !isTop && !menuOptions.isEmpty,
      searchStyle: searchStyle,
      flushContent: flushContent,
      headerHeight: headerHeight,
      titleHeight: titleHeight,
      abstractHeight: abstractHeight,
      showMoreHeight: showMoreHeight,
      naturalTitleHeight: naturalTitleHeight,
      naturalAbstractHeight: naturalAbstractHeight,
      naturalQuoteContentHeight: naturalQuoteContentHeight,
      bodyHeight: bodyHeight,
      mediaHeight: mediaHeight,
      mediaIsStrip: mediaIsStrip,
      mediaIsGrid: mediaIsGrid,
      mediaGridCells: gridCells,
      mediaItemWidths: mediaItemWidths,
      quoteHeight: quoteHeight,
      quoteForumHeight: quoteForumLineHeight,
      quoteTitleHeight: quoteTitleLineHeight,
      quoteContentHeight: quoteContentLineHeight,
      chipHeight: showsForumChip ? chipHeight : nil,
      chipWidth: showsForumChip ? chipWidth : nil,
      actionHeight: actionHeight,
      displayNameWidth: TiebaRowText.singleLineWidth(displayName, font: fonts.displayName),
      metaWidth: metaWidth,
      metaHeight: metaHeight,
      showMoreWidth: showMoreHeight == nil
        ? nil
        : TiebaRowText.singleLineWidth(showMoreText, font: fonts.showMore),
      replyWidth: TiebaRowText.singleLineWidth(replyText, font: fonts.actionText),
      shareWidth: TiebaRowText.singleLineWidth(shareText, font: fonts.actionText),
      likeWidth: TiebaRowText.singleLineWidth(likeText, font: fonts.actionText),
      bannerHeight: isTop
        ? TiebaFeedRowLayout.bannerPaddingV * 2 + max(
            TiebaFeedRowLayout.bannerIconSize,
            lineHeights.quoteForum + 4,
            bannerTextHeight
          )
        : 0,
      bannerBadgeWidth: bannerBadgeWidth
    )

    let plan = TiebaFeedRowLayout.plan(blocks: blocks, geometry: geometry)
    self.init(
      pageKey: pageKey,
      index: index,
      threadId: item.threadId,
      rowFingerprint: input.rowFingerprint,
      containerWidth: geometry.containerWidth,
      bodyColumnWidth: textWidth,
      fontScale: fontScale,
      avatarURL: avatarURL,
      avatarInitial: avatarInitial,
      displayName: displayName,
      timeText: timeText,
      ipText: ipText,
      metaAttributed: metaAttributed,
      titleText: titleText,
      titlePrefix: isGood ? "精品 " : nil,
      titleBadgeText: titleBadgeText,
      abstractText: abstractText,
      highlightQuery: highlightQuery,
      isCollapsible: isCollapsible,
      showMoreText: showMoreText,
      expanded: expanded,
      titleLineLimit: titleLineLimit,
      abstractLineLimit: abstractLineLimit,
      media: media,
      videoPosterURL: poster,
      singleMediaHeight: singleMediaHeight,
      stripHeight: stripHeight,
      mediaIsStrip: mediaIsStrip,
      mediaIsGrid: mediaIsGrid,
      showsVideoPoster: !mediaIsStrip && !mediaIsGrid && media.isEmpty && poster != nil,
      showsMedia: showsMedia,
      quoteForumText: quoteForumText,
      quoteTitleText: quoteTitleText,
      quoteContentText: quoteContentText,
      quoteThreadId: quoteThreadId,
      showsForumChip: showsForumChip,
      isForumIdentity: item.forumIdentity,
      forumName: forumName,
      forumAvatarURL: forumAvatarURL,
      forumChipInitial: forumChipInitial,
      showsActions: showsActions,
      replyText: replyText,
      shareText: shareText,
      likeText: likeText,
      isLiked: isLiked,
      likeCount: item.zanNum,
      isTopBanner: isTop,
      bannerText: bannerText,
      menuOptions: menuOptions,
      showsImageContextMenu: options.imageContextMenu,
      showsCardContextMenu: options.cardContextMenu,
      geometry: geometry,
      blocks: blocks,
      plan: plan,
      titleAttributed: titleAttributed,
      abstractAttributed: abstractAttributed,
      quoteForumAttributed: quoteForumAttributed,
      quoteTitleAttributed: quoteTitleAttributed,
      quoteContentAttributed: quoteContentAttributed,
      bannerAttributed: isTop
        ? TiebaFeedRowLayout.makeAttributed(
            text: bannerText,
            font: fonts.bannerText,
            color: .label,
            lineHeight: lineHeights.bannerText
          )
        : nil
    )
  }
}

// MARK: - 偏好签名

extension TiebaTypedFeedRowOptions {
  /// 会改变卡片排版的偏好键。常驻列表页观察这一组，再拿 layoutSignature 判断要不要重发。
  static let layoutPreferenceKeys: [String] = [
    "hideMedia", "showIpLocation", "showBothUsername", "timestampStyle", "imageGridLayout",
    "cardContentFlush", "searchCardTwoLine", TiebaListAppearance.key,
    TiebaTypography.bodySizeKey, TiebaTypography.uiSizeKey, TiebaTypography.followsBodyKey,
  ]

  /// 排版相关偏好拼成的签名：与上次发布的不同，才值得整页重测。
  var layoutSignature: String {
    "\(fontScale)#\(hideMedia)#\(showIpLocation)#\(showBothUsername)#\(timestampStyle)"
      + "#\(imageGridLayout)#\(alignsContent)#\(searchTwoLine)#\(TiebaListAppearance.generation)"
      + "#\(TiebaTypography.snapshot().uiScale)"
  }
}
