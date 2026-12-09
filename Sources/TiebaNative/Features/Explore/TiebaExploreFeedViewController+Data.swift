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
        items.append(contentsOf: result.items)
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

  func fetch(page: Int) async throws -> FetchResult {
    let filterAds = TiebaPreferenceSnapshot.bool("filterAdThreads", default: true)
    let loadType = page == 1 ? 1 : 2
    var result = FetchResult()
    switch segment {
    case .personalized:
      let page1 = try await TiebaFeedAPI.personalized(loadType: loadType, page: page)
      result.items = TiebaFeedFilter.visible(page1.items, filterAds: filterAds)
      result.hasMore = page1.hasMore
      // 门槛或屏蔽的吧都可能把一批滤空：任一规则在就补页。
      if !TiebaQualityFilter.load().isEmpty {
        var extra = 0
        while result.items.count < Self.minVisiblePerFetch, result.hasMore,
          extra < Self.maxAutoFillPages
        {
          // 补页失败不影响已拿到的这一页：停止补页，按已有结果返回。
          guard let next = try? await TiebaFeedAPI.personalized(loadType: 2, page: page + extra + 1)
          else { break }
          extra += 1
          result.items += TiebaFeedFilter.visible(next.items, filterAds: filterAds)
          result.hasMore = next.hasMore
        }
        result.pagesConsumed = 1 + extra
      }
    case .concern:
      guard isLoggedIn else { return result }
      let page1 = try await TiebaFeedAPI.userLike(
        pageTag: page == 1 ? "" : pageTag,
        loadType: loadType
      )
      // 关注动态是自己关注的人发的：只按屏蔽的吧过滤，不套质量门槛。
      result.items = TiebaFeedFilter.visible(
        page1.items, filterAds: filterAds, applyQualityThresholds: false)
      result.hasMore = page1.hasMore
      result.pageTag = page1.pageTag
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
