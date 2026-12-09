// 发现流控制器 · 数据面（纯强类型 TiebaTypedFeedItem，零 [String: Any]）
import UIKit

extension TiebaExploreFeedViewController {
  // MARK: - 数据

  func reload() {
    guard !isLoading else {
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
    loadGeneration += 1
    isLoading = true
    if items.isEmpty { showState(.loading) }
    Task { @MainActor in
      defer {
        isLoading = false
        isUserRefresh = false
        list.endRefreshing()
      }
      do {
        let result = try await fetch(page: 1)
        pageTag = result.pageTag
        items = result.items
        hasMore = result.hasMore
        page = 1 + result.pagesConsumed
        lastLoadedAt = Date()
        isLoadingMore = false
        TiebaFeedAPI.saveSnapshot(items, segment: segment.rawValue)
        publishFresh()
        if items.isEmpty {
          cancelPendingTopAnchorRefresh()
          showState(emptyState, animated: true)
        } else {
          list.footerState = hasMore ? .more : .none
          showList()
        }
        if isUserRefresh { TiebaSceneHaptics.fire("action-success") }
      } catch {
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
    guard hasMore, !isLoading, !isLoadingMore, page > 1 else { return }
    isLoadingMore = true
    list.footerState = .loading
    let generation = loadGeneration
    Task { @MainActor in
      var didFail = false
      defer {
        isLoadingMore = false
        if generation == loadGeneration {
          list.footerState = didFail ? .retry : (hasMore ? .more : .none)
        } else {
          list.footerState = hasMore ? .more : .none
        }
      }
      do {
        let result = try await fetch(page: page)
        guard generation == loadGeneration else { return }
        page += result.pagesConsumed
        pageTag = result.pageTag
        hasMore = result.hasMore
        // 与已展示的去重：补页并发拉取时，服务端可能把同一帖推两次。
        let shown = Set(items.lazy.map(\.id).filter { !$0.isEmpty })
        items.append(contentsOf: result.items.filter { $0.id.isEmpty || !shown.contains($0.id) })
        publishFresh()
      } catch {
        guard generation == loadGeneration else { return }
        didFail = true
        TiebaStatusPill.shared.show(message: "加载失败", style: .error)
      }
    }
  }

  struct FetchResult {
    var items: [TiebaTypedFeedItem] = []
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
      // 没登录拿不到关注的吧列表：这一段退回系统推荐（与「推荐」同一套门槛与补页）。
      guard isLoggedIn else { return try await fetchPersonalized(page: page, filterAds: filterAds) }
      do {
        let feed = try await TiebaFollowedFeed.page(
          page, filterAds: filterAds, mixRecommendations: TiebaFollowedFeed.mixesRecommendations)
        var result = FetchResult()
        result.items = feed.items
        result.hasMore = feed.hasMore
        return result
      } catch {
        // 拿不到关注列表（如登录过期）或这批吧都没加载出来：「关注的吧为主」退回系统推荐；
        // 「只看关注的吧」如实报错。被取消（换页 / 重新加载）不算失败，不退回。
        if Task.isCancelled || TiebaFollowedFeed.mode == "followedOnly" { throw error }
        return try await fetchPersonalized(page: page, filterAds: filterAds)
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
        var succeeded = 0
        for next in [try? await secondPage, try? await thirdPage] {
          guard let next else { continue }
          succeeded += 1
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
        // 页码只按拉成功的页推进（与原先「失败就停、下次重试」一致）；
        // 重试时拉回的重复帖子由去重挡掉。
        result.pagesConsumed = 1 + succeeded
      }
    }
    return result
  }

  func seedItems() -> [TiebaTypedFeedItem]? {
    let snapshot = TiebaFeedAPI.cachedSnapshot(segment: segment.rawValue)
    guard !snapshot.isEmpty else { return nil }
    let filtered = TiebaFeedFilter.visible(
      snapshot,
      filterAds: TiebaPreferenceSnapshot.bool("filterAdThreads", default: true),
      applyQualityThresholds: segment == .personalized
    )
    return filtered.isEmpty ? nil : filtered
  }

  // MARK: - 强类型发布

  func rowSignature() -> String {
    let options = TiebaTypedFeedRowOptions.current()
    return "\(options.fontScale)#\(options.hideMedia)#\(options.showIpLocation)"
      + "#\(options.showBothUsername)#\(options.timestampStyle)#\(options.imageGridLayout)#\(expandedIds.count)"
  }

  func republishIfPreferencesChanged() {
    guard !items.isEmpty, rowSignature() != lastRowSignature else { return }
    publishFresh()
  }

  func contentSizeDidChange() {
    guard isViewLoaded else { return }
    TiebaTypography.invalidateForSystemContentSizeCategoryChange()
    publishFresh()
  }

  func publishFresh() {
    lastRowSignature = rowSignature()
    driver.publishTypedFeed(fresh: true, makeInputs: { [weak self] in self?.makeTypedInputs() ?? [] })
  }

  func publishInPlace() {
    lastRowSignature = rowSignature()
    driver.publishTypedFeed(fresh: false, makeInputs: { [weak self] in self?.makeTypedInputs() ?? [] })
  }

  func makeTypedInputs() -> [TiebaTypedFeedRowInput] {
    let options = TiebaTypedFeedRowOptions.current(
      closeMenuOptions: ["dislike", "block", "block-forum", "copy-title"],
      imageContextMenu: true,
      cardContextMenu: true
    )
    return items.map { item in
      TiebaTypedFeedRowInput(
        item: item,
        options: options,
        expanded: expandedIds.contains(item.id)
      )
    }
  }
}
