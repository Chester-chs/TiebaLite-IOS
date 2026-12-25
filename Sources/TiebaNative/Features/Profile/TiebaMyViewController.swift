// 「我的」tab 根屏（旗舰级 iOS 26 原生贴吧个人中心）：
// - 顶部原生 Large Title + 导航栏快捷按钮（账号管理 / 设置，实例缓存零闪烁）。
// - 顶部个人英雄卡（tableHeaderView）：
//     · 头像驱动的极柔环境模糊光晕（低像素下采样 + systemChromeMaterial + 垂直渐变遮罩，
//       随用户头像色温自适应融入卡片底色，无硬边、无廉价霓虹渐变）；
//     · 72pt 头像 + 同心细环 + 昵称/简介 + 右侧「主页 >」胶囊提示；
//     · 三列可独立点击的社交统计（关注 / 粉丝 / 帖子），集成 TiebaCountRollLabel 120Hz
//       数字滚轮与 TiebaLiquidAnimation 弹簧按压，点击直达关注/粉丝列表或我的帖子。
// - 快捷操作固定四项：一键签到、我的收藏、浏览历史、关注的吧。有实际数据时才显示进度或吧数。
// - 下方直接显示浏览、内容、备份、版本等设置。账号管理和完整设置使用右上角按钮。
import Nuke
import NukeExtensions
import UIKit

final class TiebaMyViewController: TiebaSettingsViewController, TiebaTabReselectable, TiebaNativeScreen {
  private let headerView = TiebaMyHeaderView()
  private var canEditProfile = false
  private var signObserver: UUID?
  private var layoutObserver: TiebaPreferenceObservation?
  private var sessionObserver: TiebaPreferenceObservation?
  private var activeObservers: [TiebaPreferenceObservation] = []
  /// 正在补拉关注列表的那一代。换号会换代，旧请求回来时对不上就不算数。
  private var loadingForumsGeneration: UInt?

  override var overview: Overview { .profile(canEdit: canEditProfile) }
  var screenPrefersLargeTitle: Bool { true }

  /// 缓存导航栏按钮实例：避免 syncNativeScreenChrome 重复重建导致图标闪烁。
  private lazy var settingsBarItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "gearshape"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.primaryAction = UIAction { _ in
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.settings)
    }
    item.accessibilityLabel = "通用设置"
    return item
  }()

  private lazy var accountBarItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "person.2"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.primaryAction = UIAction { _ in
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.account)
    }
    item.accessibilityLabel = "账号管理"
    return item
  }()

  var screenRightBarItems: [UIBarButtonItem]? {
    TiebaUserAPI.isLoggedIn ? [settingsBarItem, accountBarItem] : [settingsBarItem]
  }

  private var account: TiebaAccountProfile?
  private var profile: TiebaUserProfile?
  private var profileUid = ""
  private var loadingProfileUid: String?
  private var profileTask: Task<Void, Never>?
  private var hasPlayedInitialEntrance = false
  private var measuredHeaderWidth: CGFloat = 0

  override func viewDidLoad() {
    super.viewDidLoad()
    view.tintColor = TiebaChromeTheme.current.tint
    headerView.onProfileTap = { [weak self] in self?.handleCardTap() }
    headerView.onStatTap = { [weak self] index in self?.handleStatTap(index) }
    headerView.onQuickActionTap = { [weak self] id in self?.handleQuickAction(id) }
    layoutObserver = TiebaPreferenceChange.observe(key: TiebaTabLayout.key) { [weak self] in
      self?.applyAccount(animateStats: false)
      self?.reload()
    }
    // 登录页是弹出的表单，关掉它不会触发 viewWillAppear，登录结果要靠通知刷新。
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleSessionChange() }
    }
    sessionObserver = TiebaPreferenceObservation(observer: token)
    // 从后台回来、停在本页跨过零点，都不会触发 viewWillAppear，签到数要在这里重读。
    for name in [UIApplication.didBecomeActiveNotification, UIApplication.significantTimeChangeNotification] {
      let token = NotificationCenter.default.addObserver(
        forName: name, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.view.window != nil else { return }
          self.reload(force: false)
        }
      }
      activeObservers.append(TiebaPreferenceObservation(observer: token))
    }
    registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
      (self: Self, _: UITraitCollection) in
      self.applyDynamicType()
    }
    reload(force: true)
  }

  private func handleSessionChange() {
    reload(force: true)
    // 右上角的账号按钮只在登录后出现。
    (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    TiebaUserAPI.refreshLoginSnapshot()
    reload(force: false)
    if signObserver == nil {
      signObserver = TiebaSignService.shared.addProgressObserver { [weak self] in
        guard !TiebaSignService.shared.isSigning else { return }
        self?.applyAccount(animateStats: false)
      }
    }
    (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if let signObserver {
      TiebaSignService.shared.removeProgressObserver(signObserver)
      self.signObserver = nil
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if !hasPlayedInitialEntrance {
      hasPlayedInitialEntrance = true
      headerView.playEntranceIfNeeded()
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    layoutTableHeaderIfNeeded()
  }

  func tabReselected() {
    reload(force: true)
  }

  func screenThemeDidChange() {
    view.tintColor = TiebaChromeTheme.current.tint
    reload()
    applyAccount(animateStats: false)
  }

  // MARK: - 列表

  private func layoutTableHeaderIfNeeded() {
    let width = view.bounds.width
    guard width > 0 else { return }
    let height = headerView.fittingHeight(forWidth: width)
    let current = headerView.frame
    guard form.tableHeaderView !== headerView
      || measuredHeaderWidth != width
      || abs(current.height - height) > 0.5
    else { return }
    measuredHeaderWidth = width
    headerView.frame = CGRect(x: 0, y: 0, width: width, height: height)
    form.tableHeaderView = headerView
  }

  // MARK: - 数据

  private func reload(force: Bool) {
    let loggedIn = TiebaUserAPI.isLoggedIn
    account = loggedIn ? currentAccount() : nil
    let uid = (account?.uid).flatMap { $0.isEmpty ? nil : $0 } ?? TiebaUserAPI.uid
    if !loggedIn || loadingProfileUid != uid {
      profileTask?.cancel()
      profileTask = nil
      loadingProfileUid = nil
    }
    if profileUid != (account?.uid ?? "") {
      profile = nil
      profileUid = ""
    }
    loadForumsIfNeeded()
    applyAccount(animateStats: false)
    guard loggedIn, !uid.isEmpty else {
      profile = nil
      profileUid = ""
      return
    }
    if !force, profile != nil, profileUid == uid { return }
    guard loadingProfileUid != uid else { return }
    loadingProfileUid = uid
    profileTask = Task { @MainActor [weak self] in
      let result = try? await TiebaUserAPI.profile(uid: uid)
      guard let self, !Task.isCancelled, self.loadingProfileUid == uid else { return }
      self.profileTask = nil
      self.loadingProfileUid = nil
      guard let result, TiebaUserAPI.uid == uid else { return }
      profile = result
      profileUid = uid
      applyAccount(animateStats: true)
    }
  }

  /// 冷启动直接进本页时内存里还没有关注列表，要取一次才有已签数和吧数（优先用磁盘缓存）。
  private func loadForumsIfNeeded() {
    guard TiebaUserAPI.isLoggedIn, TiebaFollowedForums.currentSnapshot() == nil else {
      loadingForumsGeneration = nil
      return
    }
    let generation = TiebaFollowedForums.generation
    guard loadingForumsGeneration != generation else { return }
    loadingForumsGeneration = generation
    Task { @MainActor [weak self] in
      _ = try? await TiebaFollowedForums.fetchAll()
      guard let self, self.loadingForumsGeneration == generation else { return }
      self.loadingForumsGeneration = nil
      // 失败也要重画一次，把「加载中」收掉。
      self.applyAccount(animateStats: false)
    }
  }

  private func currentAccount() -> TiebaAccountProfile? {
    let uid = TiebaUserAPI.uid
    var merged = TiebaAccountProfile()
    if let cached = TiebaUserAPI.cachedAccount(), uid.isEmpty || cached.uid == uid {
      merged = cached
    }
    let meta = uid.isEmpty ? TiebaSession.currentAccount() : TiebaSession.account(uid: uid)
    guard !merged.uid.isEmpty || meta != nil || !uid.isEmpty else { return nil }
    if merged.uid.isEmpty { merged.uid = meta?.uid ?? uid }
    if merged.name.isEmpty { merged.name = meta?.name ?? "" }
    if merged.nameShow.isEmpty { merged.nameShow = meta?.nameShow ?? "" }
    if merged.portrait.isEmpty { merged.portrait = meta?.portrait ?? "" }
    if merged.intro.isEmpty { merged.intro = meta?.intro ?? "" }
    if merged.fansNum == 0 { merged.fansNum = meta?.fansNum ?? 0 }
    if merged.concernNum == 0 { merged.concernNum = meta?.concernNum ?? 0 }
    if merged.postNum == 0 { merged.postNum = meta?.postNum ?? 0 }
    return merged
  }

  private static func firstNonEmpty(_ values: String?...) -> String? {
    for value in values {
      if let value, !value.isEmpty { return value }
    }
    return nil
  }

  private func applyDynamicType() {
    headerView.applyDynamicType()
    form.refreshTypography()
    layoutTableHeaderIfNeeded()
  }

  private func applyAccount(animateStats: Bool) {
    let loggedIn = TiebaUserAPI.isLoggedIn
    // 和顶部头像的跳转保持一致。只有当前账号的资料可用时才展示个人入口。
    let uid = TiebaUserAPI.uid
    let hasProfile = loggedIn && !uid.isEmpty && account?.uid == uid
    // 资料请求只需更新卡片。只有编辑入口发生变化时才重建下方分组。
    if canEditProfile != hasProfile {
      canEditProfile = hasProfile
      reload()
    }

    let displayName = hasProfile ? Self.firstNonEmpty(profile?.nameShow, account?.nameShow, account?.name) : nil
    let name = displayName ?? "贴吧用户"
    let intro = hasProfile ? introText() : ""
    let quickActions = buildQuickActions(hasProfile: hasProfile)

    headerView.configure(
      loggedIn: loggedIn,
      name: loggedIn ? name : "登录百度账号",
      intro: loggedIn ? intro : "同步关注的贴吧、一键签到与收藏夹",
      avatarURL: hasProfile ? avatarURL() : "",
      initial: String(name.prefix(1)),
      stats: hasProfile ? statValues() : [],
      quickActions: quickActions,
      tint: TiebaChromeTheme.current.tint,
      animateStats: animateStats
    )
    layoutTableHeaderIfNeeded()
  }

  private func introText() -> String {
    let intro = Self.firstNonEmpty(profile?.intro, account?.intro) ?? ""
    return intro.isEmpty ? "这个人很懒，还没有填写简介" : intro
  }

  private func avatarURL() -> String {
    let portrait = Self.firstNonEmpty(profile?.portrait, account?.portrait) ?? ""
    return TiebaSimpleRowParser.avatarURL(portrait)?.absoluteString ?? ""
  }

  private func statValues() -> [String] {
    [
      profile?.concernNum ?? account?.concernNum ?? 0,
      profile?.fansNum ?? account?.fansNum ?? 0,
      profile?.postNum ?? account?.postNum ?? 0,
    ].map { TiebaForumFormat.count(max($0, 0)) }
  }

  private func buildQuickActions(hasProfile: Bool) -> [TiebaMyQuickAction] {
    let themeTintHex = TiebaSettingsForm.tintHex(dark: TiebaChromeTheme.current.dark)
    func resolveColor(_ defaultHex: String) -> UIColor {
      TiebaFormColor.resolve(themeTintHex ?? defaultHex) ?? .systemBlue
    }

    var signSubtitle: String?
    var forumSubtitle: String?
    if hasProfile, let forums = TiebaFollowedForums.currentSnapshot(), !forums.isEmpty {
      let signed = forums.filter(\.isSign).count
      signSubtitle = signed >= forums.count ? "今日已全签" : "\(signed)/\(forums.count)"
      forumSubtitle = "\(forums.count) 个吧"
    } else if hasProfile, loadingForumsGeneration != nil {
      signSubtitle = "加载中"
      forumSubtitle = "加载中"
    }

    return [
      TiebaMyQuickAction(
        id: "oksign",
        title: "一键签到",
        subtitle: signSubtitle,
        icon: "checkmark.seal.fill",
        tint: resolveColor("#34C759")
      ),
      TiebaMyQuickAction(
        id: "threadstore",
        title: "我的收藏",
        subtitle: nil,
        icon: "bookmark.fill",
        tint: resolveColor("#FF3B30")
      ),
      TiebaMyQuickAction(
        id: "history",
        title: "浏览历史",
        subtitle: nil,
        icon: "clock.fill",
        tint: resolveColor("#FF9500")
      ),
      TiebaMyQuickAction(
        id: "forums",
        title: "关注的吧",
        subtitle: forumSubtitle,
        icon: "square.grid.2x2.fill",
        tint: resolveColor("#007AFF")
      ),
    ]
  }

  // MARK: - 动作

  private func handleCardTap() {
    guard TiebaUserAPI.isLoggedIn else { return }
    TiebaSceneHaptics.fire("press")
    TiebaUserAPI.navigateToOwnProfile()
  }

  private func handleStatTap(_ index: Int) {
    let uid = TiebaUserAPI.uid
    guard TiebaUserAPI.isLoggedIn, !uid.isEmpty, account?.uid == uid else { return }
    TiebaSceneHaptics.fire("press")
    switch index {
    case 0:
      presentSocialSheet(uid: uid, fans: false)
    case 1:
      presentSocialSheet(uid: uid, fans: true)
    case 2:
      TiebaNavigator.shared.navigate(.user(uid: uid, tab: "threads"))
    default:
      break
    }
  }

  private func presentSocialSheet(uid: String, fans: Bool) {
    let controller = TiebaUserSocialViewController(uid: uid, fans: fans)
    let nav = UINavigationController(rootViewController: controller)
    if let sheet = nav.sheetPresentationController {
      sheet.detents = [.large()]
      sheet.prefersGrabberVisible = true
    }
    present(nav, animated: true)
  }

  private func handleQuickAction(_ id: String) {
    TiebaSceneHaptics.fire("press")
    switch id {
    case "oksign":
      if TiebaUserAPI.isLoggedIn {
        TiebaNavigator.shared.navigate(.settingsOKSign)
      } else {
        TiebaNavigator.shared.navigate(.login)
      }
    case "threadstore":
      TiebaNavigator.shared.navigate(.threadstore)
    case "history":
      TiebaNavigator.shared.navigate(.history())
    case "forums":
      let uid = TiebaUserAPI.uid
      if !TiebaTabLayout.saved.hidden.contains(.index),
        TiebaUserAPI.isLoggedIn, !uid.isEmpty, account?.uid == uid
      {
        TiebaNavigator.shared.navigate(.user(uid: uid, tab: "forums"))
      } else {
        TiebaNavigator.shared.navigate(.index)
      }
    default:
      break
    }
  }
}

// MARK: - 快捷 Bento 模型与单格视图

private struct TiebaMyQuickAction {
  let id: String
  let title: String
  let subtitle: String?
  let icon: String
  let tint: UIColor
}

private final class TiebaMyQuickActionTile: UIControl {
  static var titleFont: UIFont { TiebaSimpleText.font(size: 13, weight: .semibold) }
  static let titleInset: CGFloat = 6
  static let titleMinimumScale: CGFloat = 0.85

  private let iconWell = UIView()
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let stack = UIStackView()

  var actionID = ""
  var onTap: ((String) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .secondarySystemGroupedBackground
    layer.cornerRadius = TiebaDesignSystem.Radius.card
    layer.cornerCurve = .continuous
    clipsToBounds = true
    isAccessibilityElement = true
    accessibilityTraits = .button

    iconWell.translatesAutoresizingMaskIntoConstraints = false
    iconWell.layer.cornerRadius = TiebaDesignSystem.Radius.media
    iconWell.layer.cornerCurve = .continuous
    iconWell.isUserInteractionEnabled = false

    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.contentMode = .scaleAspectFit
    iconView.isUserInteractionEnabled = false
    iconWell.addSubview(iconView)

    titleLabel.font = Self.titleFont
    titleLabel.textColor = .label
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 1
    titleLabel.adjustsFontSizeToFitWidth = true
    titleLabel.minimumScaleFactor = Self.titleMinimumScale
    titleLabel.isUserInteractionEnabled = false

    subtitleLabel.font = TiebaFont.tabular(TiebaSimpleText.font(size: 11, weight: .regular))
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.textAlignment = .center
    subtitleLabel.numberOfLines = 1
    subtitleLabel.adjustsFontSizeToFitWidth = true
    // 「今日已全签」比标题多一个字，大字号下要比标题多缩一点才放得下。
    subtitleLabel.minimumScaleFactor = 0.7
    subtitleLabel.isUserInteractionEnabled = false

    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 4
    stack.isUserInteractionEnabled = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(iconWell)
    stack.setCustomSpacing(8, after: iconWell)
    stack.addArrangedSubview(titleLabel)
    stack.addArrangedSubview(subtitleLabel)
    addSubview(stack)

    NSLayoutConstraint.activate([
      iconWell.widthAnchor.constraint(equalToConstant: 36),
      iconWell.heightAnchor.constraint(equalToConstant: 36),
      iconView.centerXAnchor.constraint(equalTo: iconWell.centerXAnchor),
      iconView.centerYAnchor.constraint(equalTo: iconWell.centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: 19),
      iconView.heightAnchor.constraint(equalToConstant: 19),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.titleInset),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.titleInset),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
    ])

    addTarget(self, action: #selector(handleTouchUpInside), for: .touchUpInside)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var isHighlighted: Bool {
    didSet {
      guard oldValue != isHighlighted else { return }
      TiebaLiquidAnimation.press(
        self,
        isPressed: isHighlighted,
        animated: TiebaMotionWiring.isPressFeedbackAnimated,
        scale: 0.94
      )
      alpha = isHighlighted ? 0.82 : 1.0
    }
  }

  func configure(_ action: TiebaMyQuickAction, showsDetails: Bool) {
    actionID = action.id
    iconWell.backgroundColor = action.tint.withAlphaComponent(0.13)
    iconView.image = UIImage(
      systemName: action.icon,
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
    )
    iconView.tintColor = action.tint
    titleLabel.text = action.title
    // 同一排标题对齐。无进度和吧数时整排都收掉副标题。
    subtitleLabel.isHidden = !showsDetails
    subtitleLabel.text = action.subtitle ?? " "
    accessibilityLabel = action.title
    accessibilityValue = action.subtitle
  }

  func applyDynamicType() {
    titleLabel.font = Self.titleFont
    subtitleLabel.font = TiebaFont.tabular(TiebaSimpleText.font(size: 11, weight: .regular))
  }

  @objc private func handleTouchUpInside() {
    onTap?(actionID)
  }
}

// MARK: - 可交互统计单列（带 120Hz 数字滚轮 + 弹簧按压）

private final class TiebaMyStatColumnButton: UIControl {
  private let rollLabel = TiebaCountRollLabel()
  private let titleLabel = UILabel()
  private let stack = UIStackView()

  var onTap: (() -> Void)?

  init(title: String) {
    super.init(frame: .zero)
    backgroundColor = .clear
    layer.cornerRadius = TiebaDesignSystem.Radius.media
    layer.cornerCurve = .continuous
    isAccessibilityElement = true
    accessibilityTraits = .button

    // 三个统计按钮等宽，滚轮的固有宽不能压过本列宽度。
    rollLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    rollLabel.isUserInteractionEnabled = false
    rollLabel.textColor = .label
    titleLabel.text = title
    titleLabel.textColor = .secondaryLabel
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 1
    titleLabel.isUserInteractionEnabled = false

    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 2
    stack.isUserInteractionEnabled = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(rollLabel)
    stack.addArrangedSubview(titleLabel)
    addSubview(stack)

    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      rollLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
    ])

    applyFonts()
    addTarget(self, action: #selector(handleTap), for: .touchUpInside)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var isHighlighted: Bool {
    didSet {
      guard oldValue != isHighlighted else { return }
      TiebaLiquidAnimation.press(
        self,
        isPressed: isHighlighted,
        animated: TiebaMotionWiring.isPressFeedbackAnimated,
        scale: 0.94
      )
      backgroundColor = isHighlighted ? UIColor.tertiarySystemFill : .clear
    }
  }

  func applyFonts() {
    rollLabel.font = TiebaFont.tabular(TiebaSimpleText.uiFont(style: .headline, weight: .semibold))
    titleLabel.font = TiebaSimpleText.uiFont(style: .caption1)
  }

  func setValue(_ text: String, animated: Bool) {
    rollLabel.setText(text, animated: animated)
    accessibilityLabel = "\(titleLabel.text ?? "") \(text)"
  }

  @objc private func handleTap() {
    onTap?()
  }
}

// MARK: - 英雄用户卡 + 快捷 Bento 舱（tableHeaderView）

private final class TiebaMyHeaderView: UIView {
  var onProfileTap: (() -> Void)?
  var onStatTap: ((Int) -> Void)?
  var onQuickActionTap: ((String) -> Void)?

  private let outerStack = UIStackView()

  // 英雄卡片容器
  private let heroCard = UIView()
  /// 头像驱动的极柔顶缘色温背板（低分辨率下采样 + GPU 双线性柔化，零 UIVisualEffectView 离屏模糊）。
  private let ambientImageView = UIImageView()
  private let ambientMaskLayer = CAGradientLayer()

  /// 头部可点控制层（支持 120Hz 弹簧按压，不影响下方统计列点击）。
  private let profileTouchControl = UIControl()
  private let avatarRing = UIView()
  private let avatar = TiebaForumAvatarView(size: 68)
  private let avatarPlaceholder = UIView()
  private let avatarPlaceholderIcon = UIImageView()
  private let nameLabel = UILabel()
  private let introLabel = UILabel()
  private let profilePill = UIView()
  private let profilePillLabel = UILabel()
  private let profilePillChevron = UIImageView()
  private let headerRow = UIStackView()
  private let textColumn = UIStackView()
  private let cardContentStack = UIStackView()

  /// 三列可点统计栏（关注 / 粉丝 / 帖子）+ 细分隔线。
  private let statsDivider = UIView()
  private let statsContainer = UIStackView()
  private let statButtons: [TiebaMyStatColumnButton] = [
    TiebaMyStatColumnButton(title: "关注"),
    TiebaMyStatColumnButton(title: "粉丝"),
    TiebaMyStatColumnButton(title: "帖子"),
  ]
  private let statSeparators: [UIView] = [UIView(), UIView()]

  /// 登录 CTA（仅未登录显示）。
  private let loginButton = UIButton(type: .system)

  /// 4 列快捷 Bento 舱。
  private let quickGrid = UIStackView()
  private let quickRows = [UIStackView(), UIStackView()]
  private var quickSplit = false
  private var quickTiles: [TiebaMyQuickActionTile] = []

  private var loggedIn = false
  private var nameText = ""
  private var introText = ""
  private var avatarURLText = ""
  private var lastAmbientURL = ""
  private var avatarInitial = ""
  private var statTexts: [String] = []
  private var quickActions: [TiebaMyQuickAction] = []
  private var tint = UIColor.tintColor

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    build()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let ambientHeight = min(heroCard.bounds.height, 118)
    let ambientFrame = CGRect(x: 0, y: 0, width: heroCard.bounds.width, height: ambientHeight)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ambientImageView.frame = ambientFrame
    ambientMaskLayer.frame = ambientFrame
    CATransaction.commit()
  }

  func playEntranceIfNeeded() {
    TiebaEntrance.play(on: heroCard, index: 0)
    for (idx, tile) in quickTiles.enumerated() {
      TiebaEntrance.play(on: tile, index: idx + 1)
    }
  }

  private func build() {
    heroCard.translatesAutoresizingMaskIntoConstraints = false
    heroCard.backgroundColor = .secondarySystemGroupedBackground
    heroCard.layer.cornerRadius = TiebaDesignSystem.Radius.card
    heroCard.layer.cornerCurve = .continuous
    heroCard.clipsToBounds = true

    // 极柔顶缘色温层（24px 低采样图经 GPU 硬件双线性平滑放大 + 轻透明度渐变融入卡面，无离屏高斯模糊）。
    ambientImageView.contentMode = .scaleAspectFill
    ambientImageView.alpha = 0.14
    ambientImageView.isUserInteractionEnabled = false
    ambientMaskLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
    ambientMaskLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
    ambientMaskLayer.locations = [0.0, 0.55, 1.0]
    ambientMaskLayer.colors = [
      UIColor.black.cgColor,
      UIColor.black.withAlphaComponent(0.30).cgColor,
      UIColor.clear.cgColor,
    ]
    ambientImageView.layer.mask = ambientMaskLayer
    heroCard.addSubview(ambientImageView)

    // 72pt 头像环（68pt 头像 + 2pt 呼吸环）。
    avatarRing.translatesAutoresizingMaskIntoConstraints = false
    avatarRing.layer.cornerRadius = 36
    avatarRing.layer.borderWidth = 1
    avatarRing.layer.borderColor = UIColor.separator.withAlphaComponent(0.35).cgColor
    avatarRing.backgroundColor = .secondarySystemGroupedBackground
    avatarRing.isUserInteractionEnabled = false

    avatar.translatesAutoresizingMaskIntoConstraints = false
    avatarPlaceholder.translatesAutoresizingMaskIntoConstraints = false
    avatarPlaceholder.backgroundColor = .secondarySystemFill
    avatarPlaceholder.layer.cornerRadius = 34
    avatarPlaceholder.clipsToBounds = true
    avatarPlaceholderIcon.image = UIImage(
      systemName: "person.crop.circle",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .regular)
    )
    avatarPlaceholderIcon.tintColor = .tertiaryLabel
    avatarPlaceholderIcon.contentMode = .center
    avatarPlaceholderIcon.translatesAutoresizingMaskIntoConstraints = false
    avatarPlaceholder.addSubview(avatarPlaceholderIcon)
    avatarRing.addSubview(avatar)
    avatarRing.addSubview(avatarPlaceholder)

    NSLayoutConstraint.activate([
      avatarRing.widthAnchor.constraint(equalToConstant: 72),
      avatarRing.heightAnchor.constraint(equalToConstant: 72),
      avatar.centerXAnchor.constraint(equalTo: avatarRing.centerXAnchor),
      avatar.centerYAnchor.constraint(equalTo: avatarRing.centerYAnchor),
      avatarPlaceholder.widthAnchor.constraint(equalToConstant: 68),
      avatarPlaceholder.heightAnchor.constraint(equalToConstant: 68),
      avatarPlaceholder.centerXAnchor.constraint(equalTo: avatarRing.centerXAnchor),
      avatarPlaceholder.centerYAnchor.constraint(equalTo: avatarRing.centerYAnchor),
      avatarPlaceholderIcon.centerXAnchor.constraint(equalTo: avatarPlaceholder.centerXAnchor),
      avatarPlaceholderIcon.centerYAnchor.constraint(equalTo: avatarPlaceholder.centerYAnchor),
    ])

    // 文本列。
    nameLabel.numberOfLines = 1
    nameLabel.textColor = .label
    nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    introLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    nameLabel.adjustsFontForContentSizeCategory = true
    introLabel.numberOfLines = 2
    introLabel.textColor = .secondaryLabel
    introLabel.adjustsFontForContentSizeCategory = true
    textColumn.axis = .vertical
    textColumn.alignment = .fill
    textColumn.spacing = TiebaDesignSystem.Space.xs
    textColumn.isUserInteractionEnabled = false
    textColumn.addArrangedSubview(nameLabel)
    textColumn.addArrangedSubview(introLabel)

    // 右侧「主页 >」微胶囊提示。
    profilePill.translatesAutoresizingMaskIntoConstraints = false
    profilePill.backgroundColor = .tertiarySystemFill
    profilePill.layer.cornerRadius = 13
    profilePill.layer.cornerCurve = .continuous
    profilePill.isUserInteractionEnabled = false
    profilePillLabel.textColor = .secondaryLabel
    profilePillLabel.translatesAutoresizingMaskIntoConstraints = false
    profilePillChevron.image = UIImage(
      systemName: "chevron.right",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
    )
    profilePillChevron.tintColor = .tertiaryLabel
    profilePillChevron.contentMode = .scaleAspectFit
    profilePillChevron.translatesAutoresizingMaskIntoConstraints = false
    profilePill.addSubview(profilePillLabel)
    profilePill.addSubview(profilePillChevron)
    // 游客状态下水平栈会把整颗胶囊压到零宽，给隐藏约束让位。
    let pillTrailing = profilePillChevron.trailingAnchor.constraint(equalTo: profilePill.trailingAnchor, constant: -8)
    pillTrailing.priority = UILayoutPriority(999)
    NSLayoutConstraint.activate([
      profilePill.heightAnchor.constraint(equalToConstant: 26),
      profilePillLabel.leadingAnchor.constraint(equalTo: profilePill.leadingAnchor, constant: 9),
      profilePillLabel.centerYAnchor.constraint(equalTo: profilePill.centerYAnchor),
      profilePillChevron.leadingAnchor.constraint(equalTo: profilePillLabel.trailingAnchor, constant: 2),
      profilePillChevron.widthAnchor.constraint(equalToConstant: 10),
      pillTrailing,
      profilePillChevron.centerYAnchor.constraint(equalTo: profilePill.centerYAnchor),
    ])
    profilePill.setContentHuggingPriority(.required, for: .horizontal)
    profilePill.setContentCompressionResistancePriority(.required, for: .horizontal)

    headerRow.axis = .horizontal
    headerRow.alignment = .center
    headerRow.spacing = 14
    headerRow.isUserInteractionEnabled = false
    headerRow.translatesAutoresizingMaskIntoConstraints = false
    headerRow.addArrangedSubview(avatarRing)
    headerRow.addArrangedSubview(textColumn)
    headerRow.addArrangedSubview(profilePill)

    profileTouchControl.translatesAutoresizingMaskIntoConstraints = false
    profileTouchControl.addSubview(headerRow)
    profileTouchControl.addTarget(self, action: #selector(handleProfileTouchDown), for: .touchDown)
    profileTouchControl.addTarget(
      self,
      action: #selector(handleProfileTouchUp),
      for: [.touchUpInside, .touchUpOutside, .touchCancel]
    )
    profileTouchControl.addTarget(self, action: #selector(handleProfileTapped), for: .touchUpInside)
    NSLayoutConstraint.activate([
      headerRow.leadingAnchor.constraint(equalTo: profileTouchControl.leadingAnchor),
      headerRow.trailingAnchor.constraint(equalTo: profileTouchControl.trailingAnchor),
      headerRow.topAnchor.constraint(equalTo: profileTouchControl.topAnchor),
      headerRow.bottomAnchor.constraint(equalTo: profileTouchControl.bottomAnchor),
    ])

    // 统计分隔线 + 三等分可点击统计列。
    statsDivider.translatesAutoresizingMaskIntoConstraints = false
    statsDivider.backgroundColor = UIColor.separator.withAlphaComponent(0.35)
    let dividerHeight = statsDivider.heightAnchor.constraint(equalToConstant: 0.5)
    dividerHeight.priority = UILayoutPriority(999)
    dividerHeight.isActive = true

    statsContainer.axis = .horizontal
    statsContainer.alignment = .center
    statsContainer.distribution = .fill
    statsContainer.spacing = 0
    statsContainer.translatesAutoresizingMaskIntoConstraints = false
    let statHints = ["打开我的关注", "打开我的粉丝", "打开我的帖子"]
    for (idx, button) in statButtons.enumerated() {
      button.accessibilityHint = statHints[idx]
      button.onTap = { [weak self] in self?.onStatTap?(idx) }
      statsContainer.addArrangedSubview(button)
      if idx < statSeparators.count {
        let sep = statSeparators[idx]
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.backgroundColor = UIColor.separator.withAlphaComponent(0.35)
        let separatorHeight = sep.heightAnchor.constraint(equalToConstant: 20)
        separatorHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
          sep.widthAnchor.constraint(equalToConstant: 0.5),
          separatorHeight,
        ])
        statsContainer.addArrangedSubview(sep)
      }
    }
    NSLayoutConstraint.activate([
      statButtons[1].widthAnchor.constraint(equalTo: statButtons[0].widthAnchor),
      statButtons[2].widthAnchor.constraint(equalTo: statButtons[0].widthAnchor),
    ])

    // 登录按钮。
    loginButton.addAction(
      UIAction { _ in
        TiebaSceneHaptics.fire("press")
        TiebaNavigator.shared.navigate(.login)
      },
      for: .touchUpInside
    )
    loginButton.configurationUpdateHandler = { button in
      TiebaLiquidAnimation.press(
        button,
        isPressed: button.isHighlighted,
        animated: TiebaMotionWiring.isPressFeedbackAnimated,
        scale: 0.97
      )
    }
    let loginHeight = loginButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
    loginHeight.priority = UILayoutPriority(999)
    loginHeight.isActive = true

    cardContentStack.axis = .vertical
    cardContentStack.alignment = .fill
    cardContentStack.spacing = 12
    cardContentStack.translatesAutoresizingMaskIntoConstraints = false
    cardContentStack.addArrangedSubview(profileTouchControl)
    cardContentStack.addArrangedSubview(statsDivider)
    cardContentStack.addArrangedSubview(statsContainer)
    cardContentStack.addArrangedSubview(loginButton)
    heroCard.addSubview(cardContentStack)

    NSLayoutConstraint.activate([
      cardContentStack.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor, constant: TiebaDesignSystem.Space.m),
      cardContentStack.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: -TiebaDesignSystem.Space.m),
      cardContentStack.topAnchor.constraint(equalTo: heroCard.topAnchor, constant: TiebaDesignSystem.Space.m),
      cardContentStack.bottomAnchor.constraint(equalTo: heroCard.bottomAnchor, constant: -14),
    ])

    // 快捷操作平时一排等分，字号大到标题放不下时分成两排。
    quickGrid.axis = .vertical
    quickGrid.alignment = .fill
    quickGrid.spacing = TiebaDesignSystem.Space.s
    for row in quickRows {
      row.axis = .horizontal
      row.alignment = .fill
      row.distribution = .fillEqually
      row.spacing = TiebaDesignSystem.Space.s
      quickGrid.addArrangedSubview(row)
    }
    quickGrid.translatesAutoresizingMaskIntoConstraints = false

    outerStack.axis = .vertical
    outerStack.alignment = .fill
    outerStack.spacing = 12
    outerStack.translatesAutoresizingMaskIntoConstraints = false
    outerStack.addArrangedSubview(heroCard)
    outerStack.addArrangedSubview(quickGrid)
    addSubview(outerStack)

    NSLayoutConstraint.activate([
      outerStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: TiebaDesignSystem.Space.m),
      outerStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -TiebaDesignSystem.Space.m),
      outerStack.topAnchor.constraint(equalTo: topAnchor, constant: TiebaDesignSystem.Space.s),
      outerStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -TiebaDesignSystem.Space.s),
    ])
  }

  func fittingHeight(forWidth width: CGFloat) -> CGFloat {
    updateQuickSplit(forWidth: width)
    let size = systemLayoutSizeFitting(
      CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    )
    return max(ceil(size.height), 1)
  }

  func applyDynamicType() {
    apply(animateStats: false)
  }

  func configure(
    loggedIn: Bool,
    name: String,
    intro: String,
    avatarURL: String,
    initial: String,
    stats: [String],
    quickActions: [TiebaMyQuickAction],
    tint: UIColor,
    animateStats: Bool
  ) {
    self.loggedIn = loggedIn
    self.nameText = name
    self.introText = intro
    self.avatarURLText = avatarURL
    self.avatarInitial = initial
    self.statTexts = stats
    self.quickActions = quickActions
    self.tint = tint
    apply(animateStats: animateStats)
  }

  private func apply(animateStats: Bool) {
    nameLabel.font = TiebaSimpleText.uiFont(style: .title2, weight: .semibold)
    introLabel.font = TiebaSimpleText.uiFont(style: .footnote)
    // 改完界面字号回到本页只会走这里。快捷入口按新字号决定分不分排，格子里的字要一起换。
    for button in statButtons { button.applyFonts() }
    for tile in quickTiles { tile.applyDynamicType() }
    // 「主页」胶囊固定 26 高，字号封顶才不会冒出来。
    let pillSize = min(TiebaSimpleText.font(size: 12, weight: .medium).pointSize, 20)
    profilePillLabel.font = .systemFont(ofSize: pillSize, weight: .medium)
    nameLabel.text = nameText
    introLabel.text = introText
    introLabel.isHidden = introText.isEmpty

    avatar.isHidden = !loggedIn
    avatarPlaceholder.isHidden = loggedIn
    profilePill.isHidden = !loggedIn
    profilePillLabel.text = statTexts.isEmpty ? "账号" : "主页"
    profileTouchControl.isEnabled = loggedIn

    if loggedIn {
      avatar.configure(url: avatarURLText, initial: avatarInitial)
      updateAmbientBackdrop(urlString: avatarURLText)
    } else {
      cancelRequest(for: ambientImageView)
      ambientImageView.image = nil
      ambientImageView.isHidden = true
      lastAmbientURL = ""
    }

    let showStats = loggedIn && statTexts.count >= 3
    statsDivider.isHidden = !showStats
    statsContainer.isHidden = !showStats
    if showStats {
      for idx in 0..<3 {
        statButtons[idx].setValue(statTexts[idx], animated: animateStats)
      }
    }

    loginButton.isHidden = loggedIn
    var config = loginButton.configuration ?? UIButton.Configuration.filled()
    config.title = "立即登录"
    config.image = UIImage(systemName: "person.crop.circle.badge.checkmark")
    config.imagePadding = 6
    config.cornerStyle = .capsule
    config.baseForegroundColor = .white
    config.baseBackgroundColor = tint
    config.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20)
    loginButton.configuration = config

    syncQuickTiles()
    applyAccessibility()
    setNeedsLayout()
  }

  private func updateAmbientBackdrop(urlString: String) {
    let disableBlur = UIAccessibility.isReduceTransparencyEnabled
    guard !disableBlur, !urlString.isEmpty, let url = URL(string: urlString) else {
      cancelRequest(for: ambientImageView)
      ambientImageView.image = nil
      lastAmbientURL = ""
      ambientImageView.isHidden = true
      return
    }
    ambientImageView.isHidden = false
    guard urlString != lastAmbientURL else { return }
    lastAmbientURL = urlString
    loadImage(
      with: TiebaNuke.secureURL(url),
      options: TiebaNuke.options(maxPixel: 24),
      into: ambientImageView
    )
  }

  private func syncQuickTiles() {
    while quickTiles.count > quickActions.count {
      quickTiles.removeLast().removeFromSuperview()
    }
    while quickTiles.count < quickActions.count {
      let tile = TiebaMyQuickActionTile()
      tile.onTap = { [weak self] id in self?.onQuickActionTap?(id) }
      quickTiles.append(tile)
    }
    arrangeQuickTiles()
    let showsDetails = quickActions.contains { $0.subtitle != nil }
    for (tile, action) in zip(quickTiles, quickActions) {
      tile.configure(action, showsDetails: showsDetails)
    }
  }

  private func updateQuickSplit(forWidth width: CGFloat) {
    let count = CGFloat(max(quickActions.count, 1))
    let spacing = TiebaDesignSystem.Space.s
    let column = (width - 2 * TiebaDesignSystem.Space.m - (count - 1) * spacing) / count
    let title = quickActions.map {
      TiebaSimpleText.singleLineWidth($0.title, font: TiebaMyQuickActionTile.titleFont)
    }.max() ?? 0
    let split = title * TiebaMyQuickActionTile.titleMinimumScale > column - 2 * TiebaMyQuickActionTile.titleInset
    guard split != quickSplit else { return }
    quickSplit = split
    arrangeQuickTiles()
  }

  private func arrangeQuickTiles() {
    let firstRow = quickSplit ? (quickTiles.count + 1) / 2 : quickTiles.count
    for (index, tile) in quickTiles.enumerated() {
      let row = quickRows[index < firstRow ? 0 : 1]
      if tile.superview !== row { row.addArrangedSubview(tile) }
    }
    quickRows[1].isHidden = firstRow == quickTiles.count
  }

  private func applyAccessibility() {
    profileTouchControl.isAccessibilityElement = loggedIn
    profileTouchControl.accessibilityTraits = .button
    profileTouchControl.accessibilityLabel = introText.isEmpty ? nameText : "\(nameText)，\(introText)"
    profileTouchControl.accessibilityHint = loggedIn ? (statTexts.isEmpty ? "打开账号管理" : "打开个人主页") : nil
  }

  @objc private func handleProfileTouchDown() {
    TiebaLiquidAnimation.press(
      heroCard,
      isPressed: true,
      animated: TiebaMotionWiring.isPressFeedbackAnimated,
      scale: 0.985
    )
  }

  @objc private func handleProfileTouchUp() {
    TiebaLiquidAnimation.press(
      heroCard,
      isPressed: false,
      animated: TiebaMotionWiring.isPressFeedbackAnimated,
      scale: 0.985
    )
  }

  @objc private func handleProfileTapped() {
    onProfileTap?()
  }
}
