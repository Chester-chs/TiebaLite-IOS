// 吧页 JXPagingView 的 tableHeaderView 外壳：顶部 topPad（= 安全区顶 = 吸顶偏移，整数 pt）
// 留空，吧名片挂在它下面。
//
// 为什么这段空白放在页头里、不放 mainTableView.contentInset.top：JXPagingView 自己会改写主表的
// contentInset（0 或 pinSectionHeaderVerticalOffset，见 JXPagingView.swift:349-362），我们再写
// 就是两边来回抢。
// 收拢上限 = 页头高 − 吸顶偏移。空白不算进页头时上限是负的（CI：110 − 122 = −12），一进吧
// 吧名片就被钉在状态栏 + 玻璃导航栏下面（用户截图 2026-12-09）。
// 空白算进页头后：静止 = contentOffset 0，收拢 = contentOffset 等于吧名片高，与上游同口径。
import UIKit

final class TiebaForumPagingHeaderHost: UIView {
  let header: TiebaForumHeaderView
  private var padConstraint: NSLayoutConstraint?

  init(header: TiebaForumHeaderView) {
    self.header = header
    super.init(frame: .zero)
    backgroundColor = .clear
    isOpaque = false
    header.translatesAutoresizingMaskIntoConstraints = false
    addSubview(header)
    let pad = header.topAnchor.constraint(equalTo: topAnchor)
    padConstraint = pad
    NSLayoutConstraint.activate([
      pad,
      header.leadingAnchor.constraint(equalTo: leadingAnchor),
      header.trailingAnchor.constraint(equalTo: trailingAnchor),
      header.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func setTopPad(_ pad: CGFloat) {
    guard let padConstraint, padConstraint.constant != pad else { return }
    padConstraint.constant = pad
  }

  /// 名片上滑时，过半已经藏到导航栏后面的文字和按钮对读屏隐藏。
  /// `line` 是遮挡线在本视图里的纵坐标；nil = 名片完全展开，全部恢复。
  func hideCoveredElements(above line: CGFloat?) {
    if line != nil { layoutIfNeeded() }
    updateCoveredElements(in: header, above: line)
  }

  private func updateCoveredElements(in parent: UIView, above line: CGFloat?) {
    for child in parent.subviews {
      guard
        child is UIControl || child is UILabel || child is TiebaForumAvatarView
          || child.isAccessibilityElement
      else {
        updateCoveredElements(in: child, above: line)
        continue
      }
      let covered = line.map { child.convert(child.bounds, to: self).midY < $0 } ?? false
      if child.accessibilityElementsHidden != covered { child.accessibilityElementsHidden = covered }
    }
  }
}
