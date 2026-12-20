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

  /// 只有排序、分类等请求条件改变才作废该板块的请求。普通切换可以继续等原请求。
  func invalidateInFlight(tab: Int) {
    inFlightLoads[tab] = nil
    pendingBoardPages[tab] = nil
    loadedBoards.remove(tab)
    boardErrors[tab] = nil
    boardLists[tab]?.endRefreshing()
  }

  func loadKey(tab: Int, page: Int) -> LoadKey {
    LoadKey(
      page: page,
      sort: semantics(tab).sort,
      classifyId: boards[tab].supportsClassify ? classifyId : nil
    )
  }

  func load(tab: Int, page: Int, userRefresh: Bool = false) {
    guard !forumName.isEmpty else {
      showState(.error("缺少吧名"))
      return
    }
    guard boards.indices.contains(tab) else { return }
    let key = loadKey(tab: tab, page: page)
    guard inFlightLoads[tab]?.key != key else {
      if userRefresh { boardLists[tab]?.endRefreshing() }
      return
    }
    let board = boards[tab]
    loadSeq += 1
    let seq = loadSeq
    inFlightLoads[tab] = (key, seq)
    pendingBoardPages[tab] = nil
    if page == 1 {
      boardErrors[tab] = nil
      // 刷新可以取代尚未结束的翻页，不能留下旧页脚的转圈。
      boardLists[tab]?.content.footerState = buckets[tab].isEmpty
        ? .loading : (hasMores[tab] ? .more : .none)
      refreshBoardState(tab)
    } else {
      boardLists[tab]?.content.footerState = .loading
    }
    Task { @MainActor in
      defer {
        // 同一板块已经换了排序、分类或刷新时，旧请求不能清掉新请求的标记和提示。
        if self.inFlightLoads[tab]?.seq == seq {
          self.inFlightLoads[tab] = nil
          if page == 1 { self.boardLists[tab]?.endRefreshing() }
          self.refreshBoardState(tab)
        }
      }
      do {
        let result = try await TiebaForumBoardAPI.page(
          board: board,
          forumName: self.forumName,
          forumId: self.card?.forumId ?? self.routeForumId,
          page: page,
          sortType: key.sort,
          classifyId: key.classifyId
        )
        guard self.inFlightLoads[tab]?.seq == seq else { return }
        guard tab == self.currentTab else {
          // 置顶帖跨板块共用，离屏回包不能改动正在展示的行索引。
          self.pendingBoardPages[tab] = (key, result)
          return
        }
        self.apply(result, tab: tab, page: page)
        if userRefresh { TiebaSceneHaptics.fire("toggle") }
      } catch {
        guard self.inFlightLoads[tab]?.seq == seq else { return }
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
        }
      }
    }
  }

  func apply(_ result: TiebaForumFeedPage, tab: Int, page: Int) {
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
    let tab = currentTab
    guard boards.indices.contains(tab), inFlightLoads[tab] == nil,
      pendingBoardPages[tab] == nil, hasMores[tab], !buckets[tab].isEmpty
    else { return }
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

  /// 行派发的输入版本串（偏好/屏蔽表/字号/网格开关都会让它变）。
  func rowVersionString() -> String {
    let options = TiebaTypedFeedRowOptions.current(closeMenuOptions: ["dislike", "block"])
    return "\(rowInputsVersion)|\(TiebaBlockStore.changeVersion)|\(options.hideMedia)|\(options.showIpLocation)|\(options.imageGridLayout)|\(options.fontScale)|\(options.showBothUsername)|\(options.timestampStyle)|\(TiebaQualityFilter.revision())|\(usesFeedCards)"
  }

  func makeTypedInputs() -> [TiebaTypedFeedRowInput] {
    let version = rowVersionString()
    if let cached = rowCache, cached.version == version { return cached.inputs }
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
    boardsNeedingLayout.remove(currentTab)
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
