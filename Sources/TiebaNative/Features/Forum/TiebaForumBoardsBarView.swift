import UIKit

/// 吧页吸顶板块栏。JXPaging 把帖子列表排在栏下方，背后只有页面底色。
/// 使用纯色轨道和一个滑动的选中胶囊，保留吸顶高度和横向滚动。
@MainActor
final class TiebaForumBoardsBarView: UIView {
  var onSelect: ((Int) -> Void)?

  private(set) var selectedIndex = 0
  private var titles: [String] = []
  private var chipColor: UIColor = .secondarySystemFill
  private var onChipColor: UIColor = .label
  private let glassContainer = UIView()
  private let scrollView = UIScrollView()
  private let activeLens = UIView()
  private var buttons: [UIButton] = []
  private var lastLayoutSize: CGSize = .zero

  static let barHeight: CGFloat = 46
  private static let pillHeight: CGFloat = 34
  private static let horizontalPadding: CGFloat = 12
  private static let itemSpacing: CGFloat = 6
  private static let maxPillFontSize: CGFloat = 20

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false

    glassContainer.translatesAutoresizingMaskIntoConstraints = false
    glassContainer.layer.cornerRadius = Self.barHeight / 2
    glassContainer.layer.cornerCurve = .continuous
    glassContainer.clipsToBounds = true
    addSubview(glassContainer)

    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.backgroundColor = .clear
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.alwaysBounceHorizontal = true
    scrollView.contentInsetAdjustmentBehavior = .never
    glassContainer.addSubview(scrollView)

    activeLens.isUserInteractionEnabled = false
    activeLens.layer.cornerRadius = Self.pillHeight / 2
    activeLens.layer.cornerCurve = .continuous
    activeLens.isHidden = true
    scrollView.addSubview(activeLens)

    NSLayoutConstraint.activate([
      glassContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      glassContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      glassContainer.topAnchor.constraint(equalTo: topAnchor),
      glassContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
      scrollView.leadingAnchor.constraint(equalTo: glassContainer.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: glassContainer.trailingAnchor),
      scrollView.topAnchor.constraint(equalTo: glassContainer.topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: glassContainer.bottomAnchor),
    ])

    updateSurfaceAppearance()
    registerForTraitChanges([
      UITraitPreferredContentSizeCategory.self,
      UITraitUserInterfaceStyle.self,
      UITraitAccessibilityContrast.self,
    ]) { (bar: TiebaForumBoardsBarView, _: UITraitCollection) in
      bar.updateSurfaceAppearance()
      bar.refreshButtonAppearance()
      bar.lastLayoutSize = .zero
      bar.setNeedsLayout()
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(transparencyDidChange(_:)),
      name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil
    )
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override var intrinsicContentSize: CGSize {
    CGSize(width: UIView.noIntrinsicMetric, height: Self.barHeight)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let size = glassContainer.bounds.size
    guard size.width > 0, size.height > 0, size != lastLayoutSize else { return }
    lastLayoutSize = size
    glassContainer.layer.cornerRadius = size.height / 2
    layer.shadowPath = UIBezierPath(roundedRect: glassContainer.frame, cornerRadius: size.height / 2).cgPath
    // 首次吸顶布局时内层滚动视图可能还没有尺寸，先让它贴合轨道。
    glassContainer.layoutIfNeeded()
    layoutButtons()
    scrollSelectedIntoView(animated: false)
  }

  // MARK: - 对外 API

  func setBoards(_ titles: [String]) {
    guard titles != self.titles else { return }
    self.titles = titles
    if selectedIndex >= titles.count { selectedIndex = max(0, titles.count - 1) }
    rebuildButtons()
    lastLayoutSize = .zero
    setNeedsLayout()
  }

  func setSelected(_ index: Int, animated: Bool) {
    // 点按后分页器会同步回传同一索引，避免这次回传截断正在进行的滑移。
    guard titles.indices.contains(index), index != selectedIndex else { return }
    selectedIndex = index
    refreshButtonAppearance()
    let animate = animated && !TiebaReduceMotion.isEnabled && window != nil
    moveLens(to: index, animated: animate)
    scrollSelectedIntoView(animated: animate)
  }

  func applyColors(chip: UIColor, onChip: UIColor) {
    chipColor = chip
    onChipColor = onChip
    updateSurfaceAppearance()
    refreshButtonAppearance()
  }

  // MARK: - 轨道与选中态

  @objc private func transparencyDidChange(_ notification: Notification) {
    updateSurfaceAppearance()
  }

  private func updateSurfaceAppearance() {
    let isDark = traitCollection.userInterfaceStyle == .dark
    let highContrast = traitCollection.accessibilityContrast == .high
    let solid = highContrast || UIAccessibility.isReduceTransparencyEnabled
    let scale = max(traitCollection.displayScale, 1)
    let trackAlpha: CGFloat = solid ? 1 : 0.94
    glassContainer.backgroundColor = isDark
      ? UIColor(red: 0.115, green: 0.118, blue: 0.135, alpha: trackAlpha)
      : UIColor(red: 0.925, green: 0.932, blue: 0.947, alpha: trackAlpha)
    glassContainer.layer.borderWidth = 1 / scale
    glassContainer.layer.borderColor = (highContrast ? UIColor.label : chipColor)
      .resolvedColor(with: traitCollection).cgColor
    activeLens.backgroundColor = isDark
      ? UIColor(red: 0.265, green: 0.272, blue: 0.305, alpha: 1)
      : .white
    activeLens.layer.borderWidth = highContrast ? 1.5 : 1 / scale
    activeLens.layer.borderColor = UIColor.label.resolvedColor(with: traitCollection)
      .withAlphaComponent(highContrast ? 1 : (isDark ? 0.18 : 0.09)).cgColor
    activeLens.layer.shadowColor = UIColor.black.cgColor
    activeLens.layer.shadowOpacity = highContrast ? 0 : (isDark ? 0.16 : 0.07)
    activeLens.layer.shadowRadius = 3
    activeLens.layer.shadowOffset = CGSize(width: 0, height: 1)
    layer.shadowColor = UIColor.black.cgColor
    layer.shadowOpacity = highContrast ? 0 : (isDark ? 0.16 : 0.045)
    layer.shadowRadius = 7
    layer.shadowOffset = CGSize(width: 0, height: 2)
  }

  private func rebuildButtons() {
    for button in buttons { button.removeFromSuperview() }
    buttons.removeAll(keepingCapacity: true)
    for (index, title) in titles.enumerated() {
      let button = UIButton(type: .system)
      button.tag = index
      button.setTitle(title, for: .normal)
      button.titleLabel?.lineBreakMode = .byTruncatingTail
      button.accessibilityLabel = title
      button.accessibilityIdentifier = "forum-board-\(index)"
      button.addTarget(self, action: #selector(handleButtonTap(_:)), for: .touchUpInside)
      button.addTarget(self, action: #selector(handlePressDown(_:)), for: .touchDown)
      button.addTarget(
        self,
        action: #selector(handlePressUp(_:)),
        for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
      )
      scrollView.addSubview(button)
      buttons.append(button)
    }
    activeLens.isHidden = buttons.isEmpty
    refreshButtonAppearance()
  }

  private func refreshButtonAppearance() {
    let highContrast = traitCollection.accessibilityContrast == .high
    let unselected = onChipColor.resolvedColor(with: traitCollection).withAlphaComponent(0.72)
    for (index, button) in buttons.enumerated() {
      let isSelected = index == selectedIndex
      button.titleLabel?.font = Self.measureFont(selected: isSelected)
      button.setTitleColor(isSelected || highContrast ? .label : unselected, for: .normal)
      button.accessibilityTraits = isSelected ? [.button, .selected] : .button
    }
  }

  private func layoutButtons() {
    guard !buttons.isEmpty else {
      scrollView.contentSize = .zero
      activeLens.isHidden = true
      return
    }
    // 点击区域占满 46pt 的轨道，34pt 的选中胶囊独立居中。
    let containerHeight = glassContainer.bounds.height
    var x = Self.horizontalPadding
    let font = Self.measureFont(selected: true)
    // 超长的服务端板块名最多占一屏，读屏仍能获取完整标题。
    let maxWidth = max(44, glassContainer.bounds.width - 2 * Self.horizontalPadding)
    for (index, button) in buttons.enumerated() {
      let title = titles[index] as NSString
      let measuredWidth = ceil(title.size(withAttributes: [.font: font]).width) + 28
      let width = min(maxWidth, max(44, measuredWidth))
      button.bounds = CGRect(x: 0, y: 0, width: width, height: max(44, containerHeight))
      button.center = CGPoint(x: x + width / 2, y: containerHeight / 2)
      x += width + Self.itemSpacing
    }
    let contentWidth = max(x - Self.itemSpacing + Self.horizontalPadding, scrollView.bounds.width)
    scrollView.contentSize = CGSize(width: contentWidth, height: containerHeight)
    activeLens.isHidden = false
    moveLens(to: selectedIndex, animated: false)
  }

  private func moveLens(to index: Int, animated: Bool) {
    guard buttons.indices.contains(index) else { return }
    let button = buttons[index]
    guard button.bounds.width > 0 else { return }
    // 按钮的触控高度大于胶囊高度，仅取其宽度和中心。
    let lens = activeLens.layer
    let current = lens.presentation() ?? lens
    let oldPosition = current.position
    let oldBounds = current.bounds
    let oldPath = current.shadowPath
    lens.removeAllAnimations()
    activeLens.bounds = CGRect(x: 0, y: 0, width: button.bounds.width, height: Self.pillHeight)
    activeLens.center = button.center
    let path = UIBezierPath(roundedRect: activeLens.bounds, cornerRadius: Self.pillHeight / 2).cgPath
    lens.shadowPath = path
    guard animated, !oldBounds.isEmpty else { return }

    // 同一颗弹簧驱动位置、宽度和阴影。连点时从当前画面接续，避免阴影先跳到新宽度。
    @MainActor func spring(_ keyPath: String, from: Any, to: Any) {
      TiebaLayerMotion.spring(
        lens, keyPath: keyPath, from: from, to: to, parameters: TiebaMotionSpec.snappySpring,
        key: keyPath, frameRateHost: self
      )
    }
    spring("position", from: NSValue(cgPoint: oldPosition), to: NSValue(cgPoint: lens.position))
    if oldBounds != lens.bounds {
      spring("bounds", from: NSValue(cgRect: oldBounds), to: NSValue(cgRect: lens.bounds))
      if let oldPath { spring("shadowPath", from: oldPath, to: path) }
    }
  }

  private func scrollSelectedIntoView(animated: Bool) {
    guard buttons.indices.contains(selectedIndex), scrollView.bounds.width > 0 else { return }
    let centeredX = buttons[selectedIndex].center.x - scrollView.bounds.width / 2
    let maxOffset = max(scrollView.contentSize.width - scrollView.bounds.width, 0)
    let clamped = min(max(centeredX, 0), maxOffset)
    scrollView.setContentOffset(CGPoint(x: clamped, y: 0), animated: animated)
  }

  private static func measureFont(selected: Bool) -> UIFont {
    let weight: UIFont.Weight = selected ? .semibold : .medium
    let scaled = TiebaSimpleText.font(size: 14, weight: weight)
    guard scaled.pointSize > maxPillFontSize else { return scaled }
    return UIFont.systemFont(ofSize: maxPillFontSize, weight: weight)
  }

  @objc private func handleButtonTap(_ sender: UIButton) {
    let index = sender.tag
    guard index != selectedIndex else { return }
    TiebaSceneHaptics.fire("segment")
    setSelected(index, animated: true)
    onSelect?(index)
  }

  @objc private func handlePressDown(_ sender: UIButton) {
    // 只缩放文字，按住时仍保留原有命中范围。
    guard let title = sender.titleLabel else { return }
    TiebaLiquidAnimation.press(
      title, isPressed: true, animated: TiebaMotionWiring.isPressFeedbackAnimated, scale: 0.94)
  }

  @objc private func handlePressUp(_ sender: UIButton) {
    guard let title = sender.titleLabel else { return }
    TiebaLiquidAnimation.press(
      title, isPressed: false, animated: TiebaMotionWiring.isPressFeedbackAnimated, scale: 0.94)
  }
}
