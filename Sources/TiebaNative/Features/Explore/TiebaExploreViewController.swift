// 首页各分段按需挂载，独立保留列表位置。玻璃仅覆盖控件，状态栏用静态渐隐保护文字。
import UIKit

final class TiebaExploreViewController: UIViewController, TiebaTabReselectable, TiebaNativeScreen {
  /// 顶部和横滑始终只有两页。旧偏好只决定「推荐」的内容，不再增加分页。
  private let segmented = TiebaExploreSegmentedControl(titles: ["推荐", "热榜"])
  private typealias Source = (title: String, controller: UIViewController)
  private var sourceAccount = TiebaPageCache.currentAccountKey()
  private var sourceObservers: [TiebaPreferenceObservation] = []
  private lazy var sources = makeSources()

  private func makeSources() -> [Source] {
    var list: [Source] = [
      ("系统推荐", TiebaExploreFeedViewController(segment: .personalized)),
      ("关注的吧动态", TiebaExploreFeedViewController(segment: .followed)),
    ]
    if TiebaPreferences.bool("exploreShowConcern", default: false) {
      list.append(("关注的人", TiebaExploreFeedViewController(segment: .concern)))
    }
    if TiebaPreferences.bool("exploreShowSquare", default: false) {
      list.append(("广场", TiebaSquareViewController()))
    }
    return list
  }

  private var initialFeed: UIViewController {
    let followed = sources[1].controller
    if !TiebaFollowedFeed.prefersRecommendFirst,
      let feed = followed as? TiebaExploreFeedViewController, feed.isLoggedIn
    {
      return followed
    }
    return sources[0].controller
  }
  /// 顶部静态渐隐面纱：零实时模糊开销，让列表文字平滑溶入悬浮分段胶囊下方。
  private let topFadeVeil = UIView()
  private let topFadeGradient = CAGradientLayer()
  private let pagerScrollView = UIScrollView()
  private var pageSlots: [UIView] = []

  private lazy var segments: [UIViewController] = [
    initialFeed,
    TiebaHotListViewController(),
  ]

  private var activeIndex = 0
  private var lastPagerSize: CGSize = .zero
  private var isProgrammaticPageScroll = false
  private var pageScrollAnimator: UIViewPropertyAnimator?

  /// 悬浮玻璃胶囊占据的视觉高度（含上下呼吸留白）；子页将 safeAreaTop + headerHeight 算入 contentInsetTop。
  private let headerHeight: CGFloat = 52
  /// 纵向滚动方向滞回累积（与 TiebaMotionSpec.Scroll.directionFlipThreshold 同源，防止抖动）。
  private var lastVerticalScrollOffsetY: CGFloat = 0
  private var accumulatedVerticalDeltaY: CGFloat = 0

  /// 顶栏由悬浮 Liquid Glass 胶囊承载，系统导航栏不重复输出标题。
  var isPushedPage = false
  var screenTitle: String? { isPushedPage ? "首页" : "" }
  var screenTitleView: UIView? { nil }
  var screenPrefersLargeTitle: Bool { false }
  /// 顶栏就是本屏的悬浮分段胶囊：整条系统栏隐藏，胶囊贴在状态栏/灵动岛下方。
  var screenPrefersNavigationBarHidden: Bool { !isPushedPage }

  // 「我的」移出底栏后，第一个可见页面仍提供回到设置的入口。
  var showsProfileShortcut = false {
    didSet { if isViewLoaded { updateProfileShortcut() } }
  }
  private var profileButton: UIButton?

  private func updateProfileShortcut() {
    guard showsProfileShortcut else {
      profileButton?.removeFromSuperview()
      profileButton = nil
      return
    }
    guard profileButton == nil else { return }
    var config: UIButton.Configuration
    if #available(iOS 26.0, *) {
      config = .glass()
    } else {
      config = .gray()
    }
    config.image = UIImage(systemName: "person.crop.circle")
    config.cornerStyle = .capsule
    config.baseForegroundColor = .label
    let button = UIButton(configuration: config, primaryAction: UIAction { _ in
      TiebaNavigator.shared.navigate(.profile)
    })
    button.accessibilityLabel = "我的"
    button.accessibilityIdentifier = "tabs.openProfile"
    button.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(button)
    NSLayoutConstraint.activate([
      button.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
      button.centerYAnchor.constraint(equalTo: segmented.centerYAnchor),
      button.widthAnchor.constraint(equalToConstant: 44),
      button.heightAnchor.constraint(equalToConstant: 44),
      segmented.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -4),
    ])
    profileButton = button
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaListAppearance.pageBackground

    setupPager()
    setupFloatingChrome()
    attachChildIfNeeded(at: 0)
    updateChildInsets()
    // 冷启动恢复账号和手动切换账号走不同的通知。只在来源归属真的变化时重建。
    for name in [TiebaAppBootstrap.didPrepareContent, TiebaSession.didChangeNotification] {
      let token = NotificationCenter.default.addObserver(
        forName: name, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.refreshSourcesIfAccountChanged() }
      }
      sourceObservers.append(TiebaPreferenceObservation(observer: token))
    }
    refreshSourcesIfAccountChanged()
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    updateChildInsets()
    view.setNeedsLayout()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    layoutTopChrome()
    layoutPagerIfNeeded()
    updateChildInsets()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    (segments[activeIndex] as? TiebaExploreFeedViewController)?.handleFocus()
    #if DEBUG
    if ProcessInfo.processInfo.environment["TIEBA_UI_AUTO_REFRESH"] == "1" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
        self?.tabReselected()
      }
    }
    #endif
  }

  // MARK: - 外部协议

  func tabReselected() {
    segmented.setChromeCompact(false, animated: true)
    (segments[activeIndex] as? TiebaTabReselectable)?.tabReselected()
  }

  func screenThemeDidChange() {
    view.backgroundColor = TiebaListAppearance.pageBackground
    view.setNeedsLayout()
    for source in sources where source.controller.isViewLoaded {
      (source.controller as? TiebaExploreFeedViewController)?.screenThemeDidChange()
      (source.controller as? TiebaSquareViewController)?.screenThemeDidChange()
    }
  }

  // MARK: - 装配

  private func setupPager() {
    pagerScrollView.isPagingEnabled = true
    pagerScrollView.showsHorizontalScrollIndicator = false
    pagerScrollView.showsVerticalScrollIndicator = false
    pagerScrollView.bounces = true
    pagerScrollView.alwaysBounceVertical = false
    pagerScrollView.alwaysBounceHorizontal = true
    pagerScrollView.isDirectionalLockEnabled = true
    pagerScrollView.scrollsToTop = false
    pagerScrollView.contentInsetAdjustmentBehavior = .never
    pagerScrollView.delegate = self
    pagerScrollView.backgroundColor = .clear
    pagerScrollView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(pagerScrollView)

    pageSlots = segments.map { _ in
      let slot = UIView()
      slot.backgroundColor = .clear
      pagerScrollView.addSubview(slot)
      return slot
    }

    NSLayoutConstraint.activate([
      pagerScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      pagerScrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      pagerScrollView.topAnchor.constraint(equalTo: view.topAnchor),
      pagerScrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
  }

  private func setupFloatingChrome() {
    topFadeVeil.isUserInteractionEnabled = false
    topFadeVeil.backgroundColor = .clear
    topFadeVeil.layer.addSublayer(topFadeGradient)
    view.addSubview(topFadeVeil)
    registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
      (controller: TiebaExploreViewController, _: UITraitCollection) in
      controller.view.setNeedsLayout()
    }

    segmented.accessibilityLabel = "首页内容分区"
    updateSourceMenu()
    segmented.addTarget(self, action: #selector(handleSegmentChange), for: .valueChanged)
    view.addSubview(segmented)

    NSLayoutConstraint.activate([
      segmented.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      segmented.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
      segmented.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: TiebaDesignSystem.Space.m),
      segmented.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -TiebaDesignSystem.Space.m),
    ])
    updateProfileShortcut()
  }

  private func layoutTopChrome() {
    // 只在系统状态栏下方留一小段过渡，让图片的颜色能进入分段玻璃。
    let veilHeight = view.safeAreaInsets.top + (traitCollection.accessibilityContrast == .high ? 60 : 38)
    topFadeVeil.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: veilHeight)
    topFadeGradient.frame = topFadeVeil.bounds
    TiebaGlassContainerView.configureTopFadeGradient(topFadeGradient, traits: traitCollection)
    view.bringSubviewToFront(topFadeVeil)
    view.bringSubviewToFront(segmented)
    if let profileButton { view.bringSubviewToFront(profileButton) }
  }

  private func layoutPagerIfNeeded() {
    let size = pagerScrollView.bounds.size
    guard size.width > 0, size.height > 0, size != lastPagerSize else { return }
    lastPagerSize = size
    pagerScrollView.contentSize = CGSize(
      width: size.width * CGFloat(segments.count),
      height: size.height
    )
    for (index, slot) in pageSlots.enumerated() {
      slot.frame = CGRect(
        x: CGFloat(index) * size.width,
        y: 0,
        width: size.width,
        height: size.height
      )
    }
    let targetOffsetX = CGFloat(activeIndex) * size.width
    if abs(pagerScrollView.contentOffset.x - targetOffsetX) > 0.5 {
      pagerScrollView.setContentOffset(CGPoint(x: targetOffsetX, y: 0), animated: false)
    }
  }

  private func updateChildInsets() {
    let inset = view.safeAreaInsets.top + headerHeight
    // 未挂载的页面在 attachChildIfNeeded 中取得最新留白。提前赋值会触发热榜加载。
    for child in segments where child.parent === self && child.isViewLoaded {
      if let feed = child as? TiebaExploreFeedViewController {
        feed.chromeTopInset = inset
      } else if let hot = child as? TiebaHotListViewController {
        hot.chromeTopInset = inset
      } else if let square = child as? TiebaSquareViewController {
        square.chromeTopInset = inset
      }
    }
  }

  // MARK: - 纵向滚动胶囊轻收纳

  private func handleChildVerticalScroll(_ offsetY: CGFloat, from child: UIViewController) {
    guard child === segments[activeIndex] else { return }
    let inset = view.safeAreaInsets.top + headerHeight
    let traveledFromTop = offsetY + inset
    if traveledFromTop <= 12 {
      accumulatedVerticalDeltaY = 0
      lastVerticalScrollOffsetY = offsetY
      segmented.setChromeCompact(false, animated: true)
      return
    }
    let delta = offsetY - lastVerticalScrollOffsetY
    lastVerticalScrollOffsetY = offsetY
    if (delta > 0 && accumulatedVerticalDeltaY < 0) || (delta < 0 && accumulatedVerticalDeltaY > 0) {
      accumulatedVerticalDeltaY = delta
    } else {
      accumulatedVerticalDeltaY += delta
    }
    let threshold = TiebaMotionSpec.Scroll.directionFlipThreshold
    if accumulatedVerticalDeltaY > threshold, traveledFromTop > 48 {
      segmented.setChromeCompact(true, animated: true)
      accumulatedVerticalDeltaY = 0
    } else if accumulatedVerticalDeltaY < -threshold {
      segmented.setChromeCompact(false, animated: true)
      accumulatedVerticalDeltaY = 0
    }
  }

  // MARK: - 分段切换与子页懒挂载

  private func refreshSourcesIfAccountChanged() {
    let current = TiebaPageCache.currentAccountKey()
    guard current != sourceAccount else { return }
    sourceAccount = current
    // 菜单中暂时离屏的来源也各自保留了列表，换号时一起释放。热榜不换页。
    for source in sources {
      (source.controller as? TiebaExploreFeedViewController)?.invalidateFeedRequests()
    }
    detachFeed()
    sources = makeSources()
    segments[0] = initialFeed
    updateSourceMenu()
    if activeIndex == 0 || pagerScrollView.isDragging || pagerScrollView.isDecelerating {
      attachChildIfNeeded(at: 0)
      resetVerticalScrollTracker(for: activeIndex)
    }
  }

  private func detachFeed() {
    let previous = segments[0]
    guard previous.parent === self else { return }
    previous.willMove(toParent: nil)
    previous.viewIfLoaded?.removeFromSuperview()
    previous.removeFromParent()
  }

  private func updateSourceMenu() {
    let actions = sources.enumerated().map { index, source in
      UIAction(title: source.title, state: segments[0] === source.controller ? .on : .off) { [weak self] _ in
        self?.selectSource(at: index)
      }
    }
    segmented.setRecommendationMenu(UIMenu(title: "推荐内容", children: actions))
  }

  private func selectSource(at index: Int) {
    guard sources.indices.contains(index) else { return }
    var next = sources[index].controller
    if let feed = next as? TiebaExploreFeedViewController, feed.segment == .followed, !feed.isLoggedIn {
      // 游客只能看系统推荐。菜单勾选、阅读位置和真正显示的内容必须一致。
      next = sources[0].controller
      TiebaStatusPill.shared.show(message: "登录后可看关注动态，当前显示系统推荐", style: .info)
    }
    let previous = segments[0]
    if next !== previous {
      // 只替换第一页，热榜和各来源的阅读位置都保留。菜单选择不改写启动偏好。
      detachFeed()
      segments[0] = next
      updateSourceMenu()
    }
    let replacingVisibleSource = activeIndex == 0 && next !== previous
    scrollToPage(0, animated: false)
    // 从热榜切过来时 notifyBecameVisible 已处理聚焦。
    if replacingVisibleSource, let feed = next as? TiebaExploreFeedViewController {
      feed.handleFocus()
    }
  }

  @objc private func handleSegmentChange() {
    let index = segmented.selectedSegmentIndex
    guard segments.indices.contains(index) else { return }
    TiebaSceneHaptics.fire("segment")
    scrollToPage(index, animated: true)
  }

  private func scrollToPage(_ index: Int, animated: Bool) {
    guard segments.indices.contains(index) else { return }
    attachChildIfNeeded(at: index)
    let previous = activeIndex
    activeIndex = index
    segmented.setChromeCompact(false, animated: true)
    resetVerticalScrollTracker(for: index)

    let pageWidth = pagerScrollView.bounds.width
    guard pageWidth > 0 else {
      notifyBecameVisible(at: index, previous: previous)
      return
    }
    let targetOffset = CGPoint(x: CGFloat(index) * pageWidth, y: 0)
    pageScrollAnimator?.stopAnimation(true)
    pageScrollAnimator = nil

    guard animated, !TiebaReduceMotion.isEnabled, view.window != nil else {
      isProgrammaticPageScroll = false
      pagerScrollView.setContentOffset(targetOffset, animated: false)
      segmented.finishScrollTracking(at: index)
      notifyBecameVisible(at: index, previous: previous)
      return
    }

    isProgrammaticPageScroll = true
    let animator = UIViewPropertyAnimator(
      duration: TiebaMotionSpec.fluidSpring.settlingDuration,
      timingParameters: TiebaMotionSpec.fluidSpring.timingParameters
    )
    animator.addAnimations { [weak self] in
      self?.pagerScrollView.contentOffset = targetOffset
    }
    animator.addCompletion { [weak self] _ in
      guard let self else { return }
      self.isProgrammaticPageScroll = false
      self.pageScrollAnimator = nil
      self.segmented.finishScrollTracking(at: self.activeIndex)
      self.notifyBecameVisible(at: self.activeIndex, previous: previous)
    }
    pageScrollAnimator = animator
    animator.startAnimation()
  }

  private func attachChildIfNeeded(at index: Int) {
    guard segments.indices.contains(index), pageSlots.indices.contains(index) else { return }
    let child = segments[index]
    guard child.parent !== self else { return }
    let slot = pageSlots[index]
    addChild(child)
    child.view.translatesAutoresizingMaskIntoConstraints = false
    slot.addSubview(child.view)
    NSLayoutConstraint.activate([
      child.view.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
      child.view.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
      child.view.topAnchor.constraint(equalTo: slot.topAnchor),
      child.view.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
    ])
    child.didMove(toParent: self)

    let inset = view.safeAreaInsets.top + headerHeight
    if let feed = child as? TiebaExploreFeedViewController {
      feed.chromeTopInset = inset
      feed.onChromeScrollChange = { [weak self, weak feed] offsetY in
        guard let self, let feed else { return }
        self.handleChildVerticalScroll(offsetY, from: feed)
      }
    } else if let hot = child as? TiebaHotListViewController {
      hot.chromeTopInset = inset
      hot.onChromeScrollChange = { [weak self, weak hot] offsetY in
        guard let self, let hot else { return }
        self.handleChildVerticalScroll(offsetY, from: hot)
      }
    } else if let square = child as? TiebaSquareViewController {
      square.chromeTopInset = inset
    }
  }

  private func resetVerticalScrollTracker(for index: Int) {
    accumulatedVerticalDeltaY = 0
    if let feed = segments[index] as? TiebaExploreFeedViewController {
      lastVerticalScrollOffsetY = feed.chromeScrollOffsetY
    } else if let hot = segments[index] as? TiebaHotListViewController {
      lastVerticalScrollOffsetY = hot.chromeScrollOffsetY
    } else {
      lastVerticalScrollOffsetY = 0
    }
  }

  private func notifyBecameVisible(at index: Int, previous: Int) {
    guard segments.indices.contains(index) else { return }
    if let feed = segments[index] as? TiebaExploreFeedViewController {
      feed.handleBecameVisible()
      if index != previous { feed.handleFocus() }
    }
    if index != previous {
      TiebaChrome.markChromeDirty()
      view.setNeedsLayout()
    }
  }
}

// MARK: - UIScrollViewDelegate（120Hz 横向分页跟手联动）

extension TiebaExploreViewController: UIScrollViewDelegate {
  func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
    guard scrollView === pagerScrollView else { return }
    pageScrollAnimator?.stopAnimation(true)
    pageScrollAnimator = nil
    isProgrammaticPageScroll = false
    segmented.setChromeCompact(false, animated: true)
    // 拖动开始即预挂载左右相邻页，避免划入过程出现空白帧。
    attachChildIfNeeded(at: activeIndex - 1)
    attachChildIfNeeded(at: activeIndex + 1)
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    guard scrollView === pagerScrollView, !isProgrammaticPageScroll else { return }
    let width = scrollView.bounds.width
    guard width > 0 else { return }
    let progress = scrollView.contentOffset.x / width
    segmented.setScrollProgress(progress)

    // 跨过边界时按需懒挂载即将入屏的分段。
    let low = Int(floor(progress))
    let high = Int(ceil(progress))
    attachChildIfNeeded(at: low)
    attachChildIfNeeded(at: high)
  }

  func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
    guard scrollView === pagerScrollView else { return }
    commitSettledPage()
  }

  func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
    guard scrollView === pagerScrollView, !decelerate else { return }
    commitSettledPage()
  }

  private func commitSettledPage() {
    let width = pagerScrollView.bounds.width
    guard width > 0 else { return }
    let settled = min(max(Int((pagerScrollView.contentOffset.x / width).rounded()), 0), segments.count - 1)
    let previous = activeIndex
    activeIndex = settled
    attachChildIfNeeded(at: settled)
    segmented.finishScrollTracking(at: settled)
    if settled != previous {
      TiebaSceneHaptics.fire("segment")
      resetVerticalScrollTracker(for: settled)
      notifyBecameVisible(at: settled, previous: previous)
    }
  }
}
