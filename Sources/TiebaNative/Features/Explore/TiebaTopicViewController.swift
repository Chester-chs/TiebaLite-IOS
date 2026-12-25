// 话题详情（旧实现）：数据 TiebaTopicAPI，列表 = TiebaKindListContentView
// 的 feed 行（与信息流卡片同一份 TiebaRowMetrics/TiebaFeedRowView），页头走 headerSpec
// （相关吧胶囊），点赞/分享/屏蔽作者/长文展开全在原生。
import UIKit

final class TiebaTopicViewController: UIViewController, TiebaNativeScreen {
  var screenTitle: String? { topicName }

  private let topicId: String
  private let topicName: String

  private let list = TiebaKindListContentView()
  /// 整页发布驱动（页键 = topic-<id>-<seq>）：测量在后台，旧实现后到不覆盖新页。
  private lazy var driver = TiebaRowPageDriver(list: list, keyPrefix: "topic-\(topicId)")
  private let stateView = TiebaStateContentView()
  /// 空结果时列表 section 无行、不挂 boundary item，页头改由这份独立宿主承载。
  private let stateHeaderHost = UIView()
  private var stateHeader: (any TiebaKindListHeaderView)?
  private var stateHeaderHeight: NSLayoutConstraint?
  /// 空态页头宽 = 内容列宽（与列表页头同列同宽，量多少画多少）。
  private var stateHeaderWidth: NSLayoutConstraint?
  /// Dynamic Type 变化 → 重测页头/列表行（行高按字号测量，必须整页重推）。
  private var contentSizeRegistration: UITraitChangeRegistration?
  /// 偏好观察（RAII：持有即订阅、释放即注销）：字号/隐藏图片/正文对齐等都写在每行模型里，
  /// 设置页改完立即重测，不再等下一次 viewWillAppear。
  private var preferenceObservation: TiebaPreferenceObservation?
  /// 上次已排预热的可见区间（滚动回调会高频重复同一段，用它收紧触发条件）。
  private var lastWarmupRange: (start: Int, end: Int)?

  /// mapProtoThread 输出（点赞/屏蔽直接改这份）。改动后要等后台测量完才上屏。
  private var threads: [TiebaTypedFeedItem] = []
  /// 屏上这一页的帖子，index 与列表行一一对应；点击、菜单和预热只按它取帖。
  private var displayedThreads: [TiebaTypedFeedItem] = []
  /// 上次发布时的行指纹（偏好变化才重推；与发现页同款）。
  private var lastRowSignature = ""
  /// 排版变了整页重发时，落地后要滚回去的那一行（见 publish）。
  private var readingRow: Int?
  private var detail: TiebaTopicDetail?
  private var expandedIds: Set<String> = []
  private let likeSubmitter = TiebaThreadLikeSubmitter()
  /// 数据代次：重拉首屏或清空列表时 +1，在途的翻页回来发现代次变了就整包丢弃。
  private var loadGeneration = 0
  private var page = 1
  private var hasMore = false
  private var isLoading = false
  private var isLoadingMore = false
  private var isUserRefresh = false

  init(topicId: String, name: String) {
    self.topicId = topicId
    self.topicName = name.isEmpty ? "话题" : name
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    applyPalette()
    list.onListEvent = { [weak self] event in self?.handleEvent(event) }
    likeSubmitter.onAccountChange = { [weak self] in self?.reloadForAccount() }
    likeSubmitter.onLikeChange = { [weak self] threadId, liked in
      self?.applyLike(threadId: threadId, liked: liked)
    }
    list.isHidden = true
    stateView.isDark = TiebaChromeTheme.current.dark
    stateView.onButtonPress = { [weak self] _ in self?.reload() }
    // 与吧页/ExploreFeed 同口径：骨架顶部留 8pt，不再贴着导航栏画。
    stateView.skeletonInsets = UIEdgeInsets(top: 8, left: 0, bottom: 24, right: 0)
    stateView.isHidden = true
    // D2-5：空/错态改为可穿透的覆盖层，列表不再整体隐藏（下拉刷新保留）。
    stateView.passesThroughBackgroundTouches = true
    stateHeaderHost.isHidden = true
    for subview in [list, stateHeaderHost, stateView] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    let headerHeight = stateHeaderHost.heightAnchor.constraint(equalToConstant: 0)
    stateHeaderHeight = headerHeight
    // 空态页头与列表里的页头同列：宿主居中且等于内容列宽（宽随布局趟改写）。
    let headerWidth = stateHeaderHost.widthAnchor.constraint(equalToConstant: 0)
    stateHeaderWidth = headerWidth
    NSLayoutConstraint.activate([
      list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      list.topAnchor.constraint(equalTo: view.topAnchor),
      list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stateHeaderHost.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      // 改前症状：空态页头顶边钉 view.topAnchor，而推入页从屏幕最顶开始、导航栏浮在上面 ⇒
      // 话题名片（40pt 图标徽章 + 24pt 名称 + 简介）上半部被状态栏与玻璃导航栏遮住；
      // 加载态宿主高度归 0 后骨架同样从 y=0 起画。
      // 改后行为：与吧页（TiebaForumViewController）、用户主页同一口径，页头从安全区下方起画。
      stateHeaderHost.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      headerWidth,
      headerHeight,
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.topAnchor.constraint(equalTo: stateHeaderHost.bottomAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    // Dynamic Type：页头（名称/简介/相关吧）与行高都按字号测量，trait 变了一律重推。
    contentSizeRegistration = registerForTraitChanges([
      UITraitPreferredContentSizeCategory.self,
    ]) { (controller: TiebaTopicViewController, _: UITraitCollection) in
      controller.applyPalette()
      TiebaTypography.invalidateForSystemContentSizeCategoryChange()
      if let detail = controller.detail {
        controller.list.headerSpec = controller.headerSpec(for: detail)
      }
      controller.stateHeader?.invalidateIntrinsicContentSize()
      controller.stateHeader?.setNeedsLayout()
      controller.view.setNeedsLayout()
      guard !controller.threads.isEmpty else { return }
      controller.publish(fresh: true, keepsReadingRow: true)
    }
    // 偏好广播订阅：影响排版的偏好任一变 → 页头重排；行指纹变了
    // 再整页重推（与 viewWillAppear 同一判据），不用等用户离开再回来。
    // 这个闭包本身就在主 actor 隔离域里（非 Sendable 闭包继承外层隔离），广播又是
    // queue: .main 投递，不需要 assumeIsolated 断言。
    preferenceObservation = TiebaPreferenceChange.observe(
      keys: TiebaTypedFeedRowOptions.layoutPreferenceKeys
    ) { [weak self] in
      guard let self else { return }
      if let detail = self.detail {
        self.list.headerSpec = self.headerSpec(for: detail)
      }
      self.republishIfPreferencesChanged()
    }
    reload()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    applyInsets()
    // 行宽契约 = 列表宽 − 2×horizontalInset（内缩含内容列居中留白）。
    let columnWidth = list.bounds.width - list.horizontalInset * 2
    driver.updateWidth(columnWidth)
    if let stateHeader, columnWidth > 0 {
      if let stateHeaderWidth, abs(stateHeaderWidth.constant - columnWidth) > 0.5 {
        stateHeaderWidth.constant = columnWidth
      }
      let height = stateHeader.headerHeight(forWidth: columnWidth)
      if let stateHeaderHeight, abs(stateHeaderHeight.constant - height) > 0.5 {
        stateHeaderHeight.constant = height
        view.layoutIfNeeded()
      }
    }
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    applyInsets()
  }

  /// 列表自带 refreshControl 且 contentInsetAdjustmentBehavior = .never：顶部内白自补。
  private func applyInsets() {
    list.contentInsetTop = view.safeAreaInsets.top
    list.contentInsetBottom = view.safeAreaInsets.bottom + 24
  }

  /// 主色跟导航壳的主题（自定义主题的强调色与底栏一致；其余为默认语义色）。
  /// 主题变化（含跟随系统时的实时切换）→ 重取主题重刷自绘色（页面底色/列表色板/页头）。
  func screenThemeDidChange() {
    applyPalette()
  }

  private func applyPalette() {
    // D2-5：统一走 Discover 色板（中性灰阶 + 唯一强调色，对比 ≥4.5:1）；
    // 原先只改 base.primary 会让话题页与同一壳内的动态页色阶不一致（原 bug：漏调 palette()）。
    var palette = TiebaSimpleRowPalette.default
    palette.base = TiebaExploreSurface.palette()
    palette.base.primary = TiebaChromeTheme.current.tint
    list.palette = palette
  }

  // MARK: - 数据

  /// 行指纹只含影响测量的偏好（与发现页同款；宽度由 driver 自己看守，不入指纹）。
  private func rowSignature() -> String {
    "\(TiebaTypedFeedRowOptions.current().layoutSignature)#\(expandedIds.count)"
  }

  /// 整页发布的唯一入口。fresh = false 是同页原地重测（翻页、展开长文、点赞），不跳滚动位置。
  /// - Parameter keepsReadingRow: 行没换、只是排版变了：先记下正在看的那一行，落地后滚回去
  ///   （与推荐流同款，见 TiebaKindListContentView.rowBeingRead）。
  private func publish(fresh: Bool, keepsReadingRow: Bool = false) {
    lastRowSignature = rowSignature()
    // 记成状态而不是跟着这一次发布走：落地前又点赞、翻页时，要由后一次发布来滚。
    if fresh { readingRow = keepsReadingRow ? list.rowBeingRead : nil }
    let rows = threads
    driver.publishTypedFeed(
      fresh: fresh,
      onLanded: { [weak self] in
        guard let self else { return }
        displayedThreads = rows
        guard let row = readingRow else { return }
        readingRow = nil
        list.scrollToRow(index: row, animated: false)
      },
      makeInputs: { [weak self] in self?.makeTypedInputs(rows) ?? [] }
    )
  }

  private func republishIfPreferencesChanged() {
    guard !threads.isEmpty, rowSignature() != lastRowSignature else { return }
    publish(fresh: true, keepsReadingRow: true)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // 偏好（字号/隐藏图片/IP 显示）嵌在每行字典里、测量与渲染都吃这份快照：本页此前
    // 没有任何复现钩子（发现页有 handleFocus），从设置页改完回来会停在旧档。
    // 指纹变了才整页重测。
    republishIfPreferencesChanged()
  }

  @objc private func reload() {
    guard !isLoading else {
      list.endRefreshing()
      return
    }
    guard !topicId.isEmpty else {
      list.endRefreshing()
      showError("缺少话题 ID")
      return
    }
    isLoading = true
    // 作废在途的翻页，否则它会把旧的下一页接到新首屏后面。
    loadGeneration += 1
    isLoadingMore = false
    list.footerState = threads.isEmpty ? .hidden : (hasMore ? .more : .none)
    if threads.isEmpty { showState(.loading) }
    let generation = loadGeneration
    Task { @MainActor in
      guard generation == loadGeneration else { return }
      defer {
        if generation == loadGeneration {
          isLoading = false
          isUserRefresh = false
          list.endRefreshing()
        }
      }
      do {
        let result = try await fetchPage(1)
        guard generation == loadGeneration else { return }
        detail = result
        threads = TiebaExploreFeedViewController.uniqueById(visibleThreads(result.threads))
        hasMore = result.hasMore
        page = 2
        list.headerSpec = headerSpec(for: result)
        publish(fresh: true)
        if threads.isEmpty {
          list.footerState = .hidden
          showEmpty()
        } else {
          list.footerState = hasMore ? .more : .none
          showList()
        }
        if isUserRefresh { TiebaSceneHaptics.fire("toggle") }
      } catch {
        guard generation == loadGeneration else { return }
        if threads.isEmpty {
          showError(error.localizedDescription)
        } else {
          TiebaStatusPill.shared.show(message: "加载失败", style: .error)
        }
      }
    }
  }

  private func loadMore() {
    guard !threads.isEmpty, hasMore, !isLoading, !isLoadingMore, page > 1 else { return }
    isLoadingMore = true
    list.footerState = .loading
    let generation = loadGeneration
    Task { @MainActor in
      var didFail = false
      defer {
        if generation == loadGeneration {
          isLoadingMore = false
          // 三态统一（与吧页/发现页同口径）：成功还有下一页 = .more，翻到头 = .none，
          // 这次失败 = .retry（页脚那颗药丸只在失败态出现，点它重试）。
          list.footerState = didFail ? .retry : (hasMore ? .more : .none)
        }
      }
      do {
        let result = try await fetchPage(page)
        guard generation == loadGeneration else { return }
        page += 1
        hasMore = result.hasMore
        // 话题在两次请求之间会重排，上一页末尾的帖可能又出现在这一页开头。
        threads = TiebaExploreFeedViewController.uniqueById(threads + visibleThreads(result.threads))
        // 沿用页键：「5 分钟前」这类文字会过期，换页键会连没变的卡片一起重载。
        publish(fresh: false)
      } catch {
        guard generation == loadGeneration else { return }
        didFail = true
        TiebaStatusPill.shared.show(message: "加载失败", style: .error)
      }
    }
  }

  private func fetchPage(_ number: Int) async throws -> TiebaTopicDetail {
    let account = TiebaInteractionAccount.current
    let mark = likeSubmitter.mark
    var result = try await TiebaTopicAPI.detail(topicId: topicId, topicName: topicName, page: number)
    guard account.isCurrent else { throw CancellationError() }
    likeSubmitter.reconcile(&result.threads, since: mark)
    return result
  }

  private func makeTypedInputs(_ rows: [TiebaTypedFeedItem]) -> [TiebaTypedFeedRowInput] {
    let options = TiebaTypedFeedRowOptions.current(
      closeMenuOptions: ["block"],
      imageContextMenu: false,
      cardContextMenu: false
    )
    return rows.map { item in
      TiebaTypedFeedRowInput(
        item: item,
        options: options,
        expanded: expandedIds.contains(item.id),
        timeType: "create",
        flushContent: true
      )
    }
  }

  private func headerSpec(for detail: TiebaTopicDetail) -> [String: Any] {
    guard detail.hasInfo else {
      return ["kind": "topicCentered", "title": "#\(topicName)#"]
    }
    var spec: [String: Any] = ["kind": "topic", "title": "#\(topicName)#"]
    if let discuss = detail.discussNum { spec["discuss"] = discuss }
    if let desc = detail.desc { spec["desc"] = desc }
    if !detail.forums.isEmpty {
      spec["forums"] = detail.forums.map { ["name": $0.name, "avatar": $0.avatar] }
    }
    return spec
  }

  // MARK: - 状态

  /// 只有"已拿到话题信息但没有帖子"的空态才画页头（与旧实现 ListHeaderComponent +
  /// EmptyState 同形；列表 0 行时不挂 boundary item）。
  private func showState(_ state: TiebaState) {
    stateView.state = state
    stateView.isHidden = false
    // D2-5：不清空列表的可见性（覆盖层可穿透），保留话题页下拉刷新。
    list.isHidden = false
    if case .empty = state, detail?.hasInfo == true {
      installStateHeader()
      stateHeaderHost.isHidden = false
    } else {
      clearStateHeader()
    }
  }

  private func showEmpty() {
    showState(.empty(image: "text.bubble", text: "暂无讨论", secondary: "这个话题下还没有内容"))
  }

  private func showError(_ message: String) {
    showState(.error(message: message, image: "exclamationmark.triangle"))
  }

  private func showList() {
    // 数据到手 ≠ 行能画：整页测量在后台跑，提前让位就是状态视图先消失、正文空白。
    let generation = loadGeneration
    list.revealWhenReady { [weak self] in
      guard self?.loadGeneration == generation else { return }
      self?.stateView.isHidden = true
      self?.list.isHidden = false
      self?.clearStateHeader()
    }
  }

  private func installStateHeader() {
    guard let detail else { return }
    if stateHeader == nil, let header = TiebaKindListHeaderFactory.make(spec: headerSpec(for: detail)) {
      header.onAction = { [weak self] action, _ in
        self?.handleHeaderAction(action)
      }
      header.translatesAutoresizingMaskIntoConstraints = false
      stateHeaderHost.addSubview(header)
      NSLayoutConstraint.activate([
        header.leadingAnchor.constraint(equalTo: stateHeaderHost.leadingAnchor),
        header.trailingAnchor.constraint(equalTo: stateHeaderHost.trailingAnchor),
        header.topAnchor.constraint(equalTo: stateHeaderHost.topAnchor),
        header.bottomAnchor.constraint(equalTo: stateHeaderHost.bottomAnchor),
      ])
      stateHeader = header
      view.setNeedsLayout()
    }
    stateHeader?.applyPalette(list.palette)
  }

  private func clearStateHeader() {
    stateHeaderHost.isHidden = true
    guard stateHeader != nil else { return }
    stateHeader?.removeFromSuperview()
    stateHeader = nil
    stateHeaderHeight?.constant = 0
  }

  // MARK: - 事件

  private func handleEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .rowTap(let index, let region, let actionIndex):
      handleRowTap(index: index, region: region, actionIndex: actionIndex)
    case .menuAction(let index, let action):
      handleMenuAction(index: index, action: action)
    case .headerAction(let action, _):
      handleHeaderAction(action)
    case .reachEnd, .footerTap:
      loadMore()
    case .visibleRangeChange(let start, let end, _):
      scheduleWarmup(start: start, end: end)
    case .refreshRequested:
      isUserRefresh = true
      reload()
    default:
      break
    }
  }

  // MARK: - 预热（可见行）

  /// 可视区预热：进帖首屏图片/首楼提前拉（与吧页同口径）。
  /// 滚动回调会高频重复同一段：起点移动 ≥3 行或终点扩大 ≥6 行才重新排一次；
  /// TiebaThreadWarmup 自身还有 320ms 合并 + 每轮 2 个上限，这里只去重调用。
  private func scheduleWarmup(start: Int, end: Int) {
    guard !displayedThreads.isEmpty else { return }
    if let last = lastWarmupRange {
      let moved = abs(start - last.start)
      let grew = end - last.end
      if moved < 3, grew < 6 { return }
    }
    let range = TiebaFeedPaging.visibleRows(start: start, end: end, count: displayedThreads.count)
    let ids = displayedThreads[range].compactMap { $0.id.isEmpty ? nil : $0.id }
    guard !ids.isEmpty else { return }
    lastWarmupRange = (start, end)
    TiebaThreadWarmup.schedule(ids)
  }

  /// 页头动作（本页页头 = TiebaTopicHeaderAction）。
  private func handleHeaderAction(_ action: TiebaKindListHeaderAction) {
    guard case .topic(.forum(let name)) = action, !name.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.forum(name: name))
  }

  private func handleRowTap(index: Int, region: String, actionIndex: Int?) {
    guard displayedThreads.indices.contains(index) else { return }
    let item = displayedThreads[index]
    switch region {
    case "avatar":
      guard !item.authorId.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: item.authorId))
    case "chip":
      guard !item.forumName.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.forum(name: item.forumName))
    case "showMore":
      guard !item.id.isEmpty, expandedIds.insert(item.id).inserted else { return }
      TiebaSceneHaptics.fire("toggle")
      publish(fresh: false)
    case "action":
      switch actionIndex {
      case 0: openThread(item)
      case 1: shareThread(item)
      case 2: toggleLike(item)
      default: break
      }
    case "media":
      guard !item.hasImageMedia else { return }
      openThread(item)
    case "quote":
      if let quoteId = item.originThread?.threadId, !quoteId.isEmpty {
        TiebaSceneHaptics.fire("press")
        TiebaNavigator.shared.navigate(.thread(id: quoteId))
      } else {
        openThread(item)
      }
    default:
      openThread(item)
    }
  }

  private func handleMenuAction(index: Int, action: String) {
    guard displayedThreads.indices.contains(index) else { return }
    let item = displayedThreads[index]
    switch action {
    case "copy-title":
      guard !item.title.isEmpty else { return }
      TiebaClipboard.setString(item.title)
    case "block":
      blockAuthor(item)
    default:
      break
    }
  }

  // MARK: - 动作

  private func openThread(_ item: TiebaTypedFeedItem) {
    let id = item.id
    guard !id.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.thread(id: id))
  }

  private func shareThread(_ item: TiebaTypedFeedItem) {
    guard !item.id.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    let url = "https://tieba.baidu.com/p/\(item.id)"
    let text = item.title.isEmpty ? url : "\(item.title)\n\(url)"
    TiebaShareSheet.present(text: text, from: self)
  }

  private func toggleLike(_ item: TiebaTypedFeedItem) {
    let id = item.id
    // 屏上这一行可能还没换成最新数据：点赞态以当前数据为准。
    guard !id.isEmpty, let current = threads.first(where: { $0.id == id }) else { return }
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    let threadId = current.resolvedThreadTarget().threadId
    guard !threadId.isEmpty else { return }
    let next = !current.hasAgree
    TiebaSceneHaptics.fire("like")
    applyLike(threadId: threadId, liked: next)
    likeSubmitter.submit(
      threadId: threadId, knownFirstPostId: current.firstPostId, liked: next, total: current.zanNum
    ) { [weak self] outcome in
      guard let self else { return }
      applyLike(threadId: threadId, liked: outcome.liked)
      outcome.announce(on: self)
    }
  }

  private func applyLike(threadId: String, liked: Bool) {
    var changed = false
    for index in threads.indices where threads[index].resolvedThreadTarget().threadId == threadId {
      if threads[index].setLiked(liked) { changed = true }
    }
    if changed { publish(fresh: false) }
  }

  private func reloadForAccount() {
    loadGeneration += 1
    isLoading = false
    isLoadingMore = false
    isUserRefresh = false
    list.endRefreshing()
    threads = []
    displayedThreads = []
    expandedIds = []
    lastWarmupRange = nil
    detail = nil
    list.headerSpec = nil
    page = 1
    hasMore = false
    publish(fresh: true)
    reload()
  }

  private func blockAuthor(_ item: TiebaTypedFeedItem) {
    let uid = item.authorId
    guard !uid.isEmpty else { return }
    let name = item.authorNameShow.isEmpty ? item.authorName : item.authorNameShow
    let user = TiebaBlockedUser(
      id: String(Int(Date().timeIntervalSince1970 * 1000)),
      uid: uid,
      username: name.isEmpty ? nil : name
    )
    do {
      try TiebaBlockStore.add(user: user)
    } catch {
      TiebaSceneHaptics.fire("action-fail")
      return
    }
    TiebaSceneHaptics.fire("action-success")
    threads.removeAll { $0.authorId == uid }
    // 空态是可穿透的覆盖层，最后一条也要发布掉，否则底下的旧帖还点得到。
    publish(fresh: true)
    guard threads.isEmpty else { return }
    loadGeneration += 1
    isLoadingMore = false
    hasMore = false
    list.footerState = .hidden
    showEmpty()
  }

  private func visibleThreads(_ threads: [TiebaTypedFeedItem]) -> [TiebaTypedFeedItem] {
    let filter = TiebaPostBlockFilter.load()
    guard !filter.isEmpty || !filter.users.isEmpty else { return threads }
    return threads.filter { item in
      if !filter.isEmpty {
        if filter.isContentBlocked("\(item.title) \(item.abstractText)") { return false }
      }
      if !filter.users.isEmpty {
        let name = item.authorNameShow.isEmpty ? item.authorName : item.authorNameShow
        if filter.isUserBlocked(uid: item.authorId, name: name) { return false }
      }
      return true
    }
  }
}
