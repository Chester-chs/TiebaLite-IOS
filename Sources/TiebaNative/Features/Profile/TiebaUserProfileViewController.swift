// 用户主页（旧实现）：资料卡 + 分段（贴子/回复/关注的吧）+
// 信息流卡片行 / 吧行；关注、拉黑、UID 复制、主页分享、粉丝关注列表全原生。
//
// 数据 TiebaProfileAPI；行渲染 TiebaKindListContentView（feed 行复用
// TiebaFeedRowView/TiebaRowMetrics，吧行走 TiebaSimpleRows 的 user 变体），
// 资料卡 = TiebaUserProfileHeaderView（滚动头，挂 headerSpec 的 userProfile）。
import UIKit

final class TiebaUserProfileViewController: UIViewController, TiebaNativeScreen {
  var screenTitle: String? { detail?.displayName }
  var screenRightBarItems: [UIBarButtonItem]? { (shareBarItem() ?? []) + forumCardBarItem() }

  let uid: String
  let list = TiebaKindListContentView()
  let stateView = UIContentUnavailableView(configuration: .loading())
  /// 首屏资料骨架（旧实现同款：row 变体、8 行）
  let skeletonView = TiebaSkeletonList(variant: .row, count: 8)

  var detail: TiebaProfileDetail?
  var isFollowing = false
  var isBlocked = false
  var isOwn = false
  var activeTab: String
  enum ProfileRowItem {
    case post(TiebaTypedFeedItem)
    case forum(TiebaProfileForum)
  }
  var rows: [TiebaTypedKindRow] = []
  var page = 1
  var hasMore = false
  var isLoading = false
  var isLoadingMore = false
  var isUserRefresh = false
  var loadSeq = 0
  /// 没有帖子可显示时，占位行说的是哪一种。
  enum ListPhase { case loading, loaded, failed }
  var listPhase = ListPhase.loading
  /// 本页的关注状态、是不是本人、看得到哪些内容，都是按这个账号取的。
  private var accountUid = TiebaSession.activeUid
  /// 换一次账号加一：换走又换回来，之前在途的请求也不再算数。
  private(set) var accountEpoch = 0
  /// 刚换过账号，还不知道新账号关注没关注：先不给「关注」按钮，免得点反。
  var awaitsAccountState = false
  private var sessionObservation: TiebaPreferenceObservation?
  var isSubmittingFollow = false
  /// 点关注、关注有结果各加一：之前发出的资料请求，带回来的关注状态不算数。
  var followRevision = 0
  /// 行页发布（页键守卫 + 整页后台测量都收敛在 driver）。
  lazy var driver = TiebaRowPageDriver(list: list, keyPrefix: "user-\(uid)")
  var expandedKeys: Set<String> = []
  let likeSubmitter = TiebaThreadLikeSubmitter(knowsLikes: false)
  /// 排版偏好的观察句柄（持有即订阅、释放即注销）与上次发布时的签名。
  private var preferenceObservation: TiebaPreferenceObservation?
  var lastRowSignature = ""
  /// 排版变了整页重发时，落地后要滚回去的那一行（见 publish）。
  var readingRow: Int?
  /// 头像补齐后的合并重推任务（见 scheduleAvatarRepublish）。
  var avatarRepublishWork: DispatchWorkItem?
  /// F-F：带吧上下文的入口（收到的赞等）进来时可选项展示该用户「在本吧等级」。
  var forumContext: TiebaForumLevelContext?
  var forumCard: TiebaUserCardAPI.ForumUserCard?
  var forumCardRequested = false

  /// 行源数据（与 rows 严格同序）。
  var rowItems: [ProfileRowItem] = []

  /// 屏上每一行是什么。首行可能是吧名片、空列表有占位行，下标和 rows 对不上；
  /// 切 tab 后新页要先测量，这段时间点到的也仍是旧页。所以点击和菜单只按它取。
  enum DisplayedRow {
    case forumCard
    case placeholder
    case content(ProfileRowItem)
  }
  var displayedRows: [DisplayedRow] = []

  static let tabs: [(label: String, value: String)] = [
    ("贴子", "threads"), ("回复", "replies"), ("关注的吧", "forums"),
  ]

  /// 页面级栅格：内容列只保留**一层** 16pt 内缩（列表 horizontalInset 归零，
  /// 16pt 由行内 paddingH 统一产出，页头/骨架沿同一栅格，不再叠成 20/22pt）。
  enum Metrics {
    /// 资料卡上方留白 = 8 + 4 = 12（Space 令牌组合，与旧版视觉同值）。
    static let headerTopGap: CGFloat = TiebaDesignSystem.Space.s + TiebaDesignSystem.Space.xs
    /// 内容列左右内缩：全页唯一一层。
    static let contentInsetH: CGFloat = TiebaDesignSystem.Space.m
  }

  init(uid: String, tab: String) {
    self.uid = uid
    self.activeTab = ["threads", "replies", "forums"].contains(tab) ? tab : "threads"
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaChromeTheme.current.background
    applyPalette()
    forumContext = TiebaUserCardBridge.consumeProfileContext(matching: uid)
    list.onListEvent = { [weak self] event in self?.handleEvent(event) }
    likeSubmitter.onAccountChange = { [weak self] in self?.clearLikes() }
    likeSubmitter.onLikeChange = { [weak self] threadId, liked in
      self?.applyLike(threadId: threadId, liked: liked)
    }
    likeSubmitter.onLikeUnknown = { [weak self] threadId in
      self?.applyLike(threadId: threadId, liked: false)
    }
    list.isHidden = true
    stateView.isHidden = true
    skeletonView.isHidden = true
    registerBlockedState()
    for subview in [list, stateView, skeletonView] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    NSLayoutConstraint.activate([
      list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      list.topAnchor.constraint(equalTo: view.topAnchor),
      list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.topAnchor.constraint(equalTo: view.topAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      skeletonView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      skeletonView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      skeletonView.topAnchor.constraint(equalTo: view.topAnchor),
      skeletonView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    preferenceObservation = TiebaPreferenceChange.observe(
      keys: TiebaTypedFeedRowOptions.layoutPreferenceKeys
    ) { [weak self] in
      guard let self else { return }
      syncHeader()
      republishIfPreferencesChanged()
    }
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.reloadIfAccountChanged() }
    }
    sessionObservation = TiebaPreferenceObservation(observer: token)
    reload()
  }

  /// 登录、换号、登出后整页按新账号重取。回复、关注的吧可能只有上一个账号看得到，不能留着。
  /// 登录会连发几条会话通知，账号没变就不动。
  private func reloadIfAccountChanged() {
    let current = TiebaSession.activeUid
    guard current != accountUid else { return }
    accountUid = current
    accountEpoch += 1
    isSubmittingFollow = false
    isFollowing = false
    awaitsAccountState = true
    isOwn = uid == current
    // 别人的主页没有回复这一栏。
    if !isOwn, activeTab == "replies" { activeTab = "threads" }
    syncHeader()
    clearRows()
    // 在途的加载是上一个账号的，不等它，它自己会退出。
    isLoading = false
    isLoadingMore = false
    isUserRefresh = false
    list.endRefreshing()
    reload()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    applyInsets()
    // 行宽契约 = 列表宽 − 2×horizontalInset（列表内缩恒 0，宽度直接用 list 宽）。
    driver.updateWidth(list.bounds.width - list.horizontalInset * 2)
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyInsets()
  }

  // MARK: - 状态

  enum State {
    case loading
    case error(String)
  }

  func showState(_ state: State) {
    switch state {
    case .loading:
      // 首次加载且无资料：骨架（原 loadingProfile && !user 分支）
      stateView.configuration = UIContentUnavailableConfiguration.loading()
      stateView.isHidden = true
      skeletonView.isHidden = false
    case .error(let message):
      stateView.showError(message) { [weak self] in self?.reload() }
      skeletonView.isHidden = true
    }
    list.isHidden = true
  }

  /// 拉黑本页用户后网络层会把作者内容过滤掉：本地屏蔽表里有它即提示（不猜服务端）。
  func registerBlockedState() {
    isBlocked = TiebaBlockStore.users().contains { $0.uid == uid }
  }

}
