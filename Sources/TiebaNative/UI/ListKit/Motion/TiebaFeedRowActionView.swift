// 从 TiebaFeedRowMotionViews.swift 拆出（按类型分文件，纯搬运、整类型逐字搬走）。

import UIKit

// MARK: - 操作栏单元（图标 + 计数）

/// UIControl 跟踪（不是手势）：滚动开始时 UIScrollView 会 cancel 子视图
/// tracking，不抢 scroll pan、也不会留悬挂的按压状态。
// 访问级 private → internal（H10 拆分，Lead 裁决 B）：final 被留在 TiebaFeedRowView.swift 的主类 TiebaFeedRowView 引用，
// 拆分后跨文件 private 不可见；只放宽这一处，其余成员访问级不动。
final class TiebaFeedRowActionView: UIControl {
  private let iconView = UIImageView()
  private let label = UILabel()
  private var lastSystemImage = ""
  private var lastText = ""
  private var lastFont: UIFont?
  private var lastTint: UIColor?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isAccessibilityElement = false
    iconView.contentMode = .scaleAspectFit
    iconView.isAccessibilityElement = false
    label.textAlignment = .center
    label.baselineAdjustment = .alignCenters
    label.lineBreakMode = .byTruncatingMiddle
    label.numberOfLines = 1
    label.adjustsFontSizeToFitWidth = true
    // 极大辅助字号下即使改成上图下文，长计数（如 1234.5万）仍可能比整列宽。
    label.minimumScaleFactor = 0.2
    label.isAccessibilityElement = false
    addSubview(iconView)
    addSubview(label)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  func configure(systemImage: String, text: String, tint: UIColor, font: UIFont) {
    if lastSystemImage != systemImage {
      lastSystemImage = systemImage
      iconView.image = TiebaSymbols.image(
        systemImage,
        pointSize: TiebaFeedRowLayout.actionIconSize,
        weight: .regular
      )
    }
    if lastText != text {
      lastText = text
      label.text = text
    }
    if lastFont != font {
      lastFont = font
      label.font = font
    }
    if lastTint != tint {
      lastTint = tint
      iconView.tintColor = tint
      label.textColor = tint
    }
  }

  /// 帧计划已分配整列热区，并在列内居中图文。再次扣边距会把短数字挤小。
  ///
  /// 点赞时图标和计数正处在放大动画里（transform ≠ identity），这时写 frame 会按放大倍数
  /// 反算出偏小的 bounds，动画结束后计数就一直缩在小一号。bounds + center 不受 transform 影响。
  func layout(iconFrame: CGRect, labelFrame: CGRect) {
    Self.place(iconView, in: iconFrame)
    Self.place(label, in: labelFrame)
  }

  private static func place(_ view: UIView, in frame: CGRect) {
    view.bounds = CGRect(origin: .zero, size: frame.size)
    view.center = CGPoint(x: frame.midX, y: frame.midY)
  }

  /// 点赞 pop / 计数跳动的动画载体（旧实现的两层动画视图）。
  var iconLayer: CALayer { iconView.layer }
  var labelLayer: CALayer { label.layer }
}
