// TiebaSearchViewController 的动作片（由 TiebaSearchViewController.swift 拆出，逐字搬运；
// 成员跨文件可见性只在确实被引用的那一处放宽）。
//
// 列表事件分发（点行/菜单/媒体）、拉黑与点踩、点赞、跳转与分享，以及 UISearchBarDelegate。

import UIKit

extension TiebaSearchViewController {

  // MARK: - 事件

  func handleEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .rowTap(let index, let region, let actionIndex):
      handleRowTap(index: index, region: region, actionIndex: actionIndex)
    case .menuAction(let index, let action):
      handleMenuAction(index: index, action: action)
    case .mediaAction(let index, _, let action, let url, let originURL):
      handleMediaAction(index: index, action: action, url: url, originURL: originURL)
    case .reachEnd, .footerTap:
      loadMore()
    case .visibleRangeChange(let start, let end, let count):
      // 滚动停稳后预热可见的前两条帖子（issue #16 第 4 点：进帖更快）。
      let range = TiebaFeedPaging.visibleRows(start: start, end: end, count: displayedRows.count)
      let ids = displayedRows[range].compactMap { row -> String? in
        guard case .thread(let hit) = row, !hit.id.isEmpty else { return nil }
        return hit.id
      }
      guard !ids.isEmpty else { return }
      TiebaThreadWarmup.schedule(ids)
      // 距页尾 ≤4 行时预取下一页，用户滚到底时直接发布（issue #16 第 4 点）。
      prefetchNextPageIfNeeded(visibleEnd: end, total: count)
    case .refreshRequested:
      isUserRefresh = true
      // 下拉刷新 = 用户主动要最新结果：丢掉进程内搜索页缓存，否则会拿回 5 分钟内的旧结果。
      TiebaSearchAPI.clearThreadPageCache()
      runSearch(reset: true)
    default:
      break
    }
  }

  private func handleRowTap(index: Int, region: String, actionIndex: Int?) {
    guard displayedRows.indices.contains(index) else { return }
    switch displayedRows[index] {
    case .thread(let thread):
      switch region {
      case "chip":
        guard !thread.item.forumName.isEmpty else { return }
        TiebaNavigator.shared.navigate(.forum(name: thread.item.forumName))
      case "action":
        switch actionIndex {
        case 1: shareThread(thread)
        case 2: toggleLike(thread)
        default: openThread(thread)
        }
      case "showMore":
        guard !thread.id.isEmpty, expandedIds.insert(thread.id).inserted else { return }
        TiebaSceneHaptics.fire("toggle")
        // 只有这一条变高：同页重发，其他卡片不重载（与其他页面的展开一致）。
        publish(fresh: false)
      case "quote":
        if let quoteId = thread.item.originThread?.threadId, !quoteId.isEmpty {
          TiebaSceneHaptics.fire("press")
          TiebaNavigator.shared.navigate(.thread(id: quoteId))
        } else {
          openThread(thread)
        }
      default:
        openThread(thread)
      }
    case .forum(let name):
      guard !name.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.forum(name: name))
    case .user(let uid):
      guard !uid.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: uid))
    }
  }

  private func displayedThread(at index: Int) -> TiebaSearchAPI.ThreadHit? {
    guard displayedRows.indices.contains(index), case .thread(let hit) = displayedRows[index]
    else { return nil }
    return hit
  }

  private func handleMenuAction(index: Int, action: String) {
    guard let thread = displayedThread(at: index) else { return }
    switch action {
    case "block":
      blockAuthor(thread)
    case "dislike":
      presentDislikeSheet(thread)
    case "copy-title":
      guard !thread.item.title.isEmpty else { return }
      TiebaClipboard.setString(thread.item.title)
    default:
      break
    }
  }

  /// 行内图片长按菜单（保存照片 / 分享照片）：url 优先 originURL（空串按缺省，
  /// 与旧 payload 判读同）。
  private func handleMediaAction(index: Int, action: String, url: String?, originURL: String?) {
    guard let thread = displayedThread(at: index) else { return }
    let source = (originURL.flatMap { $0.isEmpty ? nil : $0 }) ?? url ?? ""
    guard !source.isEmpty else { return }
    let forumName = thread.item.forumName
    if action == "save-image" {
      TiebaFeedImageActions.save(url: source, forumName: forumName, presenter: self)
    } else {
      TiebaFeedImageActions.share(
        url: source,
        forumName: forumName,
        presenter: self,
        sourceRect: CGRect(x: view.bounds.midX, y: view.bounds.maxY - 40, width: 1, height: 1)
      )
    }
  }

  /// 不感兴趣：原因面板 → 上报 → 折叠退场（与动态流同一面板类/上报接口）。
  private func presentDislikeSheet(_ hit: TiebaSearchAPI.ThreadHit) {
    TiebaSceneHaptics.fire("sheet-present")
    let owner = TiebaInteractionAccount.current
    let sheet = TiebaDislikeSheetViewController { [weak self] ids in
      self?.submitDislike(hit, ids: ids, owner: owner)
    }
    present(sheet, animated: true)
  }

  private func submitDislike(
    _ hit: TiebaSearchAPI.ThreadHit, ids: String, owner: TiebaInteractionAccount
  ) {
    guard !hit.id.isEmpty else { return }
    let forumId = hit.item.forumId
    Task { @MainActor in
      guard owner.isCurrent else { return }
      do {
        try await TiebaFeedAPI.submitDislike(
          threadId: hit.id,
          dislikeIds: ids,
          forumId: forumId, owner: owner
        )
        guard owner.isCurrent else { return }
        TiebaSceneHaptics.fire("action-success")
        // 等面板和请求期间可能已经换词、翻页：按 id 找它现在在屏上的位置，不用当时的行号。
        let remove: () -> Void = { [weak self] in
          guard owner.isCurrent else { return }
          self?.removeThreadHit(id: hit.id)
        }
        let displayedIndex = displayedRows.firstIndex { row in
          guard case .thread(let shown) = row else { return false }
          return shown.id == hit.id
        }
        guard let displayedIndex else {
          remove()
          return
        }
        // 先折叠再删（旧实现的折叠 id + 360ms 兜底）：下面卡片等新快照补位。
        list.collapseRowThen(atIndex: displayedIndex, remove: remove)
      } catch {
        guard owner.isCurrent else { return }
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "提交失败，请稍后重试", style: .error, in: view)
      }
    }
  }

  private func openThread(_ hit: TiebaSearchAPI.ThreadHit) {
    guard !hit.id.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.thread(id: hit.id))
  }

  private func shareThread(_ hit: TiebaSearchAPI.ThreadHit) {
    let url = "https://tieba.baidu.com/p/\(hit.id)"
    let title = hit.item.title
    TiebaShareSheet.present(text: title.isEmpty ? url : "\(title)\n\(url)", from: self)
  }

  /// 从结果里删掉一条帖子；新一轮搜索已经清空结果时什么都不做，不去盖它的加载态。
  private func removeThreadHit(id: String) {
    guard threadHits.contains(where: { $0.id == id }) else { return }
    threadHits.removeAll { $0.id == id }
    guard activeTab == .thread else { return }
    publish(fresh: true)
    guard threadHits.isEmpty else { return }
    revealPending = false
    showState(.empty(image: "doc.text.magnifyingglass", text: emptyText, retryTitle: "重试"))
  }

  private func toggleLike(_ hit: TiebaSearchAPI.ThreadHit) {
    let id = hit.id
    // 屏上这一行可能还没换成最新数据：点赞态以当前数据为准。
    guard !id.isEmpty, let current = threadHits.first(where: { $0.id == id }) else { return }
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    let next = !current.item.hasAgree
    TiebaSceneHaptics.fire("like")
    // 搜索接口不给首楼 id，由提交器按需去帖子首页取。
    likeSubmitter.submit(
      threadId: id,
      knownFirstPostId: current.item.firstPostId,
      liked: next, total: current.item.zanNum
    ) { [weak self] outcome in
      // 红心和赞数已经由 onLikeChange、onLikeUnknown 改过。
      guard let self else { return }
      outcome.announce(on: self, in: view)
    }
  }

  func applyLike(id: String, liked: Bool) {
    let check = likeSubmitter.overlappingLike(threadId: id, since: 0)?.needsCountCheck == true
    let submitter = likeSubmitter
    let settled = submitter.overlappingLike(threadId: id, since: submitter.mark) == nil
    let known = submitter.knownLike(threadId: id)
    updateLikes(id: id) { hit in
      if settled, let pending = hit.pendingCount {
        hit.pendingCount = nil
        if submitter.overlappingLike(threadId: id, since: pending.mark) == nil, let known {
          hit.reading = TiebaLikeReading(total: pending.total, includesMe: known.confirmed)
          hit.needsCountCheck = false
        }
      }
      if check { hit.needsCountCheck = true }
      if !hit.needsCountCheck { hit.reading.firstChange(to: liked) }
      hit.showLike(liked)
    }
    checkCountAfterSubmission(id: id)
  }

  /// 服务端回「点过赞」：接口给的赞数里早就有自己这一个。
  func noteAlreadyLiked(id: String) {
    updateLikes(id: id) { hit in
      hit.reading.includesMe = true
      hit.showLike(hit.item.hasAgree)
    }
  }

  /// 点赞没成功：退回接口给的样子，自己赞没赞过还是不知道。
  func forgetLike(id: String) {
    updateLikes(id: id) { hit in
      if let pending = hit.pendingCount {
        hit.reading = TiebaLikeReading(total: pending.total, includesMe: nil)
        hit.pendingCount = nil
      }
      hit.reading.includesMe = nil
      hit.needsCountCheck = false
      hit.showLike(false)
    }
  }

  private func updateLikes(id: String, _ change: (inout TiebaSearchAPI.ThreadHit) -> Void) {
    prefetched?.update(id: id, change: change)
    var changed = false
    for index in threadHits.indices where threadHits[index].id == id {
      let before = threadHits[index].item
      change(&threadHits[index])
      let after = threadHits[index].item
      if after.hasAgree != before.hasAgree || after.zanNum != before.zanNum { changed = true }
    }
    if changed, activeTab == .thread { publish(fresh: false) }
  }

  /// 主页没有赞数，原态未知时直接取消也无法推断总数里是否已有这一个。
  /// 待本帖空闲后单独取真实总数，绝不替换结果页或改变顺序。
  func checkCountAfterSubmission(id: String) {
    let mark = likeSubmitter.mark
    let generation = threadGeneration
    guard likeSubmitter.overlappingLike(threadId: id, since: mark) == nil else { return }
    Task { @MainActor [weak self] in
      guard let self, generation == threadGeneration,
            threadHits.contains(where: { $0.id == id && $0.needsCountCheck })
            || prefetched?.hits.contains(where: { $0.id == id && $0.needsCountCheck }) == true
      else { return }
      guard let result = try? await TiebaThreadAPI.page(
        threadId: id, page: 1, postId: nil, seeLz: false, sort: .asc,
        preferCache: false, cacheNotBefore: TiebaPageCache.nowMilliseconds()
      ), let info = result.thread, info.id == id, generation == threadGeneration,
         likeSubmitter.overlappingLike(threadId: id, since: mark) == nil,
         likeSubmitter.knownLike(threadId: id)?.confirmed == info.hasAgree else { return }
      updateLikes(id: id) { hit in
        guard hit.needsCountCheck else { return }
        hit.needsCountCheck = false
        hit.reading = TiebaLikeReading(total: Double(info.zanNum), includesMe: info.hasAgree)
        hit.showLike(info.hasAgree)
      }
    }
  }

  private func blockAuthor(_ hit: TiebaSearchAPI.ThreadHit) {
    let uid = hit.item.authorId
    guard !uid.isEmpty else { return }
    let name = hit.item.authorName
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
    removeThreadHit(id: hit.id)
  }
}

// MARK: - UISearchBarDelegate

extension TiebaSearchViewController: UISearchBarDelegate {
  func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
    // 编辑态决定历史/建议区可见性（聚焦显示建议，收起键盘回结果）。
    updateChrome()
    scheduleSuggestions(for: searchText)
    refreshSuggestionDisplay()
  }

  func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
    updateChrome()
    refreshSuggestionDisplay()
  }

  func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
    updateChrome()
  }

  func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
    searchBar.resignFirstResponder()
    commit(searchBar.text ?? "")
  }

  /// 「贴 / 吧 / 人」= 系统 scope bar 的选中项（替代旧实现自绘分段行）。
  func searchBar(_ searchBar: UISearchBar, selectedScopeButtonIndexDidChange selectedScope: Int) {
    handleScopeChange(selectedScope)
  }

  func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
    // 系统搜索控制器的取消既清文本又收起搜索态（scope bar 一并消失）；
    // 空文本点取消 = 返回上一屏（旧实现交互保留）。
    if (searchBar.text ?? "").isEmpty {
      TiebaNavigator.shared.goBack()
      return
    }
    searchBar.text = ""
    suggestTask?.cancel()
    remoteSuggestions = []
    refreshHistory()
    updateChrome()
  }
}
