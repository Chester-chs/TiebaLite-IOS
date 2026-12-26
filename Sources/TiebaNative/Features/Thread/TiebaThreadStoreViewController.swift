// 我的收藏（旧实现）：登录引导 + 收藏信息流卡片列表 + 卡片右上角「更多」里的
// 「取消收藏」+ 撤销；封面缩略图用收藏时的本地快照（服务端 store_list 不带图）。
//
// 数据 TiebaProfileAPI.favorites / removeFavorite；行渲染 TiebaKindListContentView
// 的 feed 行（与吧页/历史同款卡片）。每次出现的刷新 = 重拉列表 + 重读图片快照。
import UIKit

final class TiebaThreadStoreViewController: UIViewController, TiebaNativeScreen {
  var screenTitle: String? { "我的收藏" }

  private let list = TiebaKindListContentView()
  private let stateView = UIContentUnavailableView(configuration: .loading())
  /// 首屏收藏骨架（旧实现同款：thread 变体、6 行）
  private let skeletonView = TiebaSkeletonList(variant: .thread, count: 6)
  private let pill = TiebaPhotoBrowserPillView()
  private let undoBar = TiebaThreadStoreUndoBar()

  private var items: [TiebaTypedFeedItem] = []
  private var page = 1
  private var hasMore = false
  private var isLoading = false
  private var isLoadingMore = false
  private var loadSeq = 0
  private var appeared = false
  // 请求期间只隐藏行，保留原始顺序。多条取消乱序返回时，失败的行仍回到各自的位置。
  private final class Removal {
    let item: TiebaTypedFeedItem
    var deleted = false
    var undoRequested = false
    /// 取消或恢复的请求还在路上。
    var isRequesting = true

    let owner: TiebaInteractionAccount

    init(_ item: TiebaTypedFeedItem, owner: TiebaInteractionAccount) {
      self.item = item
      self.owner = owner
    }
  }

  private var removals: [String: Removal] = [:]
  private var undoable: Removal?
  private var displayedItems: [TiebaTypedFeedItem] = []
  private var refreshPending = false
  /// 首页加载后服务端已确认删除、还没恢复的条数，翻页偏移要扣掉它。
  private var removedCount = 0
  /// 取消/恢复期间到达的翻页，等服务端答复后再发。
  private var loadMorePending = false
  private var isMutating: Bool { removals.values.contains { $0.isRequesting } }
  private var accountKey: String?
  private var sessionObserver: TiebaPreferenceObservation?
  /// 设置页改完排版偏好立即重测，不等用户离开再回来。
  private var preferenceObservation: TiebaPreferenceObservation?
  /// 上次发布时的排版偏好，变了才整页重推。
  private var lastRowSignature = ""
  private var currentAccount: String? {
    TiebaUserAPI.isLoggedIn ? TiebaPageCache.currentAccountKey() : nil
  }
  /// 行页发布（页键守卫 + 整页后台测量都收敛在 driver）。
  private lazy var driver = TiebaRowPageDriver(list: list, keyPrefix: "threadstore")

  private static let swipeActions: [[String: Any]] = [[
    "action": "uncollect", "title": "取消收藏", "icon": "star.slash",
    "destructive": true, "backgroundColor": "#FF3B30",
  ]]

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaChromeTheme.current.background
    applyPalette()
    list.onListEvent = { [weak self] event in self?.handleEvent(event) }
    list.swipeActions = Self.swipeActions
    list.reachEndThreshold = 0.3
    stateView.isHidden = true
    skeletonView.isHidden = true
    undoBar.isHidden = true
    undoBar.onUndo = { [weak self] in self?.undoRemoval() }
    undoBar.onExpire = { [weak self] in self?.expireUndo() }
    for subview in [list, stateView, skeletonView, pill, undoBar] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    let undoFullWidth = undoBar.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -24)
    undoFullWidth.priority = .defaultHigh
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
      pill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
      // 撤销条：手机 = 屏宽 − 24（351pt，左右各 12）；iPad 由浮动上限收窄，
      // 否则"已取消收藏 / 撤销"会被摊到屏宽两端。
      undoBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      undoBar.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
      undoBar.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
      undoBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      undoFullWidth,
    ])
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.accountKey != self.currentAccount else { return }
        self.reload()
      }
    }
    sessionObserver = TiebaPreferenceObservation(observer: token)
    preferenceObservation = TiebaPreferenceChange.observe(
      keys: TiebaTypedFeedRowOptions.layoutPreferenceKeys
    ) { [weak self] in
      self?.republishIfPreferencesChanged()
    }
    reload()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // 从帖子页取消收藏/重新收藏后返回本页：每次出现重拉（首次由 viewDidLoad 负责）。
    if appeared {
      // 「重置所有设置」不逐键广播，这里再比对一次。重拉失败时也要用上新排版。
      republishIfPreferencesChanged()
      reload()
    }
    appeared = true
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    expireUndo()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    list.contentInsetTop = view.safeAreaInsets.top + 8
    list.contentInsetBottom = view.safeAreaInsets.bottom + 24
    // 骨架与首行同起点（原 skeletonWrap paddingTop Spacing.sm）
    skeletonView.contentInsets = UIEdgeInsets(top: view.safeAreaInsets.top + 8, left: 0, bottom: 24, right: 0)
    // 行宽契约 = 列表宽 − 2×horizontalInset（内缩含内容列居中留白）。
    driver.updateWidth(list.bounds.width - list.horizontalInset * 2)
  }

  // MARK: - 数据

  private func reload() {
    let account = currentAccount
    if accountKey != account {
      accountKey = account
      loadSeq += 1
      isLoading = false
      isLoadingMore = false
      hasMore = false
      refreshPending = false
      loadMorePending = false
      removedCount = 0
      undoable = nil
      undoBar.hide()
      removals.removeAll()
      items = []
      displayedItems = []
      list.endRefreshing()
    }
    guard let account else {
      showLoginState()
      return
    }
    // 避免刷新用尚未同步的服务端结果覆盖正在撤销的条目。
    guard removals.isEmpty else {
      refreshPending = true
      list.endRefreshing()
      return
    }
    guard !isLoading else {
      list.endRefreshing()
      return
    }
    isLoading = true
    isLoadingMore = false
    loadMorePending = false
    loadSeq += 1
    let seq = loadSeq
    if items.isEmpty { showState(.loading) }
    Task { @MainActor in
      defer {
        if seq == loadSeq {
          isLoading = false
          list.endRefreshing()
        }
      }
      do {
        guard seq == loadSeq, account == currentAccount else { return }
        let result = try await TiebaProfileAPI.favorites(page: 1)
        guard seq == loadSeq, account == currentAccount else { return }
        items = decorate(result.items)
        page = 1
        removedCount = 0
        hasMore = result.hasMore
        list.footerState = hasMore ? .more : .none
        // 已经有内容就原地更新：整页更换会让正开着的「更多」菜单失效，点了没反应。
        publish(fresh: displayedItems.isEmpty)
        ensureAvatars()
      } catch {
        guard seq == loadSeq, account == currentAccount else { return }
        if items.isEmpty {
          showState(.error(error.localizedDescription))
        } else {
          list.footerState = hasMore ? .more : .none
          pill.showResult(success: false, text: "刷新失败")
        }
      }
    }
  }

  private func loadMore() {
    guard let account = accountKey, account == currentAccount,
          hasMore, !isLoading, !isLoadingMore else { return }
    // 取消或恢复还没得到答复时，服务端列表多长不确定，算不出下一页从哪开始。
    guard !isMutating else {
      loadMorePending = true
      list.footerState = .loading
      return
    }
    isLoadingMore = true
    list.footerState = .loading
    // 分页不碰 loadSeq（不让自己的结果被别人判丢），但**落地时必须校验**：reload 在飞时
    // 它会自增 loadSeq，这里再把旧数据集的第 N+1 页 append 进新 rows，就是同一帖两行、
    // 页序错乱，而且此后每次 loadMore 都在脏集合上继续翻（R17-6）。
    let seq = loadSeq
    Task { @MainActor in
      defer {
        if seq == loadSeq {
          isLoadingMore = false
          list.footerState = hasMore ? .more : .none
        }
      }
      do {
        guard seq == loadSeq, account == currentAccount else { return }
        let target = page + 1
        // 请求发出时已有的行，即使等待期间取消了收藏，也不能被旧分页重新追加。
        var seen = Set(items.map(\.threadId))
        let result = try await TiebaProfileAPI.favorites(page: target, removed: removedCount)
        // reload 在这段 await 期间完成过 → 这一页属于旧数据集，丢掉（defer 会把页脚收回）。
        guard seq == loadSeq, account == currentAccount else { return }
        page = target
        hasMore = result.hasMore
        items.append(contentsOf: decorate(result.items.filter { seen.insert($0.threadId).inserted }))
        // 分页同页键重推（换页键会整页重测）。
        publish(fresh: false)
        ensureAvatars()
      } catch {
        guard seq == loadSeq, account == currentAccount else { return }
        pill.showResult(success: false, text: "加载失败")
      }
    }
  }

  /// 取消或恢复马上要改动服务端列表，在途的结果会和偏移对不上。先作废，等答复后重来。
  private func suspendLoading() {
    guard isLoading || isLoadingMore else { return }
    loadSeq += 1
    if isLoading {
      isLoading = false
      list.endRefreshing()
      refreshPending = true
    } else {
      isLoadingMore = false
      loadMorePending = true
    }
  }

  private func resumeLoadMoreIfNeeded() {
    guard loadMorePending, !isMutating else { return }
    loadMorePending = false
    list.footerState = hasMore ? .more : .none
    loadMore()
  }

  /// 行补充：本地图片快照（服务端不带图）+ 吧头像（全站统一缓存）。
  private func decorate(_ source: [TiebaTypedFeedItem]) -> [TiebaTypedFeedItem] {
    let images = TiebaVisitHistoryStore.favoriteImagesMap()
    return source.map { item in
      var next = item
      next.mediaList = (images[item.threadId] ?? []).map { src in
        TiebaTypedFeedMedia(src: src, originSrc: src)
      }
      if let key = TiebaForumAvatarCache.key(forumId: item.forumId, forumName: item.forumName) {
        next.forumAvatar = TiebaForumAvatarCache.shared.cached(key: key)
      }
      return next
    }
  }

  private func ensureAvatars() {
    let pending = TiebaForumAvatarCache.entries(
      from: items.map { (forumId: $0.forumId, forumName: $0.forumName) }
    )
    guard !pending.isEmpty else { return }
    TiebaForumAvatarCache.shared.ensure(entries: pending) { [weak self] in
      guard let self, !self.items.isEmpty else { return }
      self.items = self.decorate(self.items)
      self.publish(fresh: false)
    }
  }

  // MARK: - 强类型发布

  private func publish(fresh: Bool) {
    guard let account = accountKey, account == currentAccount else { return }
    lastRowSignature = TiebaTypedFeedRowOptions.current().layoutSignature
    let rows = items.filter { removals[$0.threadId] == nil }
    // 列表后台测量期间，上屏的行仍对应上一份快照。落地后再切换点击和菜单的索引。
    driver.publishTypedRows(fresh: fresh, onLanded: { [weak self] in
      guard let self, account == self.accountKey, account == self.currentAccount else { return }
      self.displayedItems = rows
      self.stateView.isHidden = true
      self.skeletonView.isHidden = true
      self.list.isHidden = false
    }) { [weak self] () -> [TiebaTypedKindRow] in
      guard let self else { return [] }
      if rows.isEmpty { return emptyRows() }
      let options = TiebaTypedFeedRowOptions.current(
        closeMenuOptions: ["uncollect"],
        imageContextMenu: true,
        cardContextMenu: false,
        hideActions: true
      )
      return rows.map { item in
        .feed(TiebaTypedFeedRowInput(
          item: item,
          options: options,
          timeType: "last",
          flushContent: true
        ))
      }
    }
  }

  private func republishIfPreferencesChanged() {
    guard !items.isEmpty,
      TiebaTypedFeedRowOptions.current().layoutSignature != lastRowSignature
    else { return }
    publish(fresh: true)
  }

  private func emptyRows() -> [TiebaTypedKindRow] {
    [
      .simple(TiebaTypedSimpleRow(
        variant: .summary,
        a11y: "暂无收藏",
        title: "暂无收藏",
        subtitle: "浏览帖子时点击收藏即可添加到此处",
        icon: "star.fill"
      ))
    ]
  }

  // MARK: - 状态

  private enum State {
    case loading
    case error(String)
  }

  private func showState(_ state: State) {
    list.isHidden = true
    switch state {
    case .loading:
      // 首次加载且无收藏：骨架（原 loading && items.length === 0 分支）
      skeletonView.isHidden = false
      stateView.isHidden = true
      stateView.configuration = UIContentUnavailableConfiguration.loading()
    case .error(let message):
      skeletonView.isHidden = true
      stateView.showError(message) { [weak self] in self?.reload() }
    }
  }

  /// 列表色板跟导航壳主题（自定义主题的强调色与底栏一致；其余为默认语义色）。
  /// 主题变化（含跟随系统时的实时切换）→ 重取主题重刷自绘色（页面底色/列表色板/页头）。
  func screenThemeDidChange() {
    applyPalette()
  }

  private func applyPalette() {
    list.palette = TiebaChromePalette.listPalette()
    skeletonView.isDark = TiebaChromeTheme.current.dark
  }

  private func showLoginState() {
    list.isHidden = true
    skeletonView.isHidden = true
    stateView.showEmpty(
      image: "person.crop.circle.badge.questionmark",
      text: "需要登录",
      secondaryText: "登录后才能查看收藏的贴子",
      buttonTitle: "登录百度账号",
      buttonImage: "person.crop.circle.badge.checkmark",
      onButton: {
        TiebaNavigator.shared.navigate(.login)
      }
    )
  }

  // MARK: - 事件

  private func handleEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .refreshRequested:
      reload()
    case .reachEnd, .footerTap:
      loadMore()
    case .rowTap(let index, let region, _):
      guard displayedItems.indices.contains(index) else { return }
      let item = displayedItems[index]
      if region == "quote", let quoteId = item.originThread?.threadId, !quoteId.isEmpty {
        TiebaSceneHaptics.fire("press")
        TiebaNavigator.shared.navigate(.thread(id: quoteId))
      } else {
        openThread(item)
      }
    case .swipeAction(let index, let action), .menuAction(let index, let action):
      guard action == "uncollect", displayedItems.indices.contains(index) else { return }
      uncollect(displayedItems[index])
    case .mediaAction(let index, _, let action, let url, let originURL):
      handleMediaAction(index: index, action: action, url: url, originURL: originURL)
    default:
      break
    }
  }

  /// 行内图片长按菜单（保存照片 / 分享照片）：url 优先 originURL（空串按缺省，
  /// 与旧 payload 判读同）。
  private func handleMediaAction(index: Int, action: String, url: String?, originURL: String?) {
    let source = TiebaSimpleRowParser.string(originURL)
      ?? TiebaSimpleRowParser.string(url) ?? ""
    guard !source.isEmpty else { return }
    guard displayedItems.indices.contains(index) else { return }
    let forumName = displayedItems[index].forumName
    switch action {
    case "save-image":
      TiebaFeedImageActions.save(url: source, forumName: forumName, presenter: self)
    case "share-image":
      TiebaFeedImageActions.share(
        url: source, forumName: forumName, presenter: self,
        sourceRect: CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
      )
    default:
      break
    }
  }

  private func openThread(_ item: TiebaTypedFeedItem) {
    guard !item.threadId.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.thread(id: item.threadId, fromFavorites: true))
  }

  // MARK: - 取消收藏 / 撤销

  private func uncollect(_ item: TiebaTypedFeedItem) {
    let tid = item.threadId
    guard accountKey != nil, accountKey == currentAccount, !tid.isEmpty,
          removals[tid] == nil, let current = items.first(where: { $0.threadId == tid }) else { return }
    TiebaSceneHaptics.fire("destructive")
    let removal = Removal(current, owner: .current)
    removals[tid] = removal
    expireUndo()
    undoable = removal
    suspendLoading()
    publish(fresh: true)
    undoBar.show(text: "正在取消收藏")
    Task { @MainActor in
      guard isCurrent(removal) else { return }
      do {
        try await TiebaThreadLedger.shared.setFromFavorites(
          false, threadId: tid, firstPostId: "", owner: removal.owner)
      } catch {
        guard isCurrent(removal) else { return }
        finish(removal, keep: true)
        // 已经点了撤销，没删成就等于撤销成功，不用报错。
        // 取消途中又在帖子页收藏回来（CancellationError）：最后还是收藏着，也不是失败。
        guard !removal.undoRequested, !(error is CancellationError) else { return }
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "取消收藏失败", style: .error, in: view)
        return
      }
      guard isCurrent(removal) else { return }
      removal.deleted = true
      removal.isRequesting = false
      removedCount += 1
      if removal.undoRequested {
        await restore(removal)
      } else if undoable === removal {
        undoBar.show(text: "已取消收藏")
        TiebaSceneHaptics.fire("action-success")
        resumeLoadMoreIfNeeded()
      } else {
        finish(removal, keep: false)
      }
    }
  }

  private func isCurrent(_ removal: Removal) -> Bool {
    removal.owner.isCurrent && accountKey != nil && accountKey == currentAccount
      && removals[removal.item.threadId] === removal
  }

  private func expireUndo() {
    guard let removal = undoable else { return }
    undoable = nil
    undoBar.hide()
    if removal.deleted, isCurrent(removal) { finish(removal, keep: false) }
  }

  private func undoRemoval() {
    guard let removal = undoable, isCurrent(removal) else { return }
    undoable = nil
    undoBar.hide()
    TiebaSceneHaptics.fire("press")
    // 取消还在路上时只记意图，成功后由同一任务恢复。两条路径只会走其中一条。
    removal.undoRequested = true
    if removal.deleted {
      Task { @MainActor in await restore(removal) }
    }
  }

  private func restore(_ removal: Removal) async {
    guard isCurrent(removal) else { return }
    removal.isRequesting = true
    suspendLoading()
    let tid = removal.item.threadId
    let postId = removal.item.firstPostId
    do {
      try await TiebaThreadLedger.shared.setFromFavorites(
        true, threadId: tid, firstPostId: postId == tid ? "" : postId, owner: removal.owner)
      guard isCurrent(removal) else { return }
      removedCount -= 1
      finish(removal, keep: true)
      TiebaSceneHaptics.fire("action-success")
    } catch {
      guard isCurrent(removal) else { return }
      finish(removal, keep: false)
      // 恢复途中又在帖子页取消了收藏（CancellationError）：最后就是没收藏，不算恢复失败。
      guard !(error is CancellationError) else { return }
      TiebaSceneHaptics.fire("action-fail")
      TiebaStatusPill.shared.show(message: "恢复收藏失败", style: .error, in: view)
    }
  }

  private func finish(_ removal: Removal, keep: Bool) {
    let tid = removal.item.threadId
    if undoable === removal {
      undoable = nil
      undoBar.hide()
    }
    removals[tid] = nil
    if keep {
      publish(fresh: false)
    } else {
      // 撤销期结束或恢复失败后，才清理服务端列表不提供的封面。
      items.removeAll { $0.threadId == tid }
      TiebaVisitHistoryStore.removeFavoriteImages(tid: tid)
    }
    if removals.isEmpty, refreshPending {
      refreshPending = false
      reload()
    }
    resumeLoadMoreIfNeeded()
  }
}

// MARK: - 撤销条

/// 底部撤销条（原位插回入口；6 秒后自动收起，避免死状态常驻）。
private final class TiebaThreadStoreUndoBar: UIView {
  var onUndo: (() -> Void)?
  var onExpire: (() -> Void)?
  private let label = UILabel()
  private let button = UIButton(type: .system)

  override init(frame: CGRect) {
    super.init(frame: frame)
    // 下面是文字列表，常规材质隔开两层文字。
    let glass = TiebaGlassContainerView.makeEffect()
    glass.layer.cornerRadius = 20
    glass.layer.cornerCurve = .continuous
    glass.clipsToBounds = true
    glass.translatesAutoresizingMaskIntoConstraints = false
    addSubview(glass)
    NSLayoutConstraint.activate([
      glass.leadingAnchor.constraint(equalTo: leadingAnchor),
      glass.trailingAnchor.constraint(equalTo: trailingAnchor),
      glass.topAnchor.constraint(equalTo: topAnchor),
      glass.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    label.text = "已取消收藏"
    label.font = TiebaSimpleText.uiFont(style: .footnote)
    label.textColor = .label
    button.setTitle("撤销", for: .normal)
    button.titleLabel?.font = TiebaSimpleText.uiFont(style: .footnote)
    button.addTarget(self, action: #selector(handleUndo), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [label, button])
    stack.axis = .horizontal
    stack.alignment = .center
    stack.distribution = .equalSpacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    glass.contentView.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
      button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func show(text: String) {
    label.text = text
    // 服务器确认只更新文案，六秒撤销期从第一次展示时算起。
    guard isHidden else { return }
    isHidden = false
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(expire), object: nil)
    perform(#selector(expire), with: nil, afterDelay: 6)
  }

  func hide() {
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(expire), object: nil)
    isHidden = true
  }

  @objc private func expire() { onExpire?() }

  @objc private func handleUndo() {
    onUndo?()
  }


}
