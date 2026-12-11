// 首页分段只有轨道采样背景。选中块、文字和触摸区域独立，拖动时只移动一颗指示器。
import QuartzCore
import UIKit

final class TiebaExploreSegmentedControl: UIControl, UIGestureRecognizerDelegate {
  private enum Metrics {
    static let visualHeight: CGFloat = 38
    static let horizontalInset: CGFloat = 4
    static let verticalInset: CGFloat = 4
    static let minimumSegmentWidth: CGFloat = 64
    static let compactScale: CGFloat = 0.95
    static let minimumHitHeight: CGFloat = ceil(CGFloat(44) / compactScale)
    static let maximumSegmentPointSize: CGFloat = 22
    static let indicatorDampingRatio: CGFloat = 0.82
  }

  private static let indicatorAnimationKey = "tieba.explore.segment.spring"

  /// 图文从轨道背后经过时保持可读；增强对比度时使用系统正文色。
  private static let unselectedTextColor = UIColor { trait in
    if trait.accessibilityContrast == .high { return .label }
    return trait.userInterfaceStyle == .dark
      ? UIColor(white: 0.83, alpha: 1)
      : UIColor(white: 0.25, alpha: 1)
  }

  /// 选中胶囊表面色：浅色模式下清透白玻璃高光，深色模式下柔和半透提亮。
  private static let indicatorFillColor = UIColor { trait in
    if trait.accessibilityContrast == .high {
      return trait.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.28)
        : UIColor.black.withAlphaComponent(0.14)
    }
    return trait.userInterfaceStyle == .dark
      ? UIColor.white.withAlphaComponent(0.19)
      : UIColor.white.withAlphaComponent(0.88)
  }

  private let buttons: [UIButton]
  private let glassBackdrop = TiebaGlassContainerView.makeEffect()
  private let indicator = UIView()
  private let panGesture = UIPanGestureRecognizer()
  private(set) var selectedSegmentIndex = 0

  private var lastLayoutSize: CGSize = .zero
  private var panStartIndicatorX: CGFloat = 0
  private var panPreviewIndex = 0
  private var visualHighlightedIndex = 0
  private var isChromeCompact = false
  private var isTrackingExternalScroll = false
  private var externalProgress: CGFloat = 0
  private var visualFrame: CGRect = .zero
  private var traitRegistration: UITraitChangeRegistration?

  init(titles: [String]) {
    if titles.isEmpty { fatalError("分段控件至少需要一个 segment") }
    self.buttons = titles.enumerated().map { index, title in
      Self.makeButton(title: title, index: index)
    }
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    isAccessibilityElement = false
    backgroundColor = .clear
    setupGlass()
    setupIndicator()
    setupButtons()
    setupPanGesture()
    updateButtonStates(visualIndex: 0)
    traitRegistration = registerForTraitChanges([
      UITraitPreferredContentSizeCategory.self,
      UITraitAccessibilityContrast.self,
      UITraitUserInterfaceStyle.self,
    ]) { (control: TiebaExploreSegmentedControl, _: UITraitCollection) in
      control.updateButtonStates(visualIndex: control.visualHighlightedIndex)
      control.updateBorderAppearance()
      control.invalidateIntrinsicContentSize()
      control.setNeedsLayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var intrinsicContentSize: CGSize {
    let widest = buttons.reduce(CGFloat(Metrics.minimumSegmentWidth)) { partial, button in
      max(partial, ceil(button.intrinsicContentSize.width))
    }
    let buttonHeight = buttons.reduce(CGFloat.zero) { partial, button in
      max(partial, button.intrinsicContentSize.height)
    }
    let visualHeight = max(Metrics.visualHeight, ceil(buttonHeight) + Metrics.verticalInset * 2)
    let width = CGFloat(buttons.count) * widest + Metrics.horizontalInset * 2
    return CGSize(width: ceil(width), height: max(Metrics.minimumHitHeight, visualHeight))
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let buttonHeight = buttons.reduce(CGFloat.zero) { partial, button in
      max(partial, button.intrinsicContentSize.height)
    }
    let preferredVisualHeight = max(
      Metrics.visualHeight,
      ceil(buttonHeight) + Metrics.verticalInset * 2
    )
    let visualHeight = min(bounds.height, preferredVisualHeight)
    visualFrame = CGRect(
      x: 0,
      y: (bounds.height - visualHeight) / 2,
      width: bounds.width,
      height: visualHeight
    )
    glassBackdrop.frame = visualFrame
    glassBackdrop.layer.cornerRadius = visualFrame.height / 2

    let content = visualFrame.insetBy(dx: Metrics.horizontalInset, dy: Metrics.verticalInset)
    guard content.width > 0, content.height > 0, !buttons.isEmpty else { return }
    let segmentWidth = content.width / CGFloat(buttons.count)
    for (index, button) in buttons.enumerated() {
      // 按压时按钮有缩放，始终按未缩放的槽位计算轨迹和命中区。
      button.bounds.size = CGSize(width: segmentWidth, height: bounds.height)
      button.center = CGPoint(x: content.minX + (CGFloat(index) + 0.5) * segmentWidth, y: bounds.midY)
    }

    let sizeChanged = lastLayoutSize != bounds.size
    lastLayoutSize = bounds.size
    if panGesture.state == .changed, segmentWidth > 0 {
      // 拖动经过分界线时标题字重发生变化，跟随手指位置重新布局。
      let offset = panStartIndicatorX + panGesture.translation(in: self).x - buttons[0].center.x
      applyIndicatorForProgress(min(max(offset / segmentWidth, 0), CGFloat(buttons.count - 1)))
    } else if isTrackingExternalScroll {
      applyIndicatorForProgress(externalProgress)
    } else {
      let selectedFrame = indicatorFrame(for: selectedSegmentIndex)
      if sizeChanged {
        indicator.layer.removeAnimation(forKey: Self.indicatorAnimationKey)
        indicator.transform = .identity
        indicator.frame = selectedFrame
      } else if indicator.layer.animation(forKey: Self.indicatorAnimationKey) == nil {
        indicator.transform = .identity
        indicator.frame = selectedFrame
      }
    }
    if sizeChanged || indicator.layer.shadowPath == nil {
      indicator.layer.cornerRadius = indicator.bounds.height / 2
      indicator.layer.shadowPath = UIBezierPath(
        roundedRect: indicator.bounds, cornerRadius: indicator.layer.cornerRadius
      ).cgPath
    }
  }

  private func indicatorFrame(for index: Int) -> CGRect {
    guard buttons.indices.contains(index) else { return .zero }
    return CGRect(
      x: buttons[index].center.x - buttons[index].bounds.width / 2,
      y: visualFrame.minY + Metrics.verticalInset,
      width: buttons[index].bounds.width,
      height: max(visualFrame.height - Metrics.verticalInset * 2, 0)
    )
  }

  private func updateBorderAppearance() {
    let isDark = traitCollection.userInterfaceStyle == .dark
    let highContrast = traitCollection.accessibilityContrast == .high
    let scale = max(traitCollection.displayScale, 1)
    let ink = UIColor.label.resolvedColor(with: traitCollection)
    if #available(iOS 26.0, *) {
      glassBackdrop.layer.borderWidth = highContrast ? 1 : 0
    } else {
      glassBackdrop.layer.borderWidth = highContrast ? 1 : 1 / scale
    }
    glassBackdrop.layer.borderColor = ink.withAlphaComponent(highContrast ? 0.55 : 0.14).cgColor
    indicator.layer.borderWidth = highContrast ? 1 : 1 / scale
    indicator.layer.borderColor = ink.withAlphaComponent(highContrast ? 0.75 : 0.09).cgColor
    indicator.layer.shadowOpacity = isDark ? 0.18 : 0.10
  }

  // MARK: - 外部入口

  /// 点击仍然切页，长按才展开内容来源。菜单由系统管理，不另加手势。
  func setRecommendationMenu(_ menu: UIMenu) {
    guard let button = buttons.first else { return }
    button.menu = menu
    button.showsMenuAsPrimaryAction = false
    button.accessibilityHint = "切换到推荐，长按选择内容来源"
  }

  func setSelectedSegmentIndex(_ index: Int, animated: Bool, notify: Bool) {
    guard buttons.indices.contains(index) else { return }
    let changed = index != selectedSegmentIndex
    isTrackingExternalScroll = false
    selectedSegmentIndex = index
    externalProgress = CGFloat(index)
    updateButtonStates(visualIndex: index)
    moveIndicator(to: index, animated: animated)
    if changed, notify {
      super.sendActions(for: .valueChanged)
    }
  }

  /// 横向分页滚动时的 1:1 连续进度驱动（progress ∈ [0, count - 1]，支持边缘阻尼回弹）。
  func setScrollProgress(_ progress: CGFloat) {
    guard !buttons.isEmpty else { return }
    isTrackingExternalScroll = true
    externalProgress = progress
    indicator.layer.removeAnimation(forKey: Self.indicatorAnimationKey)
    applyIndicatorForProgress(progress)

    let maxIndex = buttons.count - 1
    let nearest = min(max(Int(progress.rounded()), 0), maxIndex)
    if nearest != visualHighlightedIndex {
      updateButtonStates(visualIndex: nearest)
    }
  }

  /// 横向分页停稳时收束状态，同步最终选中索引。
  func finishScrollTracking(at index: Int) {
    guard buttons.indices.contains(index) else { return }
    isTrackingExternalScroll = false
    selectedSegmentIndex = index
    externalProgress = CGFloat(index)
    indicator.transform = .identity
    updateButtonStates(visualIndex: index)
    moveIndicator(to: index, animated: false)
  }

  /// 纵向滚动时的轻收纳态：柔和缩小 5% 并轻收 2pt，保持可点击、不生硬消失。
  func setChromeCompact(_ compact: Bool, animated: Bool) {
    guard compact != isChromeCompact else { return }
    isChromeCompact = compact
    let apply = {
      // 效果视图的祖先保持 alpha = 1，避免收起后材质消失。
      self.transform = compact
        ? CGAffineTransform(translationX: 0, y: -2).scaledBy(x: Metrics.compactScale, y: Metrics.compactScale)
        : .identity
    }
    guard animated, !TiebaReduceMotion.isEnabled else {
      apply()
      return
    }
    TiebaMotionSpec.snappy(apply)
  }

  private func applyIndicatorForProgress(_ rawProgress: CGFloat) {
    guard buttons.count > 1, let first = buttons.first else { return }
    let segmentWidth = first.bounds.width
    guard segmentWidth > 0 else { return }
    let maxIdx = CGFloat(buttons.count - 1)
    // 边缘轻微橡皮筋阻尼，避免滑出胶囊外框。
    let effectiveProgress: CGFloat
    if rawProgress < 0 {
      effectiveProgress = rawProgress * 0.18
    } else if rawProgress > maxIdx {
      effectiveProgress = maxIdx + (rawProgress - maxIdx) * 0.18
    } else {
      effectiveProgress = rawProgress
    }
    let centerX = first.center.x + effectiveProgress * segmentWidth
    let height = max(visualFrame.height - Metrics.verticalInset * 2, 0)
    indicator.transform = .identity
    indicator.bounds = CGRect(x: 0, y: 0, width: segmentWidth, height: height)
    indicator.center = CGPoint(x: centerX, y: visualFrame.midY)

    // 中间态（靠近 x.5）轻微横向拉伸 6%，模拟液态玻璃液滴流动感。
    if !TiebaReduceMotion.isEnabled {
      let clamped = min(max(rawProgress, 0), maxIdx)
      let frac = clamped - floor(clamped)
      let stretch = sin(frac * .pi) * 0.06
      if stretch > 0.001 {
        indicator.transform = CGAffineTransform(scaleX: 1 + stretch, y: 1 - stretch * 0.35)
      }
    }
  }

  // MARK: - 装配

  private func setupGlass() {
    glassBackdrop.isUserInteractionEnabled = false
    glassBackdrop.layer.cornerRadius = Metrics.visualHeight / 2
    glassBackdrop.layer.cornerCurve = .continuous
    glassBackdrop.clipsToBounds = true
    updateBorderAppearance()
    addSubview(glassBackdrop)
  }

  private func setupIndicator() {
    indicator.isUserInteractionEnabled = false
    indicator.backgroundColor = Self.indicatorFillColor
    indicator.layer.cornerCurve = .continuous
    indicator.layer.shadowColor = UIColor.black.cgColor
    indicator.layer.shadowRadius = 4
    indicator.layer.shadowOffset = CGSize(width: 0, height: 1)
    insertSubview(indicator, aboveSubview: glassBackdrop)
  }

  private func setupButtons() {
    for button in buttons {
      button.addTarget(self, action: #selector(handleButtonTap(_:)), for: .touchUpInside)
      addSubview(button)
    }
  }

  private func setupPanGesture() {
    panGesture.addTarget(self, action: #selector(handlePan(_:)))
    panGesture.delegate = self
    panGesture.cancelsTouchesInView = true
    addGestureRecognizer(panGesture)
  }

  private static func makeButton(title: String, index: Int) -> UIButton {
    var config = UIButton.Configuration.plain()
    config.title = title
    config.image = nil
    config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
    config.baseForegroundColor = unselectedTextColor
    config.titleLineBreakMode = .byTruncatingTail
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var outgoing = incoming
      outgoing.font = Self.segmentFont(weight: .medium)
      return outgoing
    }
    let button = UIButton(type: .system)
    button.configuration = config
    button.tag = index
    button.accessibilityLabel = title
    button.accessibilityHint = "切换动态内容分类"
    button.accessibilityTraits = .button
    button.configurationUpdateHandler = { button in
      button.alpha = button.isHighlighted ? 0.72 : 1
      TiebaLiquidAnimation.press(
        button,
        isPressed: button.isHighlighted,
        animated: TiebaMotionWiring.isPressFeedbackAnimated,
        scale: 0.95
      )
    }
    return button
  }

  private static func segmentFont(weight: UIFont.Weight) -> UIFont {
    let scaled = TiebaSimpleText.font(size: 14, weight: weight)
    guard scaled.pointSize <= Metrics.maximumSegmentPointSize else {
      return UIFont.systemFont(ofSize: Metrics.maximumSegmentPointSize, weight: weight)
    }
    return scaled
  }

  // MARK: - Selection

  @objc private func handleButtonTap(_ sender: UIButton) {
    guard buttons.indices.contains(sender.tag) else { return }
    setSelectedSegmentIndex(sender.tag, animated: true, notify: true)
  }

  private func updateButtonStates(visualIndex: Int) {
    visualHighlightedIndex = visualIndex
    for (index, button) in buttons.enumerated() {
      let isSelected = index == visualIndex
      var config = button.configuration
      config?.baseForegroundColor = isSelected ? .label : Self.unselectedTextColor
      config?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var outgoing = incoming
        outgoing.font = Self.segmentFont(weight: isSelected ? .semibold : .medium)
        return outgoing
      }
      button.configuration = config
      var traits = button.accessibilityTraits
      if isSelected {
        traits.insert(.selected)
      } else {
        traits.remove(.selected)
      }
      button.accessibilityTraits = traits
    }
  }

  private func moveIndicator(to index: Int, animated: Bool) {
    guard buttons.indices.contains(index) else { return }
    let targetFrame = indicatorFrame(for: index)
    guard targetFrame.width > 0 else { return }
    let key = Self.indicatorAnimationKey
    indicator.transform = .identity
    if !animated || TiebaReduceMotion.isEnabled {
      indicator.layer.removeAnimation(forKey: key)
      indicator.frame = targetFrame
      return
    }

    let fromX = indicator.layer.presentation()?.position.x ?? indicator.center.x
    indicator.layer.removeAnimation(forKey: key)
    indicator.frame = targetFrame

    let spring = CASpringAnimation(keyPath: "position.x")
    let mass = TiebaMotionSpec.Spring.ios26Mass
    let stiffness = TiebaMotionSpec.Spring.ios26Stiffness
    spring.mass = mass
    spring.stiffness = stiffness
    spring.damping = 2 * sqrt(stiffness * mass) * Metrics.indicatorDampingRatio
    spring.fromValue = fromX
    spring.toValue = targetFrame.midX
    spring.duration = spring.settlingDuration
    spring.isRemovedOnCompletion = true
    TiebaAnimationFrameRate.align(spring, to: self)
    indicator.layer.add(spring, forKey: key)
  }

  // MARK: - 胶囊内直接跟手拖动

  override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
    let velocity = pan.velocity(in: self)
    return abs(velocity.x) > abs(velocity.y)
  }

  @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
    switch gesture.state {
    case .began:
      isTrackingExternalScroll = false
      panStartIndicatorX = indicator.layer.presentation()?.position.x ?? indicator.center.x
      panPreviewIndex = selectedSegmentIndex
      indicator.layer.removeAnimation(forKey: Self.indicatorAnimationKey)
      indicator.transform = .identity
    case .changed:
      guard let first = buttons.first, let last = buttons.last, first.bounds.width > 0 else { return }
      let proposedX = panStartIndicatorX + gesture.translation(in: self).x
      let x = min(max(proposedX, first.center.x), last.center.x)
      applyIndicatorForProgress((x - first.center.x) / first.bounds.width)
      let preview = nearestIndex(to: x)
      if preview != panPreviewIndex {
        panPreviewIndex = preview
        TiebaSceneHaptics.fire("segment")
        updateButtonStates(visualIndex: preview)
      }
    case .ended:
      let projectedX = indicator.center.x + gesture.velocity(in: self).x * 0.08
      let target = nearestIndex(to: projectedX)
      let previous = selectedSegmentIndex
      selectedSegmentIndex = target
      externalProgress = CGFloat(target)
      updateButtonStates(visualIndex: target)
      moveIndicator(to: target, animated: true)
      if target != previous {
        sendActions(for: .valueChanged)
      }
    case .cancelled, .failed:
      updateButtonStates(visualIndex: selectedSegmentIndex)
      moveIndicator(to: selectedSegmentIndex, animated: true)
    default:
      break
    }
  }

  private func nearestIndex(to x: CGFloat) -> Int {
    guard !buttons.isEmpty else { return 0 }
    var result = 0
    var minDistance = CGFloat.greatestFiniteMagnitude
    for (index, button) in buttons.enumerated() {
      let distance = abs(button.center.x - x)
      if distance < minDistance {
        minDistance = distance
        result = index
      }
    }
    return result
  }
}
