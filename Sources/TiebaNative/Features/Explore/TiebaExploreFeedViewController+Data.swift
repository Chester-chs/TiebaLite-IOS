// 发现流控制器 · 数据面（纯强类型 TiebaTypedFeedItem，零 [String: Any]）
import UIKit

extension TiebaExploreFeedViewController {
  // MARK: - 数据

  func reload() {
    guard isCurrentAccount, !isLoading else {
      cancelPendingTopAnchorRefresh()
      list.endRefreshing()
      return
    }
    if segment == .concern, !isLoggedIn {
      cancelPendingTopAnchorRefresh()
      list.endRefreshing()
      showState(.login(text: "请先登录", secondary: "登录后查看关注动态"), animated: true)
      return
    }
    invalidateFeedRequests()
    let generation = loadGeneration
    isLoading = true
    list.footerState = items.isEmpty ? .hidden : (hasMore ? .more : .none)
    if items.isEmpty { showState(.loading) }
    feedTask = Task { @MainActor in
      defer {
        if generation == loadGeneration { feedTask = nil }
        isLoading = false
        isUserRefresh = false
        list.endRefreshing()
      }
      do {
        try Task.checkCancellation()
        let mark = likeSubmitter.mark
        let requestedAt = TiebaPageCache.nowMilliseconds()
        let result = try await fetch(page: 1)
        guard isCurrentAccount, generation == loadGeneration else { return }
        pageTag = result.pageTag
        items = result.items
        likeSubmitter.reconcile(&items, since: mark, cachedAtById: result.cachedAtById)
        hasMore = result.hasMore
        page = 1 + result.pagesConsumed
        lastLoadedAt = Date()
        if result.canCache {
          // 存服务端给的原样：刚点还没提交成的赞写进去，提交失败后冷启动还会显示已赞。
          TiebaFeedAPI.saveSnapshot(
            result.items, segment: snapshotSegment, requestedAt: requestedAt, cachedAtById: result.cachedAtById)
        }
        publishFresh()
        if items.isEmpty {
          list.footerState = .hidden
          cancelPendingTopAnchorRefresh()
          showState(emptyState, animated: true)
        } else {
          list.footerState = hasMore ? .more : .none
          showList()
        }
        if isUserRefresh { TiebaSceneHaptics.fire("action-success") }
      } catch {
        guard isCurrentAccount, generation == loadGeneration else { return }
        cancelPendingTopAnchorRefresh()
        if items.isEmpty {
          showState(.error(message: error.localizedDescription), animated: true)
        } else {
          TiebaStatusPill.shared.show(message: "加载失败", style: .error)
        }
        if isUserRefresh { TiebaSceneHaptics.fire("action-fail") }
      }
    }
  }

  func loadMore() {
    guard isCurrentAccount, !items.isEmpty, hasMore, !isLoading, !isLoadingMore, page > 1 else { return }
    isLoadingMore = true
    list.footerState = .loading
    let generation = loadGeneration
    feedTask = Task { @MainActor in
      var didFail = false
      defer {
        if generation == loadGeneration {
          feedTask = nil
          isLoadingMore = false
          list.footerState = items.isEmpty ? .hidden : (didFail ? .retry : (hasMore ? .more : .none))
        }
      }
      do {
        try Task.checkCancellation()
        let mark = likeSubmitter.mark
        var result = try await fetch(page: page)
        guard isCurrentAccount, generation == loadGeneration, !items.isEmpty else { return }
        likeSubmitter.reconcile(&result.items, since: mark, cachedAtById: result.cachedAtById)
        page += result.pagesConsumed
        pageTag = result.pageTag
        hasMore = result.hasMore
        // 与已展示的去重：补页并发拉取时，服务端可能把同一帖推两次。
        let shown = Set(items.lazy.map(\.id).filter { !$0.isEmpty })
        items.append(contentsOf: result.items.filter { $0.id.isEmpty || !shown.contains($0.id) })
        // 沿用页键：「5 分钟前」这类文字会过期，换页键会连没变的卡片一起重载。
        publishInPlace()
      } catch {
        guard isCurrentAccount, generation == loadGeneration, !items.isEmpty else { return }
        didFail = true
        TiebaStatusPill.shared.show(message: "加载失败", style: .error)
      }
    }
  }

  struct FetchResult {
    var items: [TiebaTypedFeedItem] = []
    /// 见 TiebaFeedAPI.FeedPage.cachedAtById。
    var cachedAtById: [String: Int64] = [:]
    var canCache = true
    var hasMore = false
    var pageTag = ""
    /// 这次 fetch 实际消耗的页数（质量门槛滤得太狠时会自动多拉几页，调用方据此推进 page）。
    var pagesConsumed = 1
  }

  /// 质量门槛滤完后一批少于这个数，就自动再拉一页（最多 maxAutoFillPages 页）；
  /// 否则列表可能短到滑不动，触发不了加载更多。
  static let minVisiblePerFetch = 6
  static let maxAutoFillPages = 3

  /// 按帖子 id 去重（保留先出现的）；没有 id 的条目原样保留。
  static func uniqueById(_ items: [TiebaTypedFeedItem]) -> [TiebaTypedFeedItem] {
    var seen = Set<String>()
    return items.filter { $0.id.isEmpty || seen.insert($0.id).inserted }
  }

  func fetch(page: Int) async throws -> FetchResult {
    let filterAds = TiebaPreferenceSnapshot.bool("filterAdThreads", default: true)
    switch segment {
    case .personalized:
      return try await fetchPersonalized(page: page, filterAds: filterAds)
    case .followed:
      // 游客由首页直接显示系统推荐。切换账号时不要再向旧的关注列表写入推荐帖。
      guard isLoggedIn else { throw CancellationError() }
      do {
        let feed = try await TiebaFollowedFeed.page(
          page, filterAds: filterAds, mixRecommendations: followedMode == "mixed")
        var result = FetchResult()
        result.items = feed.items
        result.cachedAtById = feed.cachedAtById
        result.hasMore = feed.hasMore
        return result
      } catch {
        // 拿不到关注列表（如登录过期）或这批吧都没加载出来：「关注的吧为主」退回系统推荐；
        // 「只看关注的吧」如实报错。被取消（换页 / 重新加载）不算失败，不退回。
        guard isCurrentAccount, !Task.isCancelled, followedMode == "mixed" else { throw error }
        var fallback = try await fetchPersonalized(page: page, filterAds: filterAds)
        fallback.canCache = false
        return fallback
      }
    case .concern:
      var result = FetchResult()
      guard isLoggedIn else { return result }
      let page1 = try await TiebaFeedAPI.userLike(
        pageTag: page == 1 ? "" : pageTag,
        loadType: page == 1 ? 1 : 2
      )
      // 关注动态是自己关注的人发的：只按屏蔽的吧过滤，不套质量门槛。
      result.items = TiebaFeedFilter.visible(
        page1.items, filterAds: filterAds, applyQualityThresholds: false)
      result.hasMore = page1.hasMore
      result.pageTag = page1.pageTag
      return result
    }
  }

  /// 系统推荐（「推荐」分段，以及未登录时的「关注」分段）：质量门槛 + 门槛下自动补页。
  private func fetchPersonalized(page: Int, filterAds: Bool) async throws -> FetchResult {
    var result = FetchResult()
    do {
      let page1 = try await TiebaFeedAPI.personalized(loadType: page == 1 ? 1 : 2, page: page)
      try Task.checkCancellation()
      result.items = TiebaFeedFilter.visible(page1.items, filterAds: filterAds)
      result.hasMore = page1.hasMore
      // 门槛或屏蔽的吧都可能把一批滤空：任一规则在就补页。
      if !TiebaQualityFilter.load().isEmpty,
        result.items.count < Self.minVisiblePerFetch, result.hasMore
      {
        // 先同时拉后两页（门槛下缺口一般一两页就补齐）：一个往返代替原来串行的两个；
        // 还不够再补第三页（上限仍是 maxAutoFillPages）。补页失败不影响已拿到的结果。
        async let secondPage = TiebaFeedAPI.personalized(loadType: 2, page: page + 1)
        async let thirdPage = TiebaFeedAPI.personalized(loadType: 2, page: page + 2)
        let pages = [try? await secondPage, try? await thirdPage]
        try Task.checkCancellation()
        let accepted = TiebaFeedPaging.consecutivePages(pages) { $0.hasMore }
        var succeeded = accepted.count
        for next in accepted {
          result.items += TiebaFeedFilter.visible(next.items, filterAds: filterAds)
          result.hasMore = next.hasMore
        }
        if result.items.count < Self.minVisiblePerFetch, result.hasMore,
          succeeded == 2, Self.maxAutoFillPages > 2,
          let next = try? await TiebaFeedAPI.personalized(loadType: 2, page: page + 3)
        {
          succeeded += 1
          result.items += TiebaFeedFilter.visible(next.items, filterAds: filterAds)
          result.hasMore = next.hasMore
        }
        // 同时拉的几页可能有重叠：按帖子 id 去重（先到先留）。
        result.items = Self.uniqueById(result.items)
        // 按连续成功的页数推进。
        result.pagesConsumed = 1 + succeeded
      }
    }
    return result
  }

  func seedItems() -> [TiebaTypedFeedItem]? {
    guard isCurrentAccount, segment == .personalized || isLoggedIn else { return nil }
    guard let snapshot = TiebaFeedAPI.cachedSnapshot(segment: snapshotSegment) else { return nil }
    var filtered = TiebaFeedFilter.visible(
      snapshot.items,
      filterAds: TiebaPreferenceSnapshot.bool("filterAdThreads", default: true),
      applyQualityThresholds: segment == .personalized
    )
    likeSubmitter.reconcile(
      &filtered, since: 0, cachedAtById: snapshot.cachedAtById ?? [:], fetchedAt: snapshot.requestedAt)
    return filtered.isEmpty ? nil : filtered
  }

  // MARK: - 强类型发布

  func rowSignature() -> String {
    "\(TiebaTypedFeedRowOptions.current().layoutSignature)#\(expandedIds.count)#\(usesFeedCards)"
  }

  func republishIfPreferencesChanged() {
    guard !items.isEmpty, rowSignature() != lastRowSignature else { return }
    publish(fresh: true, keepsReadingRow: true)
  }

  func contentSizeDidChange() {
    guard isViewLoaded else { return }
    TiebaTypography.invalidateForSystemContentSizeCategoryChange()
    publish(fresh: true, keepsReadingRow: true)
  }

  func publishFresh() { publish(fresh: true) }

  func publishInPlace() { publish(fresh: false) }

  /// - Parameter keepsReadingRow: 行没换、只是排版变了：整页重载只留得住滚动数值，
  ///   行高一变就对到别的帖子上，所以先记下正在看的那一行，落地后滚回去。
  private func publish(fresh: Bool, keepsReadingRow: Bool = false) {
    lastRowSignature = rowSignature()
    // 记成状态而不是跟着这一次发布走：落地前又点赞、翻页时，要由后一次发布来滚。
    if fresh { readingRow = keepsReadingRow ? list.rowBeingRead : nil }
    let rows = items
    driver.publishTypedFeed(
      fresh: fresh,
      onLanded: { [weak self] in
        guard let self else { return }
        displayedItems = rows
        guard let row = readingRow else { return }
        readingRow = nil
        list.scrollToRow(index: row, animated: false)
      },
      makeInputs: { [weak self] in self?.makeTypedInputs(rows) ?? [] }
    )
  }

  private func makeTypedInputs(_ rows: [TiebaTypedFeedItem]) -> [TiebaTypedFeedRowInput] {
    let options = TiebaTypedFeedRowOptions.current(
      closeMenuOptions: ["dislike", "block", "block-forum", "copy-title"],
      imageContextMenu: true,
      cardContextMenu: true,
      useCardLayout: usesFeedCards
    )
    return rows.map { item in
      TiebaTypedFeedRowInput(
        item: item,
        options: options,
        expanded: expandedIds.contains(item.id)
      )
    }
  }
}
