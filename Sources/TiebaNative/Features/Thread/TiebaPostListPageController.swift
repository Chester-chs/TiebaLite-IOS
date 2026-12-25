// 帖子详情 / 楼中楼两页的共享骨架（TiebaThreadViewController / TiebaSubpostsViewController）：
// 列表（TiebaKindListContentView）+ 首屏骨架 + 状态块 + toast 药丸的装配与约束、
// 生命周期、代际校验下的分页状态、媒体可见性上报、图片查看器入口、登录门卫。
// 数据源（接口 / 行模型 / 行事件）由子类实现——本类不碰任何接口。
//
// ⚠️ 顶栏双击回顶**不在这里**：由 UI/Chrome/TiebaNavDoubleTapToTop.swift 统一安装到
// 每根入窗导航栏（单击武装 + 400ms 判窗，绕开 iOS 27 上 numberOfTapsRequired=2
// "单击即触发"的实证缺陷）。这里原先另挂了一只 numberOfTapsRequired=2，同一根栏上
// 两个识别器互不排斥 → 一次双击触发两次回顶（且踩中上面那个缺陷）。已整层删除。
import UIKit

class TiebaPostListPageController: UIViewController {
  private var contentSizeRegistration: UITraitChangeRegistration?
  private var sessionObservation: TiebaPreferenceObservation?

  override func viewDidLoad() {
    super.viewDidLoad()
    TiebaThreadLedger.shared.register(self)
    let sessionToken = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        // 被别的页面盖住时先不动，再次出现时会自己对一遍。盖着时换走又换回来，那时只比账号
        // 看不出变过，所以先记下。
        guard self.isOnScreen else {
          if TiebaSession.activeUid != self.accountUid { self.missedAccountChange = true }
          return
        }
        self.reloadIfAccountChanged()
      }
    }
    sessionObservation = TiebaPreferenceObservation(observer: sessionToken)
    // iOS Settings 里改字号的实时回归：只重排当前行模型/量高，不重建数据源。
    contentSizeRegistration = registerForTraitChanges([
      UITraitPreferredContentSizeCategory.self,
    ]) { (self: TiebaPostListPageController, _: UITraitCollection) in
      TiebaTypography.invalidateForSystemContentSizeCategoryChange()
      self.publishedLayout = LayoutPreferences()
      self.discardReuseMemoForAppearance()
      self.publish(fresh: true)
    }
  }

  // MARK: - 共享子视图

  let list = TiebaKindListContentView()
  let stateView = UIContentUnavailableView(configuration: .loading())
  let pill = TiebaPhotoBrowserPillView()
  /// 首屏骨架（形状/数量各页不同；首次访问时按子类覆写值创建）。
  private(set) lazy var skeletonView = TiebaSkeletonList(variant: skeletonVariant, count: skeletonCount)

  // MARK: - 共享状态

  /// 发布给列表的行数据（应用 hideBlockedContent 过滤后，与行下标一一对应）。
  var rowPosts: [TiebaThreadPost] = []
  /// 行页驱动：**页键、宽度闸门、发布序号、回主双守卫都归它**。
  /// 子类只负责「造模型 + 整页测量」（帖子行模型带页级上下文，字典还原不出来）。
  ///
  /// 懒建：前缀依赖子类自己的 id（thread-<tid> / subposts-<tid>-<pid>），
  /// 那些属性在 viewDidLoad 之后才确定；driver 自己再追加实例域与发布序号。
  private var _driver: TiebaRowPageDriver?
  var driver: TiebaRowPageDriver {
    if let driver = _driver { return driver }
    let driver = TiebaRowPageDriver(list: list, keyPrefix: driverKeyPrefix)
    _driver = driver
    return driver
  }
  /// 页键命名空间前缀（子类覆写）。
  var driverKeyPrefix: String { "post" }
  /// 当前页键。**只读镜像**：唯一写者是 driver（见 publishPrepared）。
  var pageKey: String { _driver?.pageKey ?? "" }
  var currentPage = 1
  var hasMore = false
  var isLoading = false
  var isLoadingMore = false
  var isUserRefresh = false
  var inFlight: Set<String> = []
  var mediaVisibleKeys: Set<String> = []
  var visibleRange: (start: Int, end: Int)?
  /// 替换式加载（reload / jump）自增的代际号；在途 loadMore 回来时代际不符即丢。
  /// 否则「只看楼主 / 倒序」替换 posts 后，旧排序页仍以 replacing:false 追加并覆盖 currentPage。
  var loadGeneration = 0
  /// 屏上内容属于哪个账号。换号后整份作废重取，见 reloadIfAccountChanged。
  private(set) var accountUid = TiebaSession.activeUid
  /// 每换一次账号加一。投票、点踩和整页测量开始前记下它，结果回来对不上就不用。
  private(set) var accountEpoch = 0
  /// 被别的页面盖住期间换过账号，哪怕后来又换了回来。
  private var missedAccountChange = false
  /// 本机改过赞 / 踩 / 投票的楼层 → 改动序号（见 markEdited / keepsLocalState）。
  private var editedRows: [String: Int] = [:]
  var editRevision: Int { TiebaThreadLedger.shared.revision }
  /// 页模型复用只比内容与宽度。字号、作者栏和图片排布变化时，还需要整页重测。
  private struct LayoutPreferences: Equatable {
    let textGeneration = TiebaTypography.textGeneration
    let titleGeneration = TiebaTypography.titleGeneration
    let imagesGrid = TiebaPreferenceSnapshot.bool("imageGridLayout", default: false)
    let showLevelBadge = TiebaPreferenceSnapshot.bool("showLevelBadge", default: true)
    let showLevelTitle = TiebaPreferenceSnapshot.bool("showLevelTitle", default: false)
    let showBothUsername = TiebaPreferenceSnapshot.bool("showBothUsername", default: false)
    let showIpLocation = TiebaPreferenceSnapshot.bool("showIpLocation", default: true)
    let timestampStyle = TiebaPreferenceSnapshot.string("timestampStyle") ?? "relative"
  }

  private var publishedLayout: LayoutPreferences?

  // MARK: - 子类差异（覆写）

  var skeletonVariant: TiebaSkeletonVariant { .post }
  var skeletonCount: Int { 8 }
  /// 药丸停靠位（帖子页要让开底部浮动胶囊）。
  var pillBottomInset: CGFloat { 24 }
  /// 触底阈值（楼中楼页 0.5）。
  var reachEndThreshold: CGFloat { 0.3 }
  /// 空态副标题（两页文案不同）。
  var emptySecondaryText: String { "" }

  /// 布局偏好变化后、重推之前，子类在这里丢掉上一轮模型的复用备忘。
  /// 复用判据比的是内容指纹与宽度，看不见几何 —— 不清掉，新几何会被旧模型顶回去。
  func discardReuseMemoForAppearance() {}

  // MARK: - 生命周期

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // 盖着别的页面时换了账号；「清除全部数据」也不发会话通知，只能在这里发现。
    reloadIfAccountChanged()
    let layout = LayoutPreferences()
    if let previous = publishedLayout, previous != layout {
      discardReuseMemoForAppearance()
      publish(fresh: true)
    }
    publishedLayout = layout
    // 偏好/主题可能在本屏离开期间被改（设置页）：每次出现现读。
    refreshPreferences()
    applyPalette()
    applyInsets()
    // inset 已按新偏好缩了，浮动栏/胶囊的显隐也必须跟着——它此前只在 showState/showList
    // 两个数据落地路径里同步过，从设置页返回时胶囊会压住末行（反向则留一条死带）。
    applyChromeVisibility()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    TiebaThreadMediaCoordinator.shared.pageDidAppear(
      self, keys: mediaVisibleKeys.isEmpty ? nil : mediaVisibleKeys)
    if let host = parent as? TiebaRouteHostViewController { host.syncNativeScreenChrome() }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    TiebaThreadMediaCoordinator.shared.pageWillDisappear(self)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    applyInsets()
    // 行宽契约 = 列表宽 − 2×horizontalInset（内缩含内容列居中留白）。
    let width = TiebaLayout.quantize(list.bounds.width - list.horizontalInset * 2)
    // 宽度变化（旋转/分屏）必须按新宽度重测重推：行高按精确宽度键控，旧宽度的度量
    // 会被宽度闸门拒绝（新宽度下只有可见窗口能当场同步补测，其余行等本轮重推落地）。
    // 宽度闸门与"宽度未就位就暂存"都归 driver：这里只把量化宽度交给它。
    driver.updateWidth(width)
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyInsets()
  }

  // MARK: - 装配（子类在 viewDidLoad 里调用）

  /// 共享子视图 + 约束（list/state/skeleton 全出血；pill 居中停靠）。
  func installSharedSubviews() {
    list.isHidden = true
    stateView.isHidden = true
    skeletonView.isHidden = true
    for subview in [list, stateView, skeletonView, pill] as [UIView] {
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
      pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      // 旧实现 Toast 的 pill 停在 bottom = insets.bottom + pillBottomInset：帖子页必须
      // 让开浮动胶囊（safeAreaBottom − 56），否则提示条会压在底栏上叠成一大块。
      pill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -pillBottomInset),
      pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.82),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
    ])
  }

  /// 列表事件/入场动画等两页同款的装配（子类可再补 onScroll 等）。
  func configureSharedList() {
    list.onListEvent = { [weak self] event in self?.handleListEvent(event) }
    list.onPostEvent = { [weak self] index, event in self?.handlePostEvent(index, event) }
    list.entranceAnimationEnabled = TiebaPreferenceSnapshot.bool("entranceAnimation", default: true)
    // 卡间距已包含在行高内，分组底覆盖列表、回弹区与 iPad 两侧留白。
    list.usesGroupedBackground = true
    list.separatorHeight = 0
    list.reachEndThreshold = reachEndThreshold
    // 缺页自愈的接线归 driver（它在 init 里装 onPageDataMissing，并用同一页键重推）。
    // 这里**不要**再装一次：后装的会顶掉 driver 那份，重推就退回"手动 publish"。
  }

  /// 同页键重推（缺页自愈出口）现在归 driver：`republishCurrentPage()` 会用它上次
  /// 存下的 prepare/land 以同页键重跑一遍。页面侧不再自己兜第二道节流 ——
  /// 列表侧的 notifyPageDataMissing 已经按同一套自适应节流（0.5s 起步、离屏取最大间隔）。

  /// 列表自带 refreshControl 且 contentInsetAdjustmentBehavior = .never：顶部内白自补。
  /// 底部内缩各页不同，由子类在 applyInsets() 里补。
  func applyBaseInsets() {
    list.contentInsetTop = view.safeAreaInsets.top
    skeletonView.contentInsets = UIEdgeInsets(
      top: view.safeAreaInsets.top,
      left: 0,
      bottom: 24,
      right: 0
    )
  }

  /// 帖内不跟随信息流的卡片/扁平切换。
  func applyPalette() {
    skeletonView.isDark = TiebaChromeTheme.current.dark
    view.backgroundColor = .systemGroupedBackground
    var palette = TiebaSimpleRowPalette.default
    let tint = TiebaChromeTheme.current.tint
    palette.base.primary = tint
    palette.base.chip = tint.withAlphaComponent(0.12)
    palette.base.onChip = tint
    list.palette = palette
  }

  // MARK: - 列表事件（两页同款）

  func handleListEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .reachEnd, .footerTap:
      loadMore()
    case .refreshRequested:
      isUserRefresh = true
      reload()
    case .visibleRangeChange(let start, let end, _):
      visibleRange = (start, end)
      refreshMediaVisibility()
    default:
      break
    }
  }

  /// 离屏音视频暂停（原 mediaBusStore 的 viewability 路径；两页行模型同构）。
  func refreshMediaVisibility() {
    var keys: Set<String> = []
    let range = visibleRange ?? (0, max(rowPosts.count - 1, 0))
    let indices = rowPosts.indices.filter { $0 >= range.start && $0 <= range.end }
    for model in indices.compactMap({ TiebaPostRowMetrics.shared.row(pageKey: pageKey, index: $0) }) {
      if let video = model.video, !video.src.isEmpty { keys.insert("v:\(video.src)") }
      if let audio = model.audio, !audio.src.isEmpty { keys.insert("a:\(audio.src)") }
    }
    guard keys != mediaVisibleKeys else { return }
    mediaVisibleKeys = keys
    TiebaThreadMediaCoordinator.shared.setVisibleKeys(keys, from: self)
  }

  // MARK: - 账号归属

  /// 换了账号：列表、赞、收藏、投票都是上一个账号的，整份清掉，按现在的账号从头取。
  /// 登录会连发几次会话通知，资料回填也发同一条，uid 没变就不动。
  func reloadIfAccountChanged() {
    let uid = TiebaSession.activeUid
    guard uid != accountUid || missedAccountChange else { return }
    missedAccountChange = false
    accountUid = uid
    accountEpoch += 1
    // 在途的请求到此全部作废，由下面这次重取接手。
    loadGeneration += 1
    isLoading = false
    isLoadingMore = false
    isUserRefresh = false
    inFlight = []
    editedRows = [:]
    rowPosts = []
    visibleRange = nil
    mediaVisibleKeys = []
    TiebaThreadMediaCoordinator.shared.setVisibleKeys([], from: self)
    pill.hide()
    clearContent()
    // 旧行要真的从列表里拿掉：只要还有行，showList 就会立刻把它们露出来。
    list.setPage(pageKey: "\(pageKey)-cleared")
    reload()
  }

  /// 请求回来后先问一声：换了账号（这里会顺手清空重取），或者已经被更新的一次加载接管，
  /// 这份结果都不能用，收尾也不归它。
  func isCurrent(_ generation: Int) -> Bool {
    reloadIfAccountChanged()
    return generation == loadGeneration
  }

  // MARK: - 点赞账本（见 TiebaThreadLedger）

  func ledgerKey(_ item: TiebaThreadLedger.Item) -> TiebaThreadLedger.Key {
    TiebaThreadLedger.Key(uid: accountUid, threadId: ledgerThreadId, item: item)
  }

  /// 点赞 / 取消。objType：3 = 整帖（postId 是首楼 id，没把握就传空串），1 = 楼层，2 = 楼中楼的回复。
  func submitLike(
    _ liked: Bool, item: TiebaThreadLedger.Item, postId: String, objType: Int, total: Double? = nil
  ) {
    let key = ledgerKey(item)
    let owner = TiebaInteractionAccount.current
    TiebaThreadLedger.shared.set(
      liked,
      for: key, total: total,
      send: { liked in
        guard item != .threadLike else {
          try await TiebaThreadLedger.shared.sendThreadLike(liked, for: key, knownFirstPostId: postId)
          return
        }
        try await TiebaThreadActionAPI.setAgree(
          threadId: key.threadId, postId: postId, agree: liked, objType: objType, owner: owner)
      },
      finish: { [weak self] liked, failure in
        if let failure {
          self?.announce(success: false, text: TiebaThreadLedger.likeFailureText(failure))
          return
        }
        self?.announce(success: true, text: liked ? "点赞成功" : "已取消点赞")
      }
    )
  }

  /// 操作结果：触感加提示。结果回来时用户已经离开这一页就不出声，不然会打断别的页面。
  func announce(success: Bool, text: String) {
    guard isOnScreen else { return }
    TiebaSceneHaptics.fire(success ? "action-success" : "action-fail")
    showNotice(success: success, text: text)
  }

  // MARK: - 门卫 / 工具

  /// 还在屏幕上：没关掉，也没被推进来的页面盖住。
  var isOnScreen: Bool { viewIfLoaded?.tiebaIsOnScreen == true }

  var isLoggedIn: Bool { !TiebaBackgroundSnapshot.shared.bduss.isEmpty }

  func requireLogin() -> Bool {
    // 屏上的赞和收藏还是上一个账号的，点一下就成了替现在这个账号取消：先换内容，这一下不算。
    guard accountUid == TiebaSession.activeUid else {
      reloadIfAccountChanged()
      return false
    }
    guard isLoggedIn else {
      pill.showResult(success: false, text: "请先登录")
      TiebaNavigator.shared.navigate(.login)
      return false
    }
    return true
  }

  func runOnce(_ key: String) -> Bool {
    guard !inFlight.contains(key) else { return false }
    inFlight.insert(key)
    return true
  }

  func finishOnce(_ key: String) {
    inFlight.remove(key)
  }

  // MARK: - 本机改动与在途数据

  /// 记下「这一层刚在本机改过」。请求和整页测量都是先取数据、过一会儿才落地，
  /// 靠这个序号认出期间改过的楼层，不让旧样子盖回来。
  func markEdited(_ postId: String) {
    editedRows[postId] = TiebaThreadLedger.shared.advance()
  }

  func isEdited(_ postId: String, since revision: Int) -> Bool {
    (editedRows[postId] ?? 0) > revision
  }

  /// 服务端数据落地时这一层要不要保留本机状态：请求发出后改过，或者写操作还没有结果。
  /// 在途的赞不在这里判断，见 TiebaThreadLedger。
  func keepsLocalState(_ postId: String, since revision: Int) -> Bool {
    isEdited(postId, since: revision)
      || inFlight.contains("disagree:\(postId)") || inFlight.contains("poll:\(postId)")
  }

  /// 去掉已有的和重复的楼层。列表用楼层内容作标识，同一页出现两条一样的会直接崩溃。
  static func uniquePosts(
    _ incoming: [TiebaThreadPost],
    excluding known: Set<String>
  ) -> [TiebaThreadPost] {
    var seen = known
    return incoming.filter { seen.insert($0.id).inserted }
  }

  var presenterViewController: UIViewController { parent ?? self }

  /// 查看器顶栏标题：回复文字前 30 字（与旧实现同规则）。
  static func floorSummary(_ post: TiebaThreadPost) -> String {
    let text = post.plainText
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return text.count > 30 ? "\(text.prefix(30))…" : text
  }

  /// 图片查看器（行模型图片值类型直构；transition 起点 = 触发图 rect）。
  func presentImageBrowser(post: TiebaThreadPost, index: Int, rect: CGRect, contextTitle: String) {
    guard let rowIndex = rowPosts.firstIndex(where: { $0.id == post.id }),
          let model = TiebaPostRowMetrics.shared.row(pageKey: pageKey, index: rowIndex)
    else { return }
    let items = model.images.compactMap {
      TiebaPhotoItem(image: $0, preferences: model.preferences)
    }
    guard !items.isEmpty else { return }
    // 页号 == 行内图片下标（仅 url 非法的条目被丢弃）；退出时按当前页现算矩形
    // （行不可见/滑出视口 → nil，框架 Fade 收尾）。
    let sourceProvider: TiebaPhotoBrowser.SourceFrameProvider = { [weak self] pageIndex in
      self?.list.postImageWindowRect(rowIndex: rowIndex, imageIndex: pageIndex)
    }
    TiebaPhotoBrowser.present(
      items: items,
      initialIndex: index,
      transition: TiebaPhotoTransition(frame: rect, contextTitle: contextTitle),
      sourceFrameProvider: sourceProvider
    )
  }

  // MARK: - 状态视图

  enum State {
    case loading
    case empty
    /// 有回复，但全被「隐藏屏蔽内容」挡掉了。
    case blocked(canLoadMore: Bool)
    case error(String)
  }

  func showState(_ state: State) {
    var showsLoadingSkeleton = false
    switch state {
    case .loading:
      // 首次加载且无行：骨架（原 loading && rows.length === 0 分支）
      showsLoadingSkeleton = true
      stateView.configuration = UIContentUnavailableConfiguration.loading()
    case .empty:
      var config = UIContentUnavailableConfiguration.empty()
      config.image = UIImage(systemName: "bubble.left")
      config.text = "暂无回复"
      config.secondaryText = emptySecondaryText
      stateView.configuration = config
    case .blocked(let canLoadMore):
      var config = UIContentUnavailableConfiguration.empty()
      config.image = UIImage(systemName: "bubble.left.and.bubble.right")
      config.text = canLoadMore ? "前面的回复都没能显示" : "回复都被屏蔽了"
      config.secondaryText = canLoadMore ? "后面还有，可以接着加载" : "关闭「隐藏屏蔽内容」后可以看到"
      var button = UIButton.Configuration.borderedProminent()
      button.title = canLoadMore ? "继续加载" : "刷新"
      config.button = button
      config.buttonProperties.primaryAction = UIAction { [weak self] _ in
        TiebaSceneHaptics.fire("press")
        if canLoadMore { self?.continueBlockedPage() } else { self?.reload() }
      }
      stateView.configuration = config
    case .error(let message):
      var config = UIContentUnavailableConfiguration.empty()
      config.image = UIImage(systemName: "exclamationmark.triangle")
      config.text = "加载失败"
      config.secondaryText = message
      var button = UIButton.Configuration.borderedProminent()
      button.title = "重试"
      config.button = button
      config.buttonProperties.primaryAction = UIAction { [weak self] _ in
        TiebaSceneHaptics.fire("press")
        self?.reload()
      }
      stateView.configuration = config
    }
    stateView.isHidden = showsLoadingSkeleton
    skeletonView.isHidden = !showsLoadingSkeleton
    list.isHidden = true
    applyChromeVisibility()
  }

  func showList() {
    // 行还没测量落地时不让位：整页测量在后台跑，数据到手 ≠ 行能画；提前让位就是
    // 页头/页脚先画出来、正文一片空白（用户报的"楼中楼只显示没有更多了、等一会
    // 才出内容"）。
    list.revealWhenReady { [weak self] in
      self?.stateView.isHidden = true
      self?.skeletonView.isHidden = true
      self?.list.isHidden = false
      self?.applyChromeVisibility()
    }
  }

  // MARK: - 子类实现（本类不做数据访问）

  /// 账本里这一页属于哪个帖子。
  var ledgerThreadId: String { "" }
  /// 账本里的赞或收藏变了：本页点的、另一页点的、没提交成功退回的都走这里。
  func showLedgerValue(_ value: Bool, for item: TiebaThreadLedger.Item) {}
  /// 换号后清掉本页的数据，不用管列表里的行和重取（见 reloadIfAccountChanged）。
  func clearContent() {}
  /// 提示显示在哪里：默认是本页自己的胶囊，帖子页用全局的。
  func showNotice(success: Bool, text: String) {
    pill.showResult(success: success, text: text)
  }
  /// 每次出现现读偏好（如帖子页的 showShortcut）。
  func refreshPreferences() {}
  /// 各页自己的内白（底部内缩）。
  func applyInsets() {}
  func reload() {}
  func loadMore() {}
  /// 整页回复都被屏蔽时，用户点了「继续加载」。
  func continueBlockedPage() {}
  func publish(fresh: Bool) {}
  func handlePostEvent(_ index: Int, _ event: TiebaPostRowEvent) {}
  /// 状态视图/列表切换后同步各页自己的 chrome（帖子页的浮动栏靠它显隐）。
  func applyChromeVisibility() {}
}
