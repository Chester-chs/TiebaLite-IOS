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
    switch boards[tab].endpoint {
    case .frsPage(let sort, let isGood):
      let timeType = boards[tab].kind == .hot ? "last" : (sortType == 1 ? "create" : "last")
      // 「最新」跟随用户排序（0 = 按回复、1 = 按发帖，与 nav_tab_info 的 sort_menu 同值）。
      // 原先这里恒返回板块自带的 0：选了「按发帖时间」只换了显示的时间，请求和顺序都没变。
      let effective = boards[tab].kind == .latest && sortType == 1 ? 1 : Int(sort)
      return (effective, isGood, timeType)
    case .generalTab(_, _, _, _, let sort):
      let effective = sortType == 1 ? 1 : Int(sort)
      return (effective, false, effective == 1 ? "create" : "last")
    }
  }

  /// 切排序/分类、或快速切回还没加载完的 tab：旧语义的在途请求若还挂在去重集合里，
  /// 会把新语义请求静默挡掉（旧回包又会被新一次 load 的 loadSeq 自增作废 ⇒ 列表空转）。
  /// 这里先把该 tab 的在途键摘掉，让新请求照发；旧回包是否落地仍只由 loadSeq 判断。
  func invalidateInFlight(tab: Int) {
    inFlightLoads = inFlightLoads.filter { $0.tab != tab }
  }

  func load(tab: Int, page: Int) {
    guard !forumName.isEmpty else {
      showState(.error("缺少吧名"))
      return
    }
    // 同语义已有在途请求就别再发：连点刷新/切分段回来时原来会整串重发，
    // 只有 loadSeq 在事后丢旧响应（网络与解析白做一遍）。旧响应仍由 loadSeq 兜底。
    // 切排序/分类走另一条语义键 ⇒ 新请求照发，旧的在途响应被这里的 loadSeq 自增作废
    //（不再像旧实现那样被去重守卫静默丢弃、让旧语义结果占着列表）；切排序/分类/切 tab 的
    // 入口还会先 invalidateInFlight(tab:) 摘掉旧语义键，快速来回切时也不会被旧键挡住。
    guard boards.indices.contains(tab) else { return }
    let semantics = self.semantics(tab)
    let classify = boards[tab].supportsClassify ? classifyId : nil
    let loadKey = LoadKey(tab: tab, page: page, sort: semantics.sort, classifyId: classify)
    guard !inFlightLoads.contains(loadKey) else {
      boardLists[tab]?.endRefreshing()
      return
    }
    inFlightLoads.insert(loadKey)
    loadSeq += 1
    let seq = loadSeq
    latestLoadSeq[tab] = seq
    if page == 1, buckets[tab].isEmpty {
      loadingBoards.insert(tab)
      boardErrors[tab] = nil
      if tab == currentTab { boardLists[tab]?.content.footerState = .loading }
      // 列表还一条没有时页脚不显示，转圈挂在板块提示层上（见 refreshBoardState）。
      refreshBoardState(tab)
    }
    Task { @MainActor in
      // 回包作废（期间发过更新的请求，loadSeq 已变）而这一板块还一条没有。
      var droppedEmptyFirstPage = false
      defer {
        self.inFlightLoads.remove(loadKey)
        // 这一板块最近发出的那次请求收尾了才算「不在拉」：旧请求先回来时新请求还在途，
        // 这时摘掉会让提示层闪一下空白（判断依据见 latestLoadSeq 的说明）。
        let isLatestForBoard = self.latestLoadSeq[tab] == seq
        if isLatestForBoard { self.loadingBoards.remove(tab) }
        if seq == self.loadSeq {
          self.isUserRefresh = false
          self.boardLists[tab]?.endRefreshing()
        }
        // 作废的正是这个板块最近一次请求（后面不会再有回包来填它），而用户正看着它：补拉一次，
        // 否则会停在没有任何请求在途的空白上。只认「最近一次」：不分新旧就补拉的话，补拉会把
        // 同板块在途的新请求作废，新请求回来又补拉，两边互相作废、无限重发。
        if droppedEmptyFirstPage, isLatestForBoard, tab == self.currentTab {
          self.loadBoardIfNeeded(tab)
        }
        self.refreshBoardState(tab)
      }
      do {
        let result = try await TiebaForumBoardAPI.page(
          board: self.boards[tab],
          forumName: self.forumName,
          forumId: self.card?.forumId ?? self.routeForumId,
          page: page,
          sortType: semantics.sort,
          classifyId: classify
        )
        guard seq == self.loadSeq else {
          droppedEmptyFirstPage = page == 1 && self.buckets[tab].isEmpty
          return
        }
        self.apply(result, tab: tab, page: page, timeType: semantics.timeType)
      } catch {
        guard seq == self.loadSeq else {
          droppedEmptyFirstPage = page == 1 && self.buckets[tab].isEmpty
          return
        }
        if page == 1, self.buckets[tab].isEmpty {
          self.recordVisitIfNeeded()
          self.showState(.error(self.message(from: error)))
          self.boardErrors[tab] = self.message(from: error)
          TiebaCrashRecorder.breadcrumb(
            "吧页「\(self.boardTitle(tab))」加载失败（\(TiebaForumViewController.errorTag(error))）")
        } else if page > 1 {
          TiebaStatusPill.shared.show(message: "加载失败", style: .error)
        }
      }
    }
  }

  func apply(_ result: TiebaForumFeedPage, tab: Int, page: Int, timeType: String) {
    rowInputsVersion += 1
    if let card = result.card {
      self.card = card
      if !card.tbs.isEmpty { TiebaBackgroundSnapshot.shared.tbs = card.tbs }
      if !result.classifies.isEmpty { classifies = result.classifies }
    }
    if page == 1 {
      buckets[tab] = result.threads
      pages[tab] = 1
      loadedBoards.insert(tab)
      boardErrors[tab] = nil
    } else {
      // 上限 200 条（原 MAX_THREADS_PER_LIST，长翻页不无限增长）。
      buckets[tab] = Array((buckets[tab] + result.threads).suffix(200))
      pages[tab] = page
    }
    hasMores[tab] = result.hasMore
    // 用户主动刷新（下拉/FAB）成功才有触觉；首次载入/切 tab 静默（原 refreshTab 同）。
    if page == 1, isUserRefresh { TiebaSceneHaptics.fire("toggle") }
    recordVisitIfNeeded()
    // 首屏载入时播种吧默认排序（preferences.defaultSortType，只影响最新 tab）
    if !didSeedSort {
      didSeedSort = true
      if TiebaPreferenceSnapshot.string("defaultSortType") == "1" {
        sortType = 1
      }
    }
    updateHeader()
    refreshMoreMenu()
    if makeTypedInputs().isEmpty {
      publish(fresh: page == 1)
      // 分页就绪后空态不再全屏盖住吧头/吸顶栏（板块可继续切）。
      if !pagingBuilt { showState(.empty) }
    } else {
      boardLists[tab]?.content.footerState = hasMores[tab] ? .more : .none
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

  /// 板块提示层的唯一入口：按「在拉 / 失败 / 已落地」和可看行数决定挂什么。会让行或加载状态
  /// 变化的地方（发布行、请求开始与收尾、切板块、子页创建）都调它，提示不会和列表内容对不上。
  /// 以前分页就绪后这三种情况都是同一片空白：列表一条没有时页脚（转圈 / 重试）不显示。
  func refreshBoardState(_ tab: Int) {
    guard boards.indices.contains(tab), buckets.indices.contains(tab),
      let list = boardLists[tab]
    else { return }
    let bucketIsEmpty = buckets[tab].isEmpty
    if bucketIsEmpty, loadingBoards.contains(tab) {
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
    guard tab == currentTab, loadedBoards.contains(tab), makeTypedInputs().isEmpty else {
      list.hideListState()
      return
    }
    if bucketIsEmpty {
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
      list.showListState(
        TiebaContentUnavailable.empty(
          image: "line.3.horizontal.decrease.circle",
          text: "这一页的帖子都被过滤掉了",
          secondaryText: "在 设置 → 内容过滤 里可以调整门槛和屏蔽词"
        ),
        key: "filtered"
      )
    }
  }

  /// 提示层上的「刷新 / 重试」：清掉错误、重拉这一板块首屏（同一请求在途就等它）。
  /// 不置 isUserRefresh：请求被在途去重挡掉时它不会被复位，下次静默加载会误触发触觉。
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

  func loadMore() {
    guard !isLoading, !isLoadingMore, hasMores[currentTab], !buckets[currentTab].isEmpty else { return }
    guard boards.indices.contains(currentTab) else { return }
    isLoadingMore = true
    boardLists[currentTab]?.content.footerState = .loading
    let tab = currentTab
    let next = pages[tab] + 1
    // 与 load() 共用同一条代际：翻页在途时若发生下拉刷新/换排序（loadSeq 自增），
    // 旧实现响应必须整份作废 —— 否则会 append 进已重置的新列表，还会用旧值回写 pages/hasMores。
    let seq = loadSeq
    let pageSemantics = self.semantics(tab)
    // 翻页沿用发起时的排序与精品分类（与首屏同一份语义，中途改了也不会把两种结果拼在一起）。
    let pageClassify = boards[tab].supportsClassify ? classifyId : nil
    Task { @MainActor in
      // [用户口径 2026-10-06] 正常态（.more）不显示「加载更多」药丸 —— 触底即自动加载就够了。
      // 只有**这次翻页失败**才把页脚置成 .retry（那颗药丸现在只在失败态出现），
      // 否则用户停在这一屏没有任何再试一次的入口。
      var didFail = false
      defer {
        self.isLoadingMore = false
        // 页脚是所有 tab 共享的：请求期间切了 tab 就别拿旧 tab 的结果覆写它
        //（会把有更多内容的新 tab 置成"没有更多了"，只剩触底自动加载）。
        if tab == self.currentTab, seq == self.loadSeq {
          self.boardLists[tab]?.content.footerState = didFail ? .retry : (self.hasMores[tab] ? .more : .none)
        }
      }
      do {
        let result = try await TiebaForumBoardAPI.page(
          board: self.boards[tab],
          forumName: self.forumName,
          forumId: self.card?.forumId ?? self.routeForumId,
          page: next,
          sortType: pageSemantics.sort,
          classifyId: pageClassify
        )
        guard tab == self.currentTab, seq == self.loadSeq else { return }
        self.apply(result, tab: tab, page: next, timeType: pageSemantics.timeType)
      } catch {
        didFail = true
        TiebaStatusPill.shared.show(message: "加载失败", style: .error)
      }
    }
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

  /// 行派发的输入版本串（偏好/屏蔽表/字号/网格开关都会让它变）。
  func rowVersionString() -> String {
    let options = TiebaTypedFeedRowOptions.current(closeMenuOptions: ["dislike", "block"])
    return "\(rowInputsVersion)|\(TiebaBlockStore.changeVersion)|\(options.hideMedia)|\(options.showIpLocation)|\(options.imageGridLayout)|\(options.fontScale)|\(options.showBothUsername)|\(options.timestampStyle)|\(TiebaQualityFilter.revision())"
  }

  func makeTypedInputs() -> [TiebaTypedFeedRowInput] {
    let version = rowVersionString()
    if let cached = rowCache, cached.version == version { return cached.inputs }
    let options = TiebaTypedFeedRowOptions.current(
      closeMenuOptions: ["dislike", "block"],
      imageContextMenu: true,
      cardContextMenu: true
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
    let inputs = makeTypedInputs()
    driver(for: currentTab).publishTypedFeed(fresh: fresh) { inputs }
    // 行集合变了（新数据、屏蔽/不感兴趣、过滤设置、字号……）：提示层跟着重算。
    refreshBoardState(currentTab)
  }

  /// 点击/菜单/预热路径的强类型读取口：命中发布期写好的缓存直接复用。
  func cachedInputs() -> [TiebaTypedFeedRowInput] {
    if let rowCache, rowCache.version == rowVersionString() { return rowCache.inputs }
    return makeTypedInputs()
  }

  // MARK: - 列表头

  func headerSpec() -> [String: Any] {
    var spec: [String: Any] = [
      "kind": "forum",
      "forumName": forumName,
      "tab": currentTab,
      "loggedIn": isLoggedIn,
      "sortType": sortType,
      "hasClassifies": !classifies.isEmpty,
      // 分页就绪：分段/排序/分类三行由吸顶板块栏接管，吧头只留吧名片。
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
