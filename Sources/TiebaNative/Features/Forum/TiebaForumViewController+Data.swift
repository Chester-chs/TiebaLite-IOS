// 吧页数据面：加载/刷新/翻页、行缓存与派发、列表头 spec（原 TiebaForumViewController.swift
// 拆分而来，函数体逐字节搬运，仅把 private 放宽为 internal，行为不变）。
import UIKit

extension TiebaForumViewController {
  // MARK: - 数据

  /// 板块 → (sort_type, isGood, timeType)。
  /// 回退三档与改造前逐字一致：热门/精品走吧默认列表 -1，最新用用户排序；
  /// 服务端板块用 endpoint 自带的 sortType（通用 tab 的排序来自 navTabInfo/sortMenu）。
  func semantics(_ tab: Int) -> (sort: Int, isGood: Bool, timeType: String) {
    guard boards.indices.contains(tab) else { return (-1, false, "last") }
    // 给这个板块单独选过排序就用选的，没选过跟随设置里的默认排序。
    let chosen = boardSorts[tab]
    switch boards[tab].endpoint {
    case .frsPage(let sort, let isGood):
      let byCreate = (chosen ?? sortType) == 1
      let timeType = boards[tab].kind == .hot ? "last" : (byCreate ? "create" : "last")
      // 「最新」跟随用户排序（0 = 按回复、1 = 按发帖，与 nav_tab_info 的 sort_menu 同值）。
      // 原先这里恒返回板块自带的 0：选了「按发帖时间」只换了显示的时间，请求和顺序都没变。
      let effective = boards[tab].kind == .latest && byCreate ? 1 : Int(sort)
      return (effective, isGood, timeType)
    case .generalTab(_, _, _, _, let sort):
      let effective = chosen ?? (sortType == 1 ? 1 : Int(sort))
      return (effective, false, effective == 1 ? "create" : "last")
    }
  }

  /// 只有排序、分类等请求条件改变才作废该板块的请求。普通切换可以继续等原请求。
  func invalidateInFlight(tab: Int) {
    inFlightLoads[tab] = nil
    pendingBoardPages[tab] = nil
    loadedBoards.remove(tab)
    boardErrors[tab] = nil
    boardsToRefresh.remove(tab)
    boardsToAutoFill.remove(tab)
    stalledPages[tab] = nil
    boardLists[tab]?.endRefreshing()
  }

  /// 账号、排序或分类变了：这个板块已有的帖子和在途请求一起作废，等重新加载。
  func resetBoard(_ tab: Int) {
    invalidateInFlight(tab: tab)
    buckets[tab] = []
    pages[tab] = 1
    hasMores[tab] = true
    rowInputsVersion += 1
    publishedRows[tab] = nil
    landedInputs[tab] = nil
    boardsNeedingLayout.remove(tab)
    // 屏幕上的旧帖也要撤下来，否则会一直垫在「正在加载」下面。
    drivers[tab]?.publishTypedFeed(
      fresh: true,
      onLanded: { [weak self] in self?.landedInputs[tab] = [] },
      makeInputs: { [] }
    )
  }

  func loadKey(tab: Int, page: Int) -> LoadKey {
    LoadKey(
      page: page,
      sort: semantics(tab).sort,
      classifyId: boards[tab].supportsClassify ? classifyId : nil,
      uid: TiebaSession.activeUid
    )
  }

  /// `userRefresh`：用户下拉或点刷新按钮，成败都要有提示。
  /// `revalidating`：首屏先用了旧缓存，后台补一次网络；失败不打扰，用户已经往下看时也不换掉整页。
  func load(tab: Int, page: Int, userRefresh: Bool = false, revalidating: Bool = false) {
    guard !forumName.isEmpty else {
      showState(.error("缺少吧名"))
      return
    }
    guard boards.indices.contains(tab) else { return }
    let key = loadKey(tab: tab, page: page)
    guard inFlightLoads[tab]?.key != key else {
      // 同一请求已经在路上：转圈留着等它，收尾时按用户刷新给提示。
      if userRefresh { inFlightLoads[tab]?.userRefresh = true }
      return
    }
    let board = boards[tab]
    // 刚换过账号也直接走网络：先给缓存的话，新结果到时登录页往往还没收起，列表就不会再换了。
    let skipsCache = userRefresh || revalidating || (card != nil && needsAccountState)
    loadSeq += 1
    let seq = loadSeq
    let mark = LoadMark(likes: likeSubmitter.mark, card: cardRevision)
    inFlightLoads[tab] = (key, seq, userRefresh)
    pendingBoardPages[tab] = nil
    boardsToAutoFill.remove(tab)
    if page == 1 {
      boardsToRefresh.remove(tab)
      boardErrors[tab] = nil
      // 刷新可以取代尚未结束的翻页，不能留下旧页脚的转圈。
      boardLists[tab]?.content.footerState = buckets[tab].isEmpty
        ? .loading : (hasMores[tab] ? .more : .none)
      // 通用板块的结果里没有名片：换号后（或上次没取到）单独补一次。
      if needsAccountState, board.kind == .server { reloadCard() }
    } else {
      boardLists[tab]?.content.footerState = .loading
    }
    refreshBoardState(tab)
    Task { @MainActor in
      defer {
        // 同一板块已经换了排序、分类或刷新时，旧请求不能清掉新请求的标记和提示。
        if self.inFlightLoads[tab]?.seq == seq {
          self.inFlightLoads[tab] = nil
          if page == 1 { self.boardLists[tab]?.endRefreshing() }
          self.continueLoading(tab)
          self.refreshBoardState(tab)
        }
      }
      do {
        var result = try await TiebaForumBoardAPI.page(
          board: board,
          forumName: self.forumName,
          forumId: self.card?.forumId ?? self.routeForumId,
          page: page,
          sortType: key.sort,
          classifyId: key.classifyId,
          refresh: skipsCache
        )
        guard let current = self.inFlightLoads[tab], current.seq == seq else { return }
        guard key.uid == TiebaSession.activeUid else {
          self.discardAfterAccountChange(tab: tab, page: page, userRefresh: current.userRefresh)
          return
        }
        if page == 1, result.isFromCache, !self.buckets[tab].isEmpty {
          // 断网时退回来的旧缓存：不顶掉正在看的内容，也不能当成刷新成功。
          if current.userRefresh { self.showRefreshFailure(tab) }
          return
        }
        guard tab == self.currentTab else {
          if revalidating {
            // 切回来时再补，那时才知道用户看到哪了。
            self.boardsToRefresh.insert(tab)
          } else {
            // 置顶帖跨板块共用，离屏回包不能改动正在展示的行索引。
            self.pendingBoardPages[tab] = (key, mark, result)
          }
          return
        }
        var keepsRows = false
        if revalidating, !current.userRefresh {
          // 进吧时刚取过名片，这期间用户可能已经点了关注或签到，不用这份再盖一遍。
          if !self.needsAccountState, !self.cardIsFromCache { result.card = nil }
          // 往下看了，或正开着菜单、看图时，不换掉脚下的列表；一条都没有时没什么可留。
          keepsRows = !self.buckets[tab].isEmpty
            && (self.pages[tab] > 1 || self.presentedViewController != nil
              || self.boardLists[tab]?.content.isAtTop != true)
        }
        self.apply(result, tab: tab, page: page, mark: mark, keepsRows: keepsRows)
        guard current.userRefresh else { return }
        if !result.isFromCache {
          TiebaSceneHaptics.fire("toggle")
        } else if userRefresh {
          self.showRefreshFailure(tab)
        } else {
          // 首屏还在路上时用户就下拉了，先到的是旧缓存：再请求一次新的。
          self.boardsToRefresh.insert(tab)
        }
      } catch {
        guard let current = self.inFlightLoads[tab], current.seq == seq else { return }
        guard key.uid == TiebaSession.activeUid else {
          self.discardAfterAccountChange(tab: tab, page: page, userRefresh: current.userRefresh)
          return
        }
        if page == 1, self.buckets[tab].isEmpty {
          self.recordVisitIfNeeded()
          let message = self.message(from: error)
          if tab == self.currentTab { self.showState(.error(message)) }
          self.boardErrors[tab] = message
          TiebaCrashRecorder.breadcrumb(
            "吧页「\(self.boardTitle(tab))」加载失败（\(TiebaForumViewController.errorTag(error))）")
        } else if page > 1 {
          self.boardLists[tab]?.content.footerState = .retry
          if tab == self.currentTab { TiebaStatusPill.shared.show(message: "加载失败", style: .error) }
        } else if current.userRefresh {
          self.showRefreshFailure(tab)
        }
      }
    }
  }

  func showRefreshFailure(_ tab: Int) {
    guard tab == currentTab else { return }
    TiebaSceneHaptics.fire("action-fail")
    TiebaStatusPill.shared.show(message: "刷新失败，请稍后重试", style: .error)
  }

  /// 请求途中换了账号：关注、签到、点赞状态都是旧账号的，结果整份不用，留下重试入口。
  func discardAfterAccountChange(tab: Int, page: Int, userRefresh: Bool) {
    if page > 1 {
      boardLists[tab]?.content.footerState = .retry
    } else if buckets[tab].isEmpty {
      boardErrors[tab] = "账号已切换，请重新加载"
      boardLists[tab]?.content.footerState = .retry
    } else if userRefresh {
      showRefreshFailure(tab)
    }
  }

  // MARK: - 账号

  /// 名片里还没有当前账号的关注、签到状态：刚换过账号，或一直没取到名片。
  var needsAccountState: Bool { card?.signDay.isEmpty ?? true }

  /// 记下 `epoch` 时的账号是不是还在用。写操作发出前、结果回来后各核对一次。
  func isCurrentAccount(_ epoch: Int) -> Bool {
    epoch == accountEpoch && accountUid == TiebaSession.activeUid
  }

  /// 登录、换号、登出后，本页的关注、签到、点赞状态和在途操作都是旧账号的：全部清掉，当前板块
  /// 马上重新加载，其余板块切过去时再加载。登录成功会连发几条会话通知，账号没变就不动。
  func reloadIfAccountChanged() {
    let uid = TiebaSession.activeUid
    guard uid != accountUid else { return }
    accountUid = uid
    accountEpoch += 1
    // 板块表还没到：进吧的请求回来发现换了账号，会自己按新账号重来。
    guard pagingBuilt else { return }
    card = card?.withoutAccountState()
    isSubmittingSign = false
    isSubmittingFollow = false
    for tab in boards.indices { resetBoard(tab) }
    updateHeader()
    load(tab: currentTab, page: 1)
  }

  /// 单独取一次名片。失败不提示，下次刷新板块时会再取。
  func reloadCard() {
    let epoch = accountEpoch
    Task { @MainActor in
      guard let snapshot = try? await TiebaForumBoardAPI.bootstrap(forumName: self.forumName),
        self.isCurrentAccount(epoch), self.needsAccountState, let card = snapshot.card
      else { return }
      self.card = card
      self.cardIsFromCache = false
      self.updateHeader()
    }
  }

  /// 一个请求收尾后（或切回板块时）看要不要接着拉：先补旧缓存首屏，再补没有可看帖子的页。
  func continueLoading(_ tab: Int) {
    guard tab == currentTab, inFlightLoads[tab] == nil else { return }
    if boardsToRefresh.remove(tab) != nil {
      load(tab: tab, page: 1, revalidating: true)
    } else if boardsToAutoFill.remove(tab) != nil {
      loadMore(auto: true)
    }
  }

  /// 能看的帖子都没了（刚屏蔽了人，或离开期间改了过滤条件）：空列表不会再报触底，后面还有就接着拉。
  /// 有请求在途时不用管，它落地时会自己判断。
  func fillIfEmptied() {
    let tab = currentTab
    guard loadedBoards.contains(tab), inFlightLoads[tab] == nil, makeTypedInputs().isEmpty else { return }
    noteVisibleProgress(tab: tab, gained: false)
    continueLoading(tab)
  }

  /// `mark`：发请求前的记号，之后才点的赞、关注和签到以本机为准。
  /// `keepsRows`：只更新吧名片，帖子列表不动，有新帖时提示一句。
  func apply(_ result: TiebaForumFeedPage, tab: Int, page: Int, mark: LoadMark, keepsRows: Bool = false) {
    // 旧缓存里的名片不能盖掉已经拿到的关注、签到状态。
    if var card = result.card, !result.isFromCache || needsAccountState {
      if result.isFromCache,
        let followed = TiebaFollowedForums.confirmedFollow(forumId: card.forumId)
      {
        card.isLike = followed
      }
      if let current = self.card, !needsAccountState,
        mark.card != cardRevision || isSubmittingFollow || isSubmittingSign
      {
        self.card = card.keepingAccountState(of: current)
      } else {
        self.card = card
      }
      cardIsFromCache = result.isFromCache
      if !card.tbs.isEmpty { TiebaBackgroundSnapshot.shared.tbs = card.tbs }
      if !result.classifies.isEmpty { classifies = result.classifies }
    }
    if keepsRows {
      updateHeader()
      let known = Set(buckets[tab].map(\.id))
      if result.threads.contains(where: { !known.contains($0.id) }) {
        TiebaStatusPill.shared.show(message: "有新内容，下拉可刷新", style: .info)
      }
      return
    }
    let visibleBefore = page == 1 ? 0 : makeTypedInputs().count
    var threads = result.threads
    likeSubmitter.reconcile(
      &threads, since: result.isFromCache ? 0 : mark.likes, fetchedAt: result.cachedAt)
    rowInputsVersion += 1
    if page == 1 {
      buckets[tab] = threads
      pages[tab] = 1
      loadedBoards.insert(tab)
      boardErrors[tab] = nil
      stalledPages[tab] = nil
      if result.needsRefresh { boardsToRefresh.insert(tab) }
      // 行换了，列表会自己重新判断触底；一点没变才要保留请求期间的那次触底。
      if makeTypedInputs() != publishedRows[tab]?.inputs { boardsToAutoFill.remove(tab) }
    } else {
      buckets[tab] = Self.appendingNewThreads(threads, to: buckets[tab])
      pages[tab] = page
    }
    hasMores[tab] = result.hasMore
    noteVisibleProgress(tab: tab, gained: makeTypedInputs().count > visibleBefore)
    boardLists[tab]?.content.footerState = hasMores[tab] ? .more : .none
    recordVisitIfNeeded()
    updateHeader()
    refreshMoreMenu()
    if makeTypedInputs().isEmpty {
      publish(fresh: page == 1)
      // 分页就绪后空态不再全屏盖住吧头/吸顶栏（板块可继续切）。
      if !pagingBuilt { showState(.empty) }
    } else {
      // 分页只看同页键重推（pageSeq 只在刷新/切 tab 的 fresh 发布里动），
      // 否则每次加载更多都换页键整页重测。
      publish(fresh: page == 1)
      showList()
    }
    if page == 1 {
      // 足迹只记板块名和条数（不记吧名）：用户反馈「吧里没帖子」时能看出是接口没给还是被过滤。
      if result.threads.isEmpty {
        TiebaCrashRecorder.breadcrumb("吧页「\(boardTitle(tab))」首屏 0 条")
      } else if tab == currentTab, makeTypedInputs().isEmpty {
        TiebaCrashRecorder.breadcrumb(
          "吧页「\(boardTitle(tab))」首屏 \(result.threads.count) 条全被过滤")
      }
    }
  }

  /// 两次翻页之间有人回帖，上一页的帖子会被顶到下一页再给一次：按 id 去重后接到末尾。
  static func appendingNewThreads(
    _ incoming: [TiebaTypedFeedItem], to existing: [TiebaTypedFeedItem]
  ) -> [TiebaTypedFeedItem] {
    var seen = Set(existing.map(\.id))
    return existing + incoming.filter { $0.id.isEmpty || seen.insert($0.id).inserted }
  }

  /// 自动补页的连续上限：过滤条件太严时不能一直请求下去。
  static let maxAutoFillPages = 3

  /// 这一页没带来可看的帖子（全被过滤或全是重复）时，列表行数不变、不会再触底，要自己接着拉。
  func noteVisibleProgress(tab: Int, gained: Bool) {
    guard !gained, hasMores[tab] else {
      stalledPages[tab] = nil
      return
    }
    let stalled = (stalledPages[tab] ?? 0) + 1
    stalledPages[tab] = stalled
    if stalled <= Self.maxAutoFillPages { boardsToAutoFill.insert(tab) }
  }

  /// 板块提示层的唯一入口：按「在拉 / 失败 / 已落地」和可看行数决定挂什么。会让行或加载状态
  /// 变化的地方（发布行、请求开始与收尾、切板块、子页创建）都调它，提示不会和列表内容对不上。
  /// 以前分页就绪后这三种情况都是同一片空白：列表一条没有时页脚（转圈 / 重试）不显示。
  func refreshBoardState(_ tab: Int) {
    guard boards.indices.contains(tab), buckets.indices.contains(tab),
      let list = boardLists[tab]
    else { return }
    // 离屏请求继续完成，但不在下一页背后挂空态。切回时按最新状态重新显示。
    guard tab == currentTab else {
      list.hideListState()
      return
    }
    let bucketIsEmpty = buckets[tab].isEmpty
    if bucketIsEmpty, inFlightLoads[tab]?.key.page == 1 {
      list.showLoadingState()
      return
    }
    if bucketIsEmpty, let message = boardErrors[tab] {
      list.showListState(
        TiebaContentUnavailable.error(message) { [weak self] in self?.retryBoard(tab) },
        key: "error:\(message)"
      )
      return
    }
    // 可看行只能按当前板块算（makeTypedInputs 只认 currentTab）；后台板块切过来时会再算一次。
    guard loadedBoards.contains(tab), makeTypedInputs().isEmpty else {
      list.hideListState()
      return
    }
    // 已到的页全被过滤，后面的页还在拉。
    if inFlightLoads[tab] != nil {
      list.showLoadingState()
      return
    }
    if bucketIsEmpty, hasMores[tab] {
      // 已到的几页全是广告，或最后一条刚被屏蔽：后面还有帖子，不能只给「刷新」又回到第 1 页。
      list.showListState(
        TiebaContentUnavailable.empty(
          image: "tray",
          text: "已加载的几页没有可看的帖子",
          secondaryText: "后面还有，可以接着往下加载",
          buttonTitle: "继续加载",
          buttonImage: "arrow.down"
        ) { [weak self] in self?.loadMore() },
        key: "empty-more"
      )
    } else if bucketIsEmpty {
      list.showListState(
        TiebaContentUnavailable.empty(
          image: "tray",
          text: "这个板块暂时没有帖子",
          secondaryText: "可以刷新一下，或换个板块看看",
          buttonTitle: "刷新",
          buttonImage: "arrow.clockwise"
        ) { [weak self] in self?.retryBoard(tab) },
        key: "empty"
      )
    } else {
      let hasMore = hasMores[tab]
      var onButton: (() -> Void)?
      if hasMore { onButton = { [weak self] in self?.loadMore() } }
      list.showListState(
        TiebaContentUnavailable.empty(
          image: "line.3.horizontal.decrease.circle",
          text: hasMore ? "已加载的帖子都被过滤掉了" : "这一页的帖子都被过滤掉了",
          secondaryText: "在 设置 → 内容过滤 里可以调整门槛和屏蔽词",
          buttonTitle: hasMore ? "继续加载" : nil,
          buttonImage: hasMore ? "arrow.down" : nil,
          onButton: onButton
        ),
        key: hasMore ? "filtered-more" : "filtered"
      )
    }
  }

  /// 提示层上的「刷新 / 重试」：清掉错误、重拉这一板块首屏（同一请求在途就等它）。
  func retryBoard(_ tab: Int) {
    guard boards.indices.contains(tab) else { return }
    boardErrors[tab] = nil
    load(tab: tab, page: 1)
    refreshBoardState(tab)
  }

  func boardTitle(_ tab: Int) -> String {
    boards.indices.contains(tab) ? boards[tab].title : "?"
  }

  /// 足迹里只记错误类型与错误码，不记文案（系统网络错误的描述里可能带请求地址）。
  static func errorTag(_ error: Error) -> String {
    if let apiError = error as? TiebaForumAPIError {
      switch apiError {
      case .api(let code, _): return "接口错误码 \(code)"
      case .http(let status): return "HTTP \(status)"
      case .invalidResponse: return "响应无法解析"
      case .invalidURL: return "地址无效"
      }
    }
    if let urlError = error as? URLError { return "网络错误 \(urlError.errorCode)" }
    let nsError = error as NSError
    return "\(nsError.domain) \(nsError.code)"
  }

  /// `auto`：不是用户动作引起的（自动补页、内容不足一屏时的触底），受连续空页上限约束。
  func loadMore(auto: Bool = false) {
    let tab = currentTab
    // 看首屏到了没有，不看有没有帖子：首屏可能全是广告，要能接着往后拉。
    guard boards.indices.contains(tab),
      pendingBoardPages[tab] == nil, hasMores[tab], loadedBoards.contains(tab)
    else { return }
    if auto {
      guard (stalledPages[tab] ?? 0) <= Self.maxAutoFillPages else { return }
    } else {
      stalledPages[tab] = nil
    }
    if let current = inFlightLoads[tab] {
      // 首屏还在刷新时滑到了底：列表不会再报一次触底，记下来等它收尾再翻页。
      if current.key.page == 1 { boardsToAutoFill.insert(tab) }
      return
    }
    load(tab: tab, page: pages[tab] + 1)
  }

  // MARK: - 行数据

  /// 置顶帖跨桶按 id 去重（原 topThreads：热门/最新/精品都可能带同一批）。
  func pinnedThreads() -> [TiebaTypedFeedItem] {
    var seen = Set<String>()
    var result: [TiebaTypedFeedItem] = []
    for bucket in buckets {
      for thread in bucket where thread.isTop {
        guard !thread.id.isEmpty, seen.insert(thread.id).inserted else { continue }
        result.append(thread)
      }
    }
    return result
  }

  /// 行派发的输入版本串（板块/偏好/屏蔽表/字号/网格开关都会让它变）。
  func rowVersionString() -> String {
    let options = TiebaTypedFeedRowOptions.current(closeMenuOptions: ["dislike", "block"])
    return "\(currentTab)|\(rowInputsVersion)|\(options.alignsContent)|\(TiebaBlockStore.changeVersion)|\(options.hideMedia)|\(options.showIpLocation)|\(options.imageGridLayout)|\(options.fontScale)|\(options.showBothUsername)|\(options.timestampStyle)|\(TiebaQualityFilter.revision())|\(usesFeedCards)"
  }

  func makeTypedInputs() -> [TiebaTypedFeedRowInput] {
    let version = rowVersionString()
    if let cached = rowCache, cached.version == version { return cached.inputs }
    if let published = publishedRows[currentTab], published.version == version { return published.inputs }
    let options = TiebaTypedFeedRowOptions.current(
      closeMenuOptions: ["dislike", "block"],
      imageContextMenu: true,
      cardContextMenu: true,
      useCardLayout: usesFeedCards
    )
    let blockFilter = TiebaPostBlockFilter.load()
    // 「应用到吧内列表」打开时才按质量门槛过滤；屏蔽的吧不在吧内生效（进了这个吧就是想看它）。
    let quality = TiebaQualityFilter.appliesToForum ? TiebaQualityFilter.load() : TiebaQualityFilter()
    let timeType = semantics(currentTab).timeType
    var inputs: [TiebaTypedFeedRowInput] = []
    inputs.reserveCapacity(buckets[currentTab].count + 4)

    @inline(__always) func appendIfVisible(_ thread: TiebaTypedFeedItem, timeType: String) {
      if quality.hasThresholds, !quality.meetsThresholds(TiebaQualityFacts(thread)) { return }
      if !blockFilter.isEmpty {
        let text = "\(thread.title) \(thread.abstractText)"
        if blockFilter.isContentBlocked(text) { return }
      }
      if !blockFilter.users.isEmpty,
         blockFilter.isUserBlocked(uid: thread.authorId, name: thread.authorName) {
        return
      }
      inputs.append(TiebaTypedFeedRowInput(
        item: thread,
        options: options,
        expanded: expandedIds.contains(thread.id),
        timeType: timeType,
        flushContent: true
      ))
    }

    for thread in pinnedThreads() {
      appendIfVisible(thread, timeType: "last")
    }
    for thread in buckets[currentTab] where !thread.isTop {
      appendIfVisible(thread, timeType: timeType)
    }
    rowCache = (version, inputs)
    return inputs
  }

  func publish(fresh: Bool) {
    let tab = currentTab
    boardsNeedingLayout.remove(tab)
    let inputs = makeTypedInputs()
    publishedRows[tab] = (rowVersionString(), inputs)
    // 一行都没有就按整页更换处理，列表直接清空。
    driver(for: tab).publishTypedFeed(
      fresh: fresh || inputs.isEmpty,
      onLanded: { [weak self] in self?.landedInputs[tab] = inputs },
      makeInputs: { inputs }
    )
    // 行集合变了（新数据、屏蔽/不感兴趣、过滤设置、字号……）：提示层跟着重算。
    refreshBoardState(tab)
  }

  /// 屏蔽、过滤条件、显示设置或别的板块带来的置顶帖变了，当前板块就重新发布；算出来的行
  /// 其实没变时只记下新版本，不重排。
  func republishIfStale() {
    guard pagingBuilt else { return }
    let tab = currentTab
    if boardsNeedingLayout.contains(tab) {
      publish(fresh: true)
      fillIfEmptied()
      return
    }
    guard let published = publishedRows[tab] else { return }
    let version = rowVersionString()
    guard published.version != version else { return }
    let inputs = makeTypedInputs()
    if inputs == published.inputs {
      publishedRows[tab] = (version, inputs)
    } else {
      publish(fresh: false)
      fillIfEmptied()
    }
  }

  /// 字号、内容对齐这类设置会改变每一行的高度：当前板块马上重排，其余板块切回时再排。
  func republishAfterLayoutChange() {
    guard pagingBuilt else { return }
    boardsNeedingLayout.formUnion(loadedBoards)
    publish(fresh: true)
  }

  /// 点击/菜单/看图/预热路径的读取口：当前板块屏幕上正显示的那份行。
  func cachedInputs() -> [TiebaTypedFeedRowInput] {
    landedInputs[currentTab] ?? []
  }

  // MARK: - 列表头

  func headerSpec() -> [String: Any] {
    syncSignState()
    var spec: [String: Any] = [
      "kind": "forum",
      "forumName": forumName,
      "tab": currentTab,
      "loggedIn": isLoggedIn,
      "sortType": boardSorts[currentTab] ?? sortType,
      "hasClassifies": !classifies.isEmpty,
      // 分页就绪：分段换成吸顶板块栏，排序和精品分类在「更多」菜单里，吧头只留吧名片。
      "hideBoardRows": pagingBuilt,
    ]
    if let card {
      var cardSpec: [String: Any] = [
        "name": card.name.isEmpty ? forumName : card.name,
        "avatar": card.avatar,
        "memberCount": card.memberCount,
        "threadCount": card.threadCount,
        "isLike": card.isLike,
        "isSignIn": card.isSignIn,
        "contSignNum": card.contSignNum,
        "intro": card.intro,
        "curScore": card.curScore,
        "levelupScore": card.levelupScore,
      ]
      if card.levelId > 0 { cardSpec["levelId"] = card.levelId }
      spec["card"] = cardSpec
    }
    if let label = selectedClassifyLabel { spec["classifyLabel"] = label }
    return spec
  }

  var selectedClassifyLabel: String? {
    guard let classifyId else { return nil }
    return classifies.first { $0.id == classifyId }?.name
  }

  /// 吧名片状态变化（关注/签到/等级）：只刷页头，不动列表行。
  func updateHeader() {
    let spec = headerSpec()
    pagingHeader?.update(spec: spec)
    stateHeader?.update(spec: spec)
    // 页头高可能随字段变化（会员数/等级文案/等级徽章），重新量一次。
    lastPagingHeaderHeight = -1
    view.setNeedsLayout()
    refreshMoreMenu()
  }
}
