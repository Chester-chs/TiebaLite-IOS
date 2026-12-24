//  查看器/列表共用的胶囊文本件（页码、提示）。
//  从 UI/Media/TiebaPhotoBrowserChrome.swift 拆出：UI/Components 的设置页也要用它。

import JXPhotoBrowser
import Nuke
import UIKit

final class TiebaPhotoBrowserPillView: UIView {
  private static let horizontalPadding: CGFloat = 16
  private static let verticalPadding: CGFloat = 9
  private static let contentGap: CGFloat = 6
  private static let indicatorSize: CGFloat = 18
  private static let progressHeight: CGFloat = 3
  private static let cornerRadius: CGFloat = 18

  private let glassBackground: UIVisualEffectView
  private let removeOnHide: Bool
  private var generation = 0

  /// 阴影用原生 layer.shadow*：形状在 layoutSubviews 里用 shadowPath 跟随，
  /// 不再烤九宫格图（自绘阴影图已删）。
  /// B1 进场动画的键（hide / 复用前要摘掉，否则会带着在途动画）。
  private static let entranceKey = "tieba.pill.entrance"

  /// [接线 UI/Nodes/TiebaStatusNode] 改前这里是两个控件：UIActivityIndicatorView 转圈 +
  /// 一张静态结果图（checkmark.circle.fill / exclamationmark.circle.fill）。进度只有底部那条
  /// 3pt 线性条，转圈与结果之间也没有过渡。
  /// 改后合成一个状态指示器：进行中是**确定进度环**（有 fraction 就画弧、没有就不确定转圈），
  /// 结果态是 0→1 的勾选描边（失败走 icon 态）。尺寸槽仍是 18pt，布局不变。
  private let statusNode = TiebaStatusNode()
  private let label = UILabel()
  private let progressTrack = UIView()
  private let progressFill = UIView()
  private var progressFraction: Double?
  private var hideWorkItem: DispatchWorkItem?

  init(overMedia: Bool = false, removeOnHide: Bool = false) {
    self.removeOnHide = removeOnHide
    // 只有看图时才透出照片。设置与列表的提示需要遮住下面的字。
    let tint = UIColor(red: 28 / 255, green: 28 / 255, blue: 30 / 255, alpha: 0.62)
    glassBackground = TiebaGlassContainerView.makeEffect(tint: overMedia ? tint : nil, clear: overMedia)
    super.init(frame: .zero)
    glassBackground.isUserInteractionEnabled = false
    glassBackground.layer.cornerRadius = Self.cornerRadius
    glassBackground.layer.cornerCurve = .continuous
    glassBackground.clipsToBounds = true
    addSubview(glassBackground)
    layer.cornerRadius = Self.cornerRadius
    layer.cornerCurve = .continuous
    layer.shadowColor = UIColor.black.cgColor
    layer.shadowOpacity = 0.10
    layer.shadowRadius = 6
    layer.shadowOffset = CGSize(width: 0, height: 2)
    isUserInteractionEnabled = false
    isHidden = true

    let foreground: UIColor = overMedia ? .white : .label
    statusNode.foregroundColor = foreground.resolvedColor(with: traitCollection)
    if !overMedia {
      registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
        (pill: TiebaPhotoBrowserPillView, _: UITraitCollection) in
        // 进度环用 CGColor 绘制，需要在主题变化时重新解析颜色。
        pill.statusNode.foregroundColor = UIColor.label.resolvedColor(with: pill.traitCollection)
      }
    }
    statusNode.isHidden = true
    glassBackground.contentView.addSubview(statusNode)

    label.textColor = foreground
    // Dynamic Type：与 TiebaStatusPill 同口径（UIFontMetrics 缩放 + 标签自动跟随字号档）。
    // 等宽数字：胶囊文案含"正在保存… 45%"这类进度读数和页码（"3 / 12"），等宽数字
    // 让逐帧变化的数字不抖动（tabular 会保留 Dynamic Type 的字体度量，不改变字号）。
    label.font = TiebaFont.tabular(TiebaSimpleText.font(size: 14, weight: .medium))
    label.adjustsFontForContentSizeCategory = true
    label.numberOfLines = 2
    label.textAlignment = .center
    label.lineBreakMode = .byTruncatingTail
    glassBackground.contentView.addSubview(label)

    progressTrack.backgroundColor = foreground.withAlphaComponent(0.18)
    progressTrack.layer.cornerRadius = 1.5
    progressTrack.clipsToBounds = true
    progressTrack.isHidden = true
    progressTrack.addSubview(progressFill)
    progressFill.backgroundColor = foreground
    glassBackground.contentView.addSubview(progressTrack)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  override var intrinsicContentSize: CGSize {
    var width = Self.horizontalPadding * 2
    if !statusNode.isHidden {
      width += Self.indicatorSize + Self.contentGap
    }
    // 看图页和列表页最多给胶囊 82% 的宽度。先按这个宽度折行，长文字的第二行才有高度。
    let hostWidth = superview?.bounds.width ?? 0
    let textWidth = hostWidth > 0 ? min(max(floor(hostWidth * 0.82) - width, 1), 300) : 300
    let labelSize = label.sizeThatFits(
      CGSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
    )
    width += min(labelSize.width, textWidth)
    let progressExtra: CGFloat = progressFraction != nil ? Self.progressHeight + 2 : 0
    return CGSize(
      width: ceil(width),
      height: max(labelSize.height, Self.indicatorSize) + Self.verticalPadding * 2 + progressExtra
    )
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    glassBackground.frame = bounds
    layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Self.cornerRadius).cgPath
    let progressExtra = progressFraction != nil ? Self.progressHeight + 2 : 0
    var x = Self.horizontalPadding
    let contentHeight = max(bounds.height - Self.verticalPadding * 2 - progressExtra, 0)
    let indicatorY = Self.verticalPadding + (contentHeight - Self.indicatorSize) / 2
    if !statusNode.isHidden {
      statusNode.frame = CGRect(x: x, y: indicatorY, width: Self.indicatorSize, height: Self.indicatorSize)
      x += Self.indicatorSize + Self.contentGap
    }
    label.frame = CGRect(
      x: x,
      y: Self.verticalPadding,
      width: max(bounds.width - x - Self.horizontalPadding, 0),
      height: contentHeight
    )
    guard progressFraction != nil else { return }
    let track = CGRect(
      x: Self.horizontalPadding,
      y: bounds.height - Self.verticalPadding - Self.progressHeight,
      width: max(bounds.width - Self.horizontalPadding * 2, 0),
      height: Self.progressHeight
    )
    progressTrack.frame = track
    progressFill.frame = CGRect(
      x: 0,
      y: 0,
      width: track.width * CGFloat(min(max(progressFraction ?? 0, 0), 1)),
      height: track.height
    )
  }

  /// 进行中态。progress = nil 时不显示进度条。
  func show(text: String, progress: Double?) {
    hideWorkItem?.cancel()
    hideWorkItem = nil
    label.text = text
    statusNode.isHidden = false
    // 进度未知时，关闭自转仍会留下弧长循环。减弱动态时直接显示静态沙漏。
    if progress == nil && TiebaReduceMotion.isEnabled {
      statusNode.setState(.icon(.systemImage("hourglass")), animated: false)
    } else {
      statusNode.setState(.progress(
        value: progress.map { CGFloat(min(max($0, 0), 1)) },
        cancelEnabled: false,
        appearance: nil,
        animateRotation: !TiebaReduceMotion.isEnabled
      ))
    }
    progressFraction = progress
    progressTrack.isHidden = (progress == nil)
    isHidden = false
    setNeedsLayout()
    invalidateIntrinsicContentSize()
    playEntrance()
  }

  /// 只移动和缩放整颗胶囊，避免半透明祖先干扰玻璃采样。
  private func playEntrance() {
    generation &+= 1
    for view in [label, statusNode, progressTrack] as [UIView] {
      view.layer.removeAnimation(forKey: "opacity")
      view.alpha = 1
    }
    layer.removeAnimation(forKey: Self.entranceKey)
    guard !TiebaReduceMotion.isEnabled else { return }
    let duration = TiebaAnimationDuration.stateChange
    let count = 10
    let group = CAAnimationGroup()
    let translation = CAKeyframeAnimation(keyPath: "transform.translation.y")
    translation.values = TiebaBakedKeyframes.numbers(from: 8.0, to: 0.0, count: count, easing: .easeOut)
    let scale = CAKeyframeAnimation(keyPath: "transform.scale")
    scale.values = TiebaBakedKeyframes.numbers(from: 0.94, to: 1.0, count: count, easing: .easeInEaseOut)
    group.animations = [translation, scale]
    group.duration = duration
    // 模型值已经是终态，动画起播前用 backwards 填首帧 —— 避免"第一帧闪一下终态"。
    group.fillMode = .backwards
    group.timingFunction = CAMediaTimingFunction(name: .linear)
    TiebaAnimationFrameRate.align(group, to: self)
    layer.add(group, forKey: Self.entranceKey)
  }

  func update(progress: Double) {
    progressFraction = min(max(progress, 0), 1)
    progressTrack.isHidden = false
    // 环与底部线性条同一个值：环给"还要多久"的直观量，条保留原有观感（M 级进度口径不变）。
    statusNode.setState(.progress(
      value: CGFloat(progressFraction ?? 0),
      cancelEnabled: false,
      appearance: nil,
      animateRotation: !TiebaReduceMotion.isEnabled
    ))
    setNeedsLayout()
    invalidateIntrinsicContentSize()
  }

  /// 结果态：图标 + 文案，2.2s 后自动淡出（旧查看器 2200ms）。
  func showResult(success: Bool, text: String) {
    // 成功 = 0→1 的勾选描边（TiebaStatusCheckContext 在 init 里就起描边）；失败 = 感叹号图标。
    statusNode.setState(success
      ? .check(appearance: nil)
      : .icon(.systemImage("exclamationmark.circle.fill")))
    statusNode.isHidden = false
    label.text = text
    progressFraction = nil
    progressTrack.isHidden = true
    isHidden = false
    setNeedsLayout()
    invalidateIntrinsicContentSize()
    playEntrance()
    // 所在页面已经关掉时，这条提示谁也看不见，也就不该念出来打断别的页面。
    if tiebaIsOnScreen { TiebaAccessibilityAnnouncer.announce(text) }
    hideWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.hide() }
    hideWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: item)
  }

  func hide() {
    hideWorkItem?.cancel()
    hideWorkItem = nil
    generation &+= 1
    let hidingGeneration = generation
    layer.removeAnimation(forKey: Self.entranceKey)
    TiebaAnimation.animate(duration: 0.18, animations: {
      self.statusNode.alpha = 0
      self.label.alpha = 0
      self.progressTrack.alpha = 0
    }) { _ in
      guard self.generation == hidingGeneration else { return }
      self.isHidden = true
      // 可复用胶囊仍在窗口上，单纯隐藏不会停止进度环的图层动画。
      self.statusNode.setState(.none, animated: false)
      if self.removeOnHide { self.removeFromSuperview() }
    }
  }
}
