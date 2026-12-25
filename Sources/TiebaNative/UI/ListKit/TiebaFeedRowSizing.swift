// 只处理测量值和矩形，供后台测量、视图、命中和 VoiceOver 共用。
import Foundation

nonisolated struct TiebaFeedHeaderSizing {
  let nameWidth: CGFloat
  let stacked: Bool
  let metaWidth: CGFloat
  let metaTop: CGFloat

  init(
    column: CGFloat, menuSide: CGFloat, gap: CGFloat,
    name: CGFloat, nameSize: CGFloat, lineHeight: CGFloat,
    meta: CGFloat?, search: Bool
  ) {
    let available = max(0, column - (menuSide > 0 ? menuSide + gap : 0))
    let remaining = available - (meta.map { $0 + gap } ?? 0)
    // 同行时先留出整段时间。昵称连「字…」都放不下就把元信息移到下一行。
    stacked = search || nameSize >= 28
      || (meta != nil && remaining < min(name, nameSize * 2))
    nameWidth = min(name, stacked ? available : max(remaining, 0))
    metaWidth = stacked ? max(0, column) : min(meta ?? 0, available)
    // 第二行用足整列时也要避开比首行高的菜单。
    metaTop = stacked ? max(lineHeight, menuSide) + 1 : 0
  }
}

nonisolated struct TiebaFeedActions {
  // 左至右为分享、评论、赞，事件索引仍是 1、0、2。
  static let order = [1, 0, 2]
  static let fabSide: CGFloat = 50
  static let fabInset: CGFloat = 20
  static let fabClearance = fabSide + fabInset + 6

  let row: CGRect
  let visualHeight: CGFloat
  private let stacked: Bool
  private let textWidths: [CGFloat]
  private let iconSize: CGFloat
  private let iconGap: CGFloat
  private let textHeight: CGFloat

  init(
    x: CGFloat, visualTop: CGFloat, width: CGFloat,
    iconSize: CGFloat, iconGap: CGFloat, textHeight: CGFloat,
    reply: CGFloat, share: CGFloat, like: CGFloat
  ) {
    self.iconSize = iconSize
    self.iconGap = iconGap
    self.textHeight = textHeight
    textWidths = [reply, share, like]
    let available = max(width / CGFloat(Self.order.count) - 8, 0)
    stacked = max(reply, share, like) * 0.85 > available - iconSize - iconGap
    visualHeight = stacked ? iconSize + 2 + textHeight : textHeight
    let hitHeight = max(visualHeight, 44)
    row = CGRect(
      x: x, y: visualTop - (hitHeight - visualHeight) / 2,
      width: width, height: hitHeight
    )
  }

  /// 同一帖子可跨页复用。只在展示时让出右侧悬浮钮的空间，不随滚动显隐改变行高。
  func frames(
    at index: Int, rightClearance: CGFloat
  ) -> (button: CGRect, icon: CGRect, label: CGRect)? {
    guard let column = Self.order.firstIndex(of: index) else { return nil }
    // 卡片左右内外边距对称，右侧已经有 row.minX 的留白。
    let width = max(0, row.width - max(0, rightClearance - row.minX))
    let columnWidth = width / CGFloat(Self.order.count)
    let button = CGRect(
      x: row.minX + CGFloat(column) * columnWidth, y: row.minY,
      width: columnWidth, height: row.height
    )
    let available = max(columnWidth - 8, 0)
    let side = min(iconSize, available)
    let gap = min(iconGap, available - side)
    let textWidth = min(textWidths[index], stacked ? available : available - side - gap)
    let top = row.midY - visualHeight / 2
    let icon = CGRect(
      x: button.midX - (stacked ? side : side + gap + textWidth) / 2,
      y: stacked ? top : row.midY - side / 2, width: side, height: side
    )
    let label = CGRect(
      x: stacked ? button.midX - textWidth / 2 : icon.maxX + gap,
      y: stacked ? top + side + 2 : top, width: textWidth, height: textHeight
    )
    return (button, icon, label)
  }
}
