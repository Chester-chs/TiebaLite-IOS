// TiebaSearchViewController 的数据片（由 TiebaSearchViewController.swift 拆出，逐字搬运；
// 成员跨文件可见性只在确实被引用的那一处放宽）。
//
// 历史/联想、搜索请求与分页、F-F 贴吧号精准搜人、下一页预取、结果去重过滤与发布行。

import UIKit

extension TiebaSearchViewController {

  // MARK: - 历史

  func refreshHistory() {
    history = TiebaSearchHistory.load(forumId: nil, limit: 20)
    refreshSuggestionDisplay()
  }

  /// 建议区 = 服务端联想词在前，本地历史前缀匹配补位（去重，最多 8 条）。
  private func currentSuggestions() -> [String] {
    let text = (searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return [] }
    // 服务端联想词直接采信（它们就是为这个词生成的，未必前缀命中）；历史只补前缀命中。
    // 前缀比对除了原样，再比一遍**折叠形**（小写 + 去重音 + 西里尔/希腊/汉字转拉丁）：
    // 俄语吧名「Москва」敲 moskva 能命中，反过来敲「МОСКВА」也能被 mosk 命中。
    // 只放宽本地历史，不动发给服务端的查询词——服务端按原词检索，客户端改不了它的规则。
    let foldedQuery = TiebaTransliteration.searchFolded(text)
    let localMatches = history.map(\.keyword).filter { keyword in
      if keyword.hasPrefix(text) { return true }
      guard !foldedQuery.isEmpty else { return false }
      return TiebaTransliteration.searchFolded(keyword).hasPrefix(foldedQuery)
    }
    var seen: Set<String> = []
    var out: [String] = []
    for candidate in remoteSuggestions + localMatches where !candidate.isEmpty {
      if seen.insert(candidate).inserted { out.append(candidate) }
      if out.count >= 8 { break }
    }
    return out
  }

  func refreshSuggestionDisplay() {
    suggestions = currentSuggestions()
    historyView.configure(
      suggestions: suggestions,
      history: history,
      expanded: historyViewExpanded
    )
  }

  /// 输入联想：250ms 防抖 + 词一致才落库（旧请求回来时输入已变则丢弃）。
  func scheduleSuggestions(for text: String) {
    suggestTask?.cancel()
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      remoteSuggestions = []
      refreshSuggestionDisplay()
      return
    }
    suggestTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 250_000_000)
      guard !Task.isCancelled else { return }
      let list = (try? await TiebaSearchAPI.suggest(word: trimmed)) ?? []
      guard let self, !Task.isCancelled else { return }
      let current = (self.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard current == trimmed else { return }
      self.remoteSuggestions = list
      self.refreshSuggestionDisplay()
    }
  }

  func deleteHistory(_ text: String) {
    history = TiebaSearchHistory.remove(keyword: text, forumId: nil, limit: 20)
    refreshHistory()
  }

  func clearHistory() {
    TiebaSceneHaptics.fire("destructive")
    TiebaSearchHistory.clear(forumId: nil)
    refreshHistory()
  }

  // MARK: - 搜索

  /// 切 tab（系统 scope bar 选中项变化）：已搜过的 tab 直接显示自己的桶（零请求），
  /// 未搜的才发起——与旧实现"切 tab 才发起"同语义。
  func handleScopeChange(_ index: Int) {
    guard let next = Tab(rawValue: index), next != activeTab else { return }
    TiebaSceneHaptics.fire("segment")
    activeTab = next
    updateChrome()
    guard hasSearched, !keyword.isEmpty else { return }
    if searchedTabs.contains(next) {
      showCurrentTabContent()
    } else {
      runSearch(reset: true)
    }
  }

  /// 切回已搜 tab：立即上该 tab 自己的桶（空桶 = 空态，有行 = 列表）。
  private func showCurrentTabContent() {
    if currentCount == 0 {
      revealPending = false
      showState(.empty(image: "doc.text.magnifyingglass", text: emptyText, retryTitle: "重试"))
      return
    }
    list.footerState = activeTab == .thread && hasMore ? .more : .none
    // 行测量 + 设页完成后才显示（reveal）：否则上一 tab 的旧结果会多停一帧。
    stateView.isHidden = true
    publish(fresh: true, reveal: true)
  }

  func commit(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    searchBar.text = trimmed
    searchBar.resignFirstResponder()
    suggestTask?.cancel()
    remoteSuggestions = []
    suggestions = []
    // 历史写盘（3 条写 + 重读）不在主线程同步跑；回来后只更内存副本。
    Task { @MainActor in
      history = await TiebaSearchHistory.append(keyword: trimmed, forumId: nil, limit: 20)
    }
    if trimmed == keyword, hasSearched {
      updateChrome()
      return
    }
    keyword = trimmed
    hasSearched = true
    // 新关键词：三桶全清，已搜集合也清空，结果回来才算搜过（见 runSearch）。
    threadHits = []
    forumHits = []
    userHits = []
    searchedTabs = []
    expandedIds = []
    // F-F：纯数字（≤20 位）= 可能是贴吧号，与普通搜索**并行**按 uid 查人。
    cancelUIDMatch()
    if let tiebaUid = Self.numericTiebaUid(in: trimmed) {
      startUIDMatch(tiebaUid: tiebaUid)
    }
    updateChrome()
    runSearch(reset: true)
  }

  // MARK: - F-F 贴吧号精准搜人

  /// 纯数字贴吧号（1…20 位）；含任何非 ASCII 数字一律不当作 uid。
  private static func numericTiebaUid(in text: String) -> String? {
    guard (1...20).contains(text.count) else { return nil }
    return text.allSatisfy { $0.isASCII && $0.isNumber } ? text : nil
  }

  private func startUIDMatch(tiebaUid: String) {
    uidMatchTask = Task { @MainActor [weak self] in
      guard let self else { return }
      guard let user = try? await TiebaUserCardAPI.userByTiebaUid(tiebaUid),
            user.tiebaUid == tiebaUid else { return }
      guard !Task.isCancelled else { return }
      applyUIDMatch(user)
    }
  }

  private func cancelUIDMatch() {
    uidMatchTask?.cancel()
    uidMatchTask = nil
    uidMatch = nil
    uidMatchKeyword = ""
  }

  /// 命中后置顶到「人」tab：普通搜索结果照旧并行跑，人 tab 首次出结果时把命中行排在最前。
  /// 未搜过人 tab 时主动切过去（否则用户看不到命中），已搜过或正在搜就直接重发当前桶。
  private func applyUIDMatch(_ user: TiebaUserCardAPI.UidUser) {
    guard hasSearched, uidMatchKeyword.isEmpty || uidMatchKeyword == keyword else { return }
    let isSearchingUsers = activeTab == .user && isLoading
    uidMatch = user
    uidMatchKeyword = keyword
    if activeTab != .user {
      activeTab = .user
      searchBar.selectedScopeButtonIndex = Tab.user.rawValue
    }
    updateChrome()
    if isSearchingUsers || searchedTabs.contains(.user) {
      showCurrentTabContent()
    } else {
      runSearch(reset: true)
    }
  }

  /// 已生效的 uid 命中行（人 tab 已有一条同 uid 的普通结果时不再重复置顶）。
  var visibleUIDMatch: TiebaUserCardAPI.UidUser? {
    guard let uidMatch, uidMatchKeyword == keyword else { return nil }
    guard !userHits.contains(where: { $0.uid == uidMatch.tiebaUid }) else { return nil }
    return uidMatch
  }

  /// uid 命中行：与 TiebaSearchAPI.UserHit 的 row 同 schema（kind simple + variant user），
  /// 左侧头像区用贴吧号做角标，副标题给简介 / 吧龄 / 贴吧号，点击走既有 .user(uid:)。
  private func uidMatchRow(_ user: TiebaUserCardAPI.UidUser) -> TiebaTypedSimpleRow {
    var subtitle: [String] = []
    if !user.intro.isEmpty { subtitle.append(user.intro) }
    if !user.tbAge.isEmpty { subtitle.append("吧龄 \(user.tbAge)") }
    subtitle.append("贴吧号 \(user.tiebaUid)")
    return TiebaTypedSimpleRow(
      variant: .user,
      a11y: "贴吧号精确命中 \(user.displayName)",
      title: user.displayName,
      subtitle: subtitle.joined(separator: " · "),
      badge: "贴吧号",
      avatar: user.portrait,
      avatarInitial: String(user.displayName.prefix(1)),
      showsChevron: true,
      marginH: 10,
      marginV: 6,
      paddingH: 14,
      paddingV: 14,
      gap: 12,
      radius: 20,
      borderWidth: 0.5,
      avatarSize: 44,
      subtitleMarginTop: 2,
      badgePaddingH: 7,
      badgePaddingV: 3,
      badgeRadius: 8,
      titleSize: 16,
      titleWeight: 600,
      titleLineHeight: 21,
      subtitleSize: 13,
      subtitleLineHeight: 18,
      badgeSize: 12,
      badgeWeight: 600
    )
  }

  func reloadForAccount() {
    requestSeq += 1
    threadGeneration += 1
    suggestTask?.cancel()
    remoteSuggestions = []
    cancelUIDMatch()
    refreshHistory()
    searchedTabs = []
    threadHits = []
    userHits = []
    forumHits = []
    displayedRows = []
    expandedIds = []
    prefetched = nil
    prefetchingPage = 0
    hasMore = false
    page = 1
    isLoading = false
    isUserRefresh = false
    revealPending = false
    list.endRefreshing()
    list.footerState = .none
    guard hasSearched, !keyword.isEmpty else { return }
    if let uid = Self.numericTiebaUid(in: keyword), activeTab == .user {
      startUIDMatch(tiebaUid: uid)
    }
    runSearch(reset: true)
  }

  func runSearch(reset: Bool) {
    guard !keyword.isEmpty else { return }
    // 下一页页码只在成功后提交：失败不回退就会跳过一页（page 保持原值可重试）。
    let requestPage = reset ? 1 : page + 1
    requestSeq += 1
    let seq = requestSeq
    let target = activeTab
    isLoading = true
    if reset {
      // 只清当前桶：切 tab / 换排序重搜时其它桶的已有结果保留（与旧实现同）。
      // 页码、预取页和展开记录都是贴桶的，搜吧、搜人时不能动，否则切回贴 tab 会从第 2 页重拉。
      switch target {
      case .thread:
        threadGeneration += 1
        threadHits = []
        page = 1
        prefetched = nil
        prefetchingPage = 0
        expandedIds = []
      case .forum: forumHits = []
      case .user: userHits = []
      }
      // 结果还没回来就切走，或者这次失败了，切回来要重新搜，不能当成「没有结果」。
      searchedTabs.remove(target)
      revealPending = false
      publish(fresh: true)
      // 桶已清空 → 立即加载态（不再沿用上一 tab 留在屏上的列表页）。
      showState(.loading)
    }
    Task { @MainActor in
      guard seq == requestSeq else { return }
      defer {
        if seq == requestSeq { isLoading = false }
      }
      do {
        switch target {
        case .thread:
          let mark = likeSubmitter.mark
          let result = try await TiebaSearchAPI.threads(
            keyword: keyword, page: requestPage, order: order, account: .current)
          guard seq == requestSeq else { return }
          let hits = dedupedThreads(
            visibleThreadHits(preparedHits(result.hits, since: mark)),
            excluding: reset ? [] : Set(threadHits.map(\.id)))
          threadHits = reset ? hits : threadHits + hits
          page = requestPage
          hasMore = result.hasMore
        // 吧/人两桶不分页，**不写 hasMore**：它跨 tab 共享，这里清零会把贴桶的分页游标
        // 一起抹掉——切回贴 tab 后页脚变 .none、loadMore 直接被拒（走查 D10-2）。
        // 两桶的页脚本来就由 target == .thread 判定压成 .none，不需要它参与。
        case .forum:
          let hits = try await TiebaSearchAPI.forums(keyword: keyword)
          guard seq == requestSeq else { return }
          forumHits = dedupedForums(hits)
        case .user:
          let hits = try await TiebaSearchAPI.users(keyword: keyword)
          guard seq == requestSeq else { return }
          var users = dedupedUsers(hits)
          // F-F：uid 精确命中优先占位（同 uid 的模糊结果去掉，避免一行重复两次）。
          if let match = uidMatch, uidMatchKeyword == keyword {
            users.removeAll { $0.uid == match.tiebaUid }
          }
          userHits = users
        }
        searchedTabs.insert(target)
        // 只有目标 tab 还是当前 tab 才动 UI：切到已缓存 tab 期间到达的响应
        // 只落桶，屏上显示的是新 activeTab 自己的内容。
        if target == activeTab {
          if currentCount == 0 {
            showState(.empty(image: "doc.text.magnifyingglass", text: emptyText, retryTitle: "重试"))
          } else {
            list.footerState = target == .thread && hasMore ? .more : .none
            // 设页完成后再显示：新页落位前不露出上一 tab 的旧结果。
            // 翻页沿用页键：「5 分钟前」这类文字会过期，换页键会连没变的卡片一起重载。
            publish(fresh: reset, reveal: true)
          }
          if reset, isUserRefresh { TiebaSceneHaptics.fire("toggle") }
        }
      } catch {
        guard seq == requestSeq else { return }
        if target == activeTab, currentCount == 0 {
          showState(.error(message: error.localizedDescription))
        } else if target == activeTab {
          // 已有结果时静默失败：底部 loadMore 态要复位，否则 spinner 卡住。
          list.footerState = target == .thread && hasMore ? .more : .none
          TiebaStatusPill.shared.show(message: "加载失败", style: .error, in: view)
        }
      }
      isUserRefresh = false
      list.endRefreshing()
      syncBarItems()
    }
  }

  private var currentCount: Int {
    switch activeTab {
    case .thread: return threadHits.count
    case .forum: return forumHits.count
    case .user: return userHits.count + (visibleUIDMatch == nil ? 0 : 1)
    }
  }

  var emptyText: String {
    switch activeTab {
    case .thread: return "未找到相关贴子"
    case .forum: return "未找到相关贴吧"
    case .user: return "未找到相关用户"
    }
  }

  func loadMore() {
    guard activeTab == .thread, hasMore, !isLoading else { return }
    // 预取命中：直接发布，不再发一次网络（用户滚到底的等待被提前消化掉了）。
    if let ready = prefetched, ready.page == page + 1,
      ready.keyword == keyword, ready.order == order
    {
      prefetched = nil
      // 预取页在"预取之后才拉黑"的情况下可能带旧行：落地时同样过一遍屏蔽表。
      threadHits.append(
        contentsOf: dedupedThreads(
          visibleThreadHits(ready.hits), excluding: Set(threadHits.map(\.id))
        )
      )
      page = ready.page
      hasMore = ready.hasMore
      list.footerState = ready.hasMore ? .more : .none
      publish(fresh: false)
      return
    }
    list.footerState = .loading
    runSearch(reset: false)
  }

  /// 距页尾 ≤4 行时提前拉下一页；关键词/排序/页码任一变化即作废。
  func prefetchNextPageIfNeeded(visibleEnd: Int, total: Int) {
    guard activeTab == .thread, hasMore, !isLoading, total > 0 else { return }
    guard total - visibleEnd <= 4 else { return }
    let next = page + 1
    if let prefetched, prefetched.page == next,
      prefetched.keyword == keyword, prefetched.order == order
    {
      return
    }
    guard prefetchingPage != next else { return }
    prefetchingPage = next
    let word = keyword
    let sortOrder = order
    let generation = threadGeneration
    Task { @MainActor in
      guard generation == threadGeneration else { return }
      defer {
        if generation == threadGeneration, prefetchingPage == next { prefetchingPage = 0 }
      }
      let mark = likeSubmitter.mark
      guard let result = try? await TiebaSearchAPI.threads(
        keyword: word, page: next, order: sortOrder, account: .current
      ) else { return }
      guard generation == threadGeneration, word == keyword, sortOrder == order,
            page + 1 == next, !isLoading else { return }
      prefetched = PrefetchedPage(
        keyword: word, order: sortOrder, page: next,
        hits: preparedHits(result.hits, since: mark), hasMore: result.hasMore
      )
    }
  }

  /// 普通结果和预取结果只初始化一次。预取到触底之间按帖收通知，消费时不再重置基数。
  private func preparedHits(
    _ found: [TiebaSearchAPI.ThreadHit], since mark: Int
  ) -> [TiebaSearchAPI.ThreadHit] {
    var hits = found
    for index in hits.indices {
      let id = hits[index].id
      let known = likeSubmitter.knownLike(threadId: id)
      let overlap = likeSubmitter.overlappingLike(threadId: id, since: mark)
      let check = overlap != nil && overlap?.reading == nil
      if overlap != nil, likeSubmitter.overlappingLike(threadId: id, since: likeSubmitter.mark) != nil {
        let total = hits[index].item.zanNum
        hits[index].pendingCount = (mark, total)
      }
      hits[index].reading = overlap?.reading ?? TiebaLikeReading(
        total: hits[index].item.zanNum, includesMe: check ? nil : known?.confirmed)
      hits[index].needsCountCheck = check
      hits[index].showLike(known?.shown ?? false)
      if check { checkCountAfterSubmission(id: id) }
    }
    return hits
  }

  /// 预取后可能才拉黑，消费时再过一遍屏蔽表。
  private func visibleThreadHits(_ hits: [TiebaSearchAPI.ThreadHit]) -> [TiebaSearchAPI.ThreadHit] {
    let filter = TiebaPostBlockFilter.load()
    guard !filter.isEmpty || !filter.users.isEmpty else { return hits }
    return hits.filter { hit in
      let item = hit.item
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

  /// 结果去重（服务端跨页重复/抖动）：贴按 id、吧按名、人按 uid；空 id 原样保留。
  private func dedupedThreads(
    _ hits: [TiebaSearchAPI.ThreadHit], excluding existing: Set<String>
  ) -> [TiebaSearchAPI.ThreadHit] {
    var seen = existing
    return hits.filter { hit in
      guard !hit.id.isEmpty else { return true }
      return seen.insert(hit.id).inserted
    }
  }

  private func dedupedForums(_ hits: [TiebaSearchAPI.ForumHit]) -> [TiebaSearchAPI.ForumHit] {
    var seen = Set<String>()
    return hits.filter { $0.name.isEmpty || seen.insert($0.name).inserted }
  }

  private func dedupedUsers(_ hits: [TiebaSearchAPI.UserHit]) -> [TiebaSearchAPI.UserHit] {
    var seen = Set<String>()
    return hits.filter { $0.uid.isEmpty || seen.insert($0.uid).inserted }
  }

  // MARK: - 发布行

  /// 造行 + 发布交给驱动：页键换代、宽度闸门、序号守卫、后台整页测量、换页全在驱动里，
  /// 本页只提供行源与"新页落地后要不要露出列表"。
  /// - Parameter keepsReadingRow: 行没换、只是排版变了：先记下正在看的那一行，落地后滚回去
  ///   （与推荐流同款，见 TiebaKindListContentView.rowBeingRead）。
  func publish(fresh: Bool, reveal: Bool = false, keepsReadingRow: Bool = false) {
    lastRowSignature = TiebaTypedFeedRowOptions.current().layoutSignature
    if reveal { revealPending = true }
    // 与 revealPending 一样记成状态：落地前又点赞、翻页时，要由后一次发布来滚。
    if fresh { readingRow = keepsReadingRow ? list.rowBeingRead : nil }
    // 两份在同一刻取：驱动按宽度重推时用的也是这一份，行号不会和 displayedRows 错开。
    let rows = currentRows()
    let typedRows = makeTypedRows()
    driver.publishTypedRows(
      fresh: fresh,
      onLanded: { [weak self] in
        guard let self else { return }
        displayedRows = rows
        if let row = readingRow {
          readingRow = nil
          list.scrollToRow(index: row, animated: false)
        }
        guard revealPending else { return }
        revealPending = false
        showList()
      },
      makeRows: { typedRows }
    )
  }

  /// 排版偏好变了才重发当前结果（隐藏图片、正文对齐、搜索卡双行头部等都写在行模型里）。
  func republishIfPreferencesChanged() {
    guard hasSearched, currentCount > 0,
      TiebaTypedFeedRowOptions.current().layoutSignature != lastRowSignature
    else { return }
    // 切 tab 后新页还没落地时，屏上仍是上一个 tab 的行，行号对不上，就不滚了。
    publish(fresh: true, keepsReadingRow: !revealPending)
  }

  /// 当前 tab 的行内容，与 makeTypedRows 逐行同序。
  private func currentRows() -> [DisplayedRow] {
    switch activeTab {
    case .thread:
      return threadHits.map { DisplayedRow.thread($0) }
    case .forum:
      return forumHits.map { DisplayedRow.forum(name: $0.name) }
    case .user:
      var rows: [DisplayedRow] = []
      if let match = visibleUIDMatch { rows.append(.user(uid: match.tiebaUid)) }
      rows.append(contentsOf: userHits.map { DisplayedRow.user(uid: $0.uid) })
      return rows
    }
  }

  private func makeTypedRows() -> [TiebaTypedKindRow] {
    switch activeTab {
    case .thread:
      let options = TiebaTypedFeedRowOptions.current(
        closeMenuOptions: ["dislike", "block", "copy-title"],
        imageContextMenu: true,
        cardContextMenu: false
      )
      return threadHits.map { hit in
        .feed(TiebaTypedFeedRowInput(
          item: hit.item,
          options: options,
          expanded: expandedIds.contains(hit.id),
          timeType: "create",
          highlightQuery: hit.keyword,
          searchCard: true,
          flushContent: true
        ))
      }
    case .forum:
      let colors = TiebaTypedSimpleRowColors.currentTheme()
      return forumHits.map { hit in
        var row = hit.row
        row.colors = colors
        return .simple(row)
      }
    case .user:
      let colors = TiebaTypedSimpleRowColors.currentTheme()
      var rows: [TiebaTypedKindRow] = []
      if let match = visibleUIDMatch {
        var row = uidMatchRow(match)
        row.colors = colors
        rows.append(.simple(row))
      }
      for hit in userHits {
        var row = hit.row
        row.colors = colors
        rows.append(.simple(row))
      }
      return rows
    }
  }
}
