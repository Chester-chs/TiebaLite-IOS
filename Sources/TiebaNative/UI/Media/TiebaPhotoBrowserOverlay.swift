// 从 TiebaPhotoBrowser.swift 拆出（H10 千行文件拆分）：缩略图源视图 + 顶栏/页码覆盖层。

import JXPhotoBrowser
import Nuke
import UIKit

/// 转场源视图的替身：只做 Zoom 转场的几何/图像载体（恒隐藏）。矩形来自
/// 原生列表被点图片视图的窗口 frame；真缩略图在 Modal 底下保持可见。
final class TiebaPhotoSourceThumbnailView: UIImageView {}

// MARK: - 顶栏 chrome overlay（关闭 + 页码/标题 + 保存/分享）

/// 顶部用短渐变衬托白字。只有关闭、分享和保存三个独立圆钮使用玻璃。
final class TiebaPhotoBrowserChromeOverlay: UIView, JXPhotoBrowserOverlay {
  var onClose: (() -> Void)?
  /// 顶栏动作：与长按菜单同一套枚举（单一事实来源）。
  var onAction: ((TiebaPhotoBrowserAction) -> Void)?

  private static let buttonSize: CGFloat = 44
  private static let horizontalPadding: CGFloat = 16
  private static let bottomPadding: CGFloat = 8
  private static let minimumTopPadding: CGFloat = 30
  private static let fadeExtension: CGFloat = 12

  private let shade = CAGradientLayer()
  private var usesSolidBackground: Bool?
  private let glassHost = TiebaGlassContainerView()
  private let closeButton = UIButton(type: .system)
  private let saveButton = UIButton(type: .system)
  private let shareButton = UIButton(type: .system)
  /// UIPointerInteraction 的委托为弱引用。
  private var pointers: [TiebaPointerInteraction] = []
  private let counterLabel = UILabel()
  private let titleLabel = UILabel()
  /// 中间「页码 + 标题」列（持有它才能把这一行聚合成一个可访问单元，见 updateCounter）。
  private let centerStack = UIStackView()
  private let title: String?
  private var totalItems = 0

  init(title: String?) {
    self.title = title
    super.init(frame: .zero)
    build()
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  private func build() {
    shade.colors = [
      UIColor.black.withAlphaComponent(0.62).cgColor,
      UIColor.black.withAlphaComponent(0.58).cgColor,
      UIColor.clear.cgColor,
    ]
    layer.addSublayer(shade)
    glassHost.update(isDark: true)
    glassHost.translatesAutoresizingMaskIntoConstraints = false
    addSubview(glassHost)

    for button in [closeButton, shareButton, saveButton] {
      button.translatesAutoresizingMaskIntoConstraints = false
      glassHost.contentView.addSubview(button)
      NSLayoutConstraint.activate([
        button.widthAnchor.constraint(equalToConstant: Self.buttonSize),
        button.heightAnchor.constraint(equalToConstant: Self.buttonSize),
        button.centerYAnchor.constraint(equalTo: glassHost.centerYAnchor),
      ])
      pointers.append(TiebaPointerInteraction(view: button, style: .circle(nil)))
    }
    closeButton.accessibilityLabel = "关闭图片查看器"
    closeButton.addTarget(self, action: #selector(handleClose), for: .touchUpInside)
    saveButton.accessibilityLabel = "保存到相册"
    saveButton.addTarget(self, action: #selector(handleSave), for: .touchUpInside)
    shareButton.accessibilityLabel = "分享图片"
    shareButton.addTarget(self, action: #selector(handleShare), for: .touchUpInside)
    refreshAppearance()
    registerForTraitChanges([UITraitAccessibilityContrast.self]) {
      (overlay: TiebaPhotoBrowserChromeOverlay, _: UITraitCollection) in
      overlay.refreshAppearance()
    }
    for name in [
      UIAccessibility.reduceTransparencyStatusDidChangeNotification,
      UIApplication.didBecomeActiveNotification,
    ] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(accessibilityDidChange(_:)), name: name, object: nil
      )
    }

    counterLabel.textColor = .white
    // 页码 = 数字：等宽 tabular + Dynamic Type（与列表数字同一口径）。
    counterLabel.font = TiebaFont.tabular(TiebaSimpleText.font(size: 16, weight: .semibold))
    counterLabel.adjustsFontForContentSizeCategory = true
    counterLabel.adjustsFontSizeToFitWidth = true
    counterLabel.minimumScaleFactor = 0.75
    counterLabel.textAlignment = .center

    titleLabel.text = title
    titleLabel.textColor = .white
    titleLabel.font = TiebaSimpleText.font(size: 13, weight: .medium)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    titleLabel.isHidden = (title?.isEmpty ?? true)

    centerStack.addArrangedSubview(counterLabel)
    centerStack.addArrangedSubview(titleLabel)
    // 页码和标题由 updateCounter 合并成一条读屏文案。
    centerStack.accessibilityTraits = .staticText
    centerStack.axis = .vertical
    centerStack.alignment = .fill
    centerStack.spacing = 2
    centerStack.isUserInteractionEnabled = false
    centerStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(centerStack)

    let center = centerStack.centerXAnchor.constraint(equalTo: centerXAnchor)
    // 在窄屏和大字号下，先让页码保持完整，再尽量靠近屏幕中心。
    center.priority = UILayoutPriority(749)
    NSLayoutConstraint.activate([
      center,
      centerStack.centerYAnchor.constraint(equalTo: glassHost.centerYAnchor),
      centerStack.heightAnchor.constraint(lessThanOrEqualTo: glassHost.heightAnchor),
      centerStack.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: 8),
      centerStack.trailingAnchor.constraint(lessThanOrEqualTo: shareButton.leadingAnchor, constant: -8),
    ])
  }

  @objc private func accessibilityDidChange(_ notification: Notification) {
    refreshAppearance()
  }

  private func refreshAppearance() {
    let solid = UIAccessibility.isReduceTransparencyEnabled || traitCollection.accessibilityContrast == .high
    guard solid != usesSolidBackground else { return }
    usesSolidBackground = solid
    backgroundColor = solid ? .black : .clear
    shade.isHidden = solid

    // 让系统按钮提供一套按压反馈，保留独立的圆形轮廓和触摸区域。
    @MainActor func configuration(_ symbol: String, weight: UIImage.SymbolWeight) -> UIButton.Configuration {
      var config: UIButton.Configuration
      if solid {
        config = .filled()
        config.baseBackgroundColor = UIColor(white: 0.38, alpha: 1)
      } else if #available(iOS 26.0, *) {
        config = .glass()
      } else {
        config = .gray()
      }
      config.image = UIImage(
        systemName: symbol,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: weight)
      )
      config.contentInsets = .zero
      config.baseForegroundColor = .white
      config.cornerStyle = .capsule
      return config
    }
    closeButton.configuration = configuration("xmark", weight: .bold)
    saveButton.configuration = configuration("square.and.arrow.down", weight: .medium)
    shareButton.configuration = configuration("square.and.arrow.up", weight: .medium)
  }

  // MARK: JXPhotoBrowserOverlay

  func setup(with browser: JXPhotoBrowserViewController) {
    translatesAutoresizingMaskIntoConstraints = false
    let container = browser.view!
    // 只给按钮行留出安全区，暗衬始终延伸至屏幕上沿。大字号时允许文字撑高整行。
    let safe = container.safeAreaLayoutGuide
    let preferTop = glassHost.topAnchor.constraint(equalTo: safe.topAnchor)
    preferTop.priority = .defaultHigh
    let preferHeight = glassHost.heightAnchor.constraint(equalToConstant: Self.buttonSize)
    preferHeight.priority = .defaultLow
    NSLayoutConstraint.activate([
      topAnchor.constraint(equalTo: container.topAnchor),
      leadingAnchor.constraint(equalTo: container.leadingAnchor),
      trailingAnchor.constraint(equalTo: container.trailingAnchor),
      glassHost.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      glassHost.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      glassHost.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor),
      glassHost.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Self.minimumTopPadding),
      preferTop,
      glassHost.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.buttonSize),
      preferHeight,
      bottomAnchor.constraint(equalTo: glassHost.bottomAnchor, constant: Self.bottomPadding),
      closeButton.leadingAnchor.constraint(equalTo: glassHost.leadingAnchor, constant: Self.horizontalPadding),
      saveButton.trailingAnchor.constraint(equalTo: glassHost.trailingAnchor, constant: -Self.horizontalPadding),
      shareButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
    ])
  }

  func reloadData(numberOfItems: Int, pageIndex: Int) {
    totalItems = numberOfItems
    updateCounter(pageIndex: pageIndex)
  }

  func didChangedPageIndex(_ index: Int) {
    updateCounter(pageIndex: index)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // 等文字和按钮结束才淡出。渐变末端不接管图片的触摸。
    let height = bounds.height + Self.fadeExtension
    let fadeStart = max(0, bounds.height - Self.bottomPadding) / height
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
    shade.locations = [0, NSNumber(value: Double(fadeStart)), 1]
    CATransaction.commit()
  }

  private func updateCounter(pageIndex: Int) {
    // 单图隐藏页码。没有标题时，读屏也不应在两个按钮组之间停一次。
    centerStack.isAccessibilityElement = totalItems > 1 || !titleLabel.isHidden
    guard totalItems > 1 else {
      counterLabel.text = nil
      counterLabel.isHidden = true
      centerStack.accessibilityLabel = (title?.isEmpty ?? true) ? nil : title
      return
    }
    let safeIndex = max(0, min(pageIndex, max(totalItems - 1, 0)))
    counterLabel.isHidden = false
    counterLabel.text = "\(safeIndex + 1)/\(totalItems)"
    var parts = ["第 \(safeIndex + 1) 张，共 \(totalItems) 张"]
    if let title, !title.isEmpty { parts.append(title) }
    centerStack.accessibilityLabel = parts.joined(separator: "，")
  }

  // MARK: 显隐 / 动作

  /// 不改变玻璃和父视图的 alpha。单击、自动收起和取消拖动共用可中断的位移动画。
  func setVisible(_ visible: Bool, animated: Bool) {
    guard visible != isUserInteractionEnabled else { return }
    isUserInteractionEnabled = visible
    accessibilityElementsHidden = !visible
    guard animated, !TiebaReduceMotion.isEnabled, window != nil, bounds.height > 0 else {
      layer.removeAnimation(forKey: "transform")
      isHidden = !visible
      transform = .identity
      return
    }
    let hidden = CGAffineTransform(translationX: 0, y: -bounds.height - Self.fadeExtension)
    if isHidden {
      transform = hidden
      isHidden = false
    }
    UIView.animate(
      withDuration: TiebaAnimationDuration.tapFeedback,
      delay: 0,
      options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut],
      animations: { self.transform = visible ? .identity : hidden },
      completion: { [weak self] finished in
        guard finished, let self, !self.isUserInteractionEnabled else { return }
        self.isHidden = true
        self.transform = .identity
      }
    )
  }

  @objc private func handleClose() {
    TiebaSceneHaptics.fire("press")
    onClose?()
  }

  @objc private func handleSave() {
    TiebaSceneHaptics.fire("press")
    onAction?(.save)
  }

  @objc private func handleShare() {
    TiebaSceneHaptics.fire("press")
    onAction?(.share)
  }
}

// MARK: - 页变化事件 overlay（框架的页码通知通道）

/// 页码变化 → chrome 自动收起计时。用 overlay 而不是 KVO：
/// JXPhotoBrowserViewController.pageIndex 的 didSet 只通知 overlays
/// （JXPhotoBrowserViewController.swift:16-30）。
final class TiebaPhotoBrowserEventOverlay: UIView, JXPhotoBrowserOverlay {
  var onPageChanged: ((Int) -> Void)?
  private var lastIndex: Int?

  func setup(with browser: JXPhotoBrowserViewController) {
    isUserInteractionEnabled = false
    isHidden = true
  }

  func reloadData(numberOfItems: Int, pageIndex: Int) {
    // reloadData 在初始定位/布局后触发：只记录基线，不发首帧事件。
    lastIndex = pageIndex
  }

  func didChangedPageIndex(_ index: Int) {
    guard index != lastIndex else { return }
    lastIndex = index
    onPageChanged?(index)
  }
}
