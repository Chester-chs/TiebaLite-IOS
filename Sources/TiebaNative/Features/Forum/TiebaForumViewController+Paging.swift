// 吧页板块分页：吧头 + 吸顶板块栏 + 左右分页三列表、页头高度与 JXPagingView 代理
// （原 TiebaForumViewController.swift 拆分而来，函数体逐字节搬运，仅把 private 放宽为
// internal，行为不变）。
import JXPagingView
import UIKit

extension TiebaForumViewController {
  // MARK: - F-A：板块分页（吧头 + 吸顶板块栏 + 左右分页）

  /// 行页驱动：每个板块一份（滚动位置/页键/行缓存互相隔离）。
  func driver(for index: Int) -> TiebaRowPageDriver {
    if let existing = drivers[index] { return existing }
    let list = boardList(at: index).content
    let driver = TiebaRowPageDriver(list: list, keyPrefix: "forum-\(forumName)-\(index)")
    drivers[index] = driver
    return driver
  }

  /// 取/建一个板块子页。JXPagingView 懒创建（第一次露出/点击）时也会走到这里；
  /// 列表本体复用 TiebaKindListContentView，这里只做事件与生命周期转发。
  @discardableResult
  func boardList(at index: Int) -> TiebaForumBoardListView {
    if let existing = boardLists[index] { return existing }
    // 板块数由服务端决定（可能 1~3）：越界下标不崩，落回 0 号板块的空壳。
    let index = boards.indices.contains(index) ? index : 0
    let view = TiebaForumBoardListView(boardIndex: index)
    view.accessibilityElementsHidden = index != currentTab
    view.content.horizontalInset = 0
    view.content.usesGroupedBackground = usesFeedCards
    view.content.palette = currentPalette
    view.content.entranceAnimationEnabled =
      TiebaPreferenceSnapshot.bool("entranceAnimation", default: true)
    view.onListEvent = { [weak self] boardIndex, event in
      self?.handleListEvent(event, boardIndex: boardIndex)
    }
    view.onScroll = { [weak self] boardIndex, scrollView in
      guard let self, boardIndex == self.currentTab else { return }
      self.handleScroll(scrollView)
    }
    view.onOverscrollTop = { [weak self] boardIndex, scrollView in
      self?.pullBackPagingHeader(from: scrollView, boardIndex: boardIndex)
    }
    view.onDidAppear = { [weak self] index in
      self?.handleBoardDidAppear(index)
    }
    // 按下预载：只认当前板块（行下标与 cachedInputs 同口径）。
    view.content.onRowPressBegan = { [weak self] row in
      guard let self, index == self.currentTab else { return }
      self.warmThreadOnPress(row)
    }
    boardLists[index] = view
    // 子页可能在请求发出之后才被 JXPagingView 懒创建：把在拉 / 失败的提示补挂上。
    refreshBoardState(index)
    return view
  }

  /// 首屏：先拿服务端 navTab（frs/page rn=1），失败静默回退三档，然后安装分页。
  func startBootstrap() {
    let forumName = self.forumName
    let uid = TiebaSession.activeUid
    accountUid = uid
    Task { @MainActor in
      var resolved: [TiebaForumBoard]?
      do {
        // 在「关注的吧」里按下这个吧时已经开始拉了（TiebaForumWarmup）：接手那个请求，
        // 在途就等它、已到就直接用；没有预热或预热失败才自己发。
        let snapshot: TiebaForumBoardBootstrap
        if let warm = TiebaForumWarmup.take(forumName: forumName),
          let warmed = try? await warm.value
        {
          snapshot = warmed
        } else {
          snapshot = try await TiebaForumBoardAPI.bootstrap(forumName: forumName)
        }
        // 等待期间换了账号：名片里的关注、签到状态和凭据属于旧账号，按新账号重新拿。
        guard uid == TiebaSession.activeUid else {
          self.startBootstrap()
          return
        }
        if !snapshot.boards.isEmpty {
          resolved = snapshot.boards
          if let card = snapshot.card { self.card = card }
          if !snapshot.classifies.isEmpty { self.classifies = snapshot.classifies }
        }
      } catch {
        // 无网络/接口异常：回退既有三档；板块列表自己的首屏请求会给出错误态。
      }
      self.installBoards(resolved ?? TiebaForumBoards.fallback, serverResolved: resolved != nil)
      // 先定首屏板块再装分页器：defaultSelectedIndex 与 currentTab 对齐，
      // 避免 JXPagingView 首次 reloadData 先建 0 号板块、再切默认板块发两次请求。
      self.currentTab = self.defaultBoardIndex()
      self.boardsBar.setSelected(self.currentTab, animated: false)
      self.installPaging()
      // 排序和精品分类按板块显示，板块表到了就能用，不等首屏帖子。
      self.refreshMoreMenu()
      self.loadBoardIfNeeded(self.currentTab)
    }
  }

  func installBoards(_ newBoards: [TiebaForumBoard], serverResolved: Bool) {
    guard !newBoards.isEmpty else { return }
    boards = newBoards
    boardsResolved = serverResolved
    buckets = Array(repeating: [], count: newBoards.count)
    pages = Array(repeating: 1, count: newBoards.count)
    hasMores = Array(repeating: true, count: newBoards.count)
    // 默认排序在发出首个请求前确定，避免其他板块先返回时改变正在加载的排序。
    sortType = TiebaPreferenceSnapshot.string("defaultSortType") == "1" ? 1 : 0
    boardSorts.removeAll()
    inFlightLoads.removeAll()
    pendingBoardPages.removeAll()
    boardErrors.removeAll()
    loadedBoards.removeAll()
    boardsToRefresh.removeAll()
    boardsToAutoFill.removeAll()
    stalledPages.removeAll()
    drivers.removeAll()
    boardLists.removeAll()
    boardsNeedingLayout.removeAll()
    rowCache = nil
    publishedRows.removeAll()
    landedInputs.removeAll()
    currentTab = 0
    boardsBar.setBoards(newBoards.map(\.title))
  }

  /// 首屏落在哪个板块：打开了「进吧默认看精品」且吧里有精品板块时落在精品；
  /// 否则服务端 is_default 优先，再否则第一档（改造前默认「热门」）。
  func defaultBoardIndex() -> Int {
    if TiebaQualityFilter.opensGoodBoardByDefault,
      let index = boards.firstIndex(where: { $0.kind == .good })
    {
      return index
    }
    if boardsResolved, let index = boards.firstIndex(where: { $0.isDefault }) { return index }
    return 0
  }

  /// 安装 JXPagingView：吧头作 tableHeaderView，板块胶囊栏作 pin section header。
  func installPaging() {
    guard !pagingBuilt else { return }
    pagingBuilt = true
    pagingView.translatesAutoresizingMaskIntoConstraints = false
    view.insertSubview(pagingView, belowSubview: fab)
    NSLayoutConstraint.activate([
      pagingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      pagingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      pagingView.topAnchor.constraint(equalTo: view.topAnchor),
      pagingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    // iOS 26/27 的导航栏是透明玻璃。JX 收拢页头时板块栏吸在 y = 吸顶偏移，吧名片紧贴在它上面，
    // 整张名片都落进状态栏/导航栏那条带里，系统的软边缘效果只会把它淡化（2026-12-09 截图：
    // 吧名压在时钟上、简介压在返回键上、关注钮在状态图标下面）。
    // 做法与楼中楼 topBackdrop（8ab572a）同口径：在 [0, 吸顶偏移) 铺一层页面底色，位于 pagingView
    // 之上、FAB 之下。静止态那条带里只有页头透明的顶部空白，这层看不出来；收拢过程中名片在栏的
    // 下沿被干净地切掉。帖子列表永远从吸顶栏下面开始，不会进这条带。
    // 保持可交互：被盖住的关注/签到不能被「隐形地」点到。
    // 以后谁把 pagingView 提到最前，或让列表内容通栏穿到栏下面，必须同时拿掉这一层。
    let backdrop = UIView()
    backdrop.backgroundColor = feedBackgroundColor
    backdrop.isUserInteractionEnabled = true
    view.insertSubview(backdrop, aboveSubview: pagingView)
    pagingBandBackdrop = backdrop
    pagingView.mainTableView.backgroundColor = feedBackgroundColor
    pagingView.backgroundColor = feedBackgroundColor
    pagingView.mainTableView.showsVerticalScrollIndicator = false
    // 吸顶栏回调：底部胶囊点按 → 程序化切页（与横滑共用同一入口）。
    boardsBar.onSelect = { [weak self] index in
      self?.switchBoard(to: index, animated: true)
    }
    let header = TiebaForumHeaderView(spec: headerSpec())
    header.onAction = { [weak self] action, payload in
      self?.handleHeaderAction(action, payload)
    }
    header.applyPalette(currentPalette)
    pagingHeader = header
    pagingHeaderHost = TiebaForumPagingHeaderHost(header: header)
    // 先定吸顶偏移 / 顶部空白 / 底色层高度，再让 JX 建页头容器（reloadData 里取页头高）。
    applyInsets()
    let width = max(view.bounds.width, 1)
    lastPagingHeaderHeight = pagingHeaderHeight(forWidth: width)
    lastPagingCardHeight = pagingCardHeight(forWidth: width)
    pagingView.defaultSelectedIndex = currentTab
    pagingView.reloadData()
    // reloadData 新建的板块列表也要补上内边距。
    applyInsets()
    applyPalette()
    stateView.isHidden = true
    removeStateHeader()
    pagingView.isHidden = false
    boardsBar.isHidden = false
    view.setNeedsLayout()
  }

  /// 吧名片高（不含顶部空白）。
  func pagingCardHeight(forWidth width: CGFloat) -> Int {
    guard let pagingHeader else { return 0 }
    return Int(ceil(pagingHeader.headerHeight(forWidth: width)))
  }

  /// 页头总高含顶部空白：JX 的收拢上限 = 总高 − 吸顶偏移 = 吧名片高，恒为正。
  func pagingHeaderHeight(forWidth width: CGFloat) -> Int {
    guard pagingHeader != nil else { return 0 }
    return pagingCardHeight(forWidth: width) + pagingTopInset
  }

  /// 完全收拢时整张名片都在底色层后面：对 VoiceOver / UI 测试也一并隐藏，
  /// 否则焦点会落到看不见的关注钮/简介上。收拢到一半时，只隐藏已经滑到底色层后面的那些。
  func updatePagingHeaderAccessibility() {
    guard pagingBuilt, let host = pagingHeaderHost else { return }
    let maxTravel = CGFloat(lastPagingCardHeight)
    let travel = pagingView.mainTableView.contentOffset.y
    let collapsed = maxTravel > 0 && travel >= maxTravel - 1
    if host.accessibilityElementsHidden != collapsed { host.accessibilityElementsHidden = collapsed }
    guard !collapsed else { return }
    host.hideCoveredElements(above: travel > 0 ? travel + CGFloat(pagingTopInset) : nil)
  }

  /// 切板块：同步吸顶栏/页头，程序化横滑到目标子页；已加载过的板块保留数据与滚动位置。
  func switchBoard(to index: Int, animated: Bool) {
    guard pagingBuilt, !boards.isEmpty else { return }
    let index = boards.indices.contains(index) ? index : 0
    let container = pagingView.listContainerView
    if index != currentTab {
      currentTab = index
      lastWarmupRange = nil
      _ = boardList(at: index)
      container.didClickSelectedItem(at: index)
      let width = container.scrollView.bounds.width
      if width > 0 {
        container.scrollView.setContentOffset(
          CGPoint(x: CGFloat(index) * width, y: 0),
          animated: animated && !TiebaReduceMotion.isEnabled
        )
      }
      updateHeader()
      boardsBar.setSelected(index, animated: animated)
    } else {
      boardsBar.setSelected(index, animated: false)
    }
    loadBoardIfNeeded(index)
    // 已有数据的板块不会重拉：在这里按新的当前板块重算提示（旧的失败 / 空态不能盖在帖子上）。
    refreshBoardState(index)
  }

  /// 横滑落位（JXPagingListContainerView 回调 listDidAppear）：同步选中态并补首次加载。
  func handleBoardDidAppear(_ index: Int) {
    guard pagingBuilt else { return }
    // 分页器可能先于板块表更新回调（索引来自它的 numberOfLists 快照）；
    // 越界一律落回 0 号板块，绝不把越界 tab 写进 currentTab。
    let index = boards.indices.contains(index) ? index : 0
    guard boards.indices.contains(index) else { return }
    if index != currentTab {
      currentTab = index
      lastWarmupRange = nil
      _ = boardList(at: index)
      updateHeader()
      boardsBar.setSelected(index, animated: false)
    }
    loadBoardIfNeeded(index)
    refreshBoardState(index)
  }

  func loadBoardIfNeeded(_ index: Int) {
    guard index == currentTab, boards.indices.contains(index) else { return }
    republishIfStale()
    guard inFlightLoads[index] == nil else { return }
    if var pending = pendingBoardPages.removeValue(forKey: index) {
      if pending.key == loadKey(tab: index, page: pending.key.page) {
        // 名片还缺当前账号的状态时可以补齐；否则保留最新的关注、签到状态。
        if !needsAccountState { pending.result.card = nil }
        apply(pending.result, tab: index, page: pending.key.page, mark: pending.mark)
        continueLoading(index)
        return
      }
      // 换过账号，暂存的下一页不能用了：收起它留下的转圈，触底时重新请求。
      if pending.key.page > 1 {
        boardLists[index]?.content.footerState = hasMores[index] ? .more : .none
      }
    }
    guard buckets[index].isEmpty, !loadedBoards.contains(index) else {
      continueLoading(index)
      return
    }
    load(tab: index, page: 1)
  }

  /// 页头已收拢时，列表顶部继续下拉 → 把 mainTableView 同步回拉，恢复吧头（下限 0 即展开静止态）。
  /// 只是兜底：正常的回拉展开由 JXPagingListRefreshView + 主表同时识别的拖动手势原生完成。
  func pullBackPagingHeader(from scrollView: UIScrollView, boardIndex: Int) {
    guard boardIndex == currentTab else { return }
    let main = pagingView.mainTableView
    // 主表的拖动手势与列表的同时识别（JXPagingMainTableView）：主表正在被拖时它自己就在原生
    // 展开页头，这里再搬一次就是双倍位移。只在主表没被拖的时候兜底（例如横滑分页期间
    // JX 关掉了主表滚动）。
    guard !main.isDragging else { return }
    let pull = -scrollView.contentOffset.y - scrollView.adjustedContentInset.top
    guard pull > 1, main.contentOffset.y > 0 else { return }
    let restored = max(0, main.contentOffset.y - pull)
    main.contentOffset.y = restored
    scrollView.contentOffset.y = -scrollView.adjustedContentInset.top
  }
}

// MARK: - F-A：JXPagingView 代理

extension TiebaForumViewController: JXPagingViewDelegate {
  func tableHeaderViewHeight(in pagingView: JXPagingView) -> Int {
    pagingHeaderHeight(forWidth: max(view.bounds.width, 1))
  }

  func tableHeaderView(in pagingView: JXPagingView) -> UIView {
    // JX init 时那一次调用拿到的仍是占位视图：外壳还没建、高度为 0。
    pagingHeaderHost ?? UIView()
  }

  func heightForPinSectionHeader(in pagingView: JXPagingView) -> Int {
    Int(TiebaForumBoardsBarView.barHeight.rounded())
  }

  func viewForPinSectionHeader(in pagingView: JXPagingView) -> UIView {
    boardsBar
  }

  func numberOfLists(in pagingView: JXPagingView) -> Int {
    // 兜底：分页器内部按 numberOfLists 建子页与索引，0 会让它的容器在首次
    // reloadData 时拿不到任何 list（内部断言/索引越界）。板块表恒有服务端或回退三档，
    // 这里再兜一次，防 bootstrap 竞态下 boards 短暂为空。
    max(boards.count, 1)
  }

  func pagingView(_ pagingView: JXPagingView, initListAtIndex index: Int) -> JXPagingViewListViewDelegate {
    boardList(at: index)
  }

  func pagingView(_ pagingView: JXPagingView, mainTableViewDidScroll scrollView: UIScrollView) {
    // 主表偏移 = 吧名片滑进栏下的距离（静止 0，收拢 = 名片高）。这里只用它同步名片的无障碍
    // 可见性；遮挡由静态的 pagingBandBackdrop 负责，FAB 仍由子列表滚动驱动。
    updatePagingHeaderAccessibility()
  }
}
