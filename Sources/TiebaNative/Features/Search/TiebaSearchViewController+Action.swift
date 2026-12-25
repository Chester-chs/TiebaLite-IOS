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
    let sheet = TiebaDislikeSheetViewController { [weak self] ids in
      self?.submitDislike(hit, ids: ids)
    }
    present(sheet, animated: true)
  }

  private func submitDislike(_ hit: TiebaSearchAPI.ThreadHit, ids: String) {
    guard !hit.id.isEmpty else { return }
    let forumId = hit.item.forumId
    Task { @MainActor in
      do {
        try await TiebaFeedAPI.submitDislike(
          threadId: hit.id,
          dislikeIds: ids,
          forumId: forumId
        )
        TiebaSceneHaptics.fire("action-success")
        // 等面板和请求期间可能已经换词、翻页：按 id 找它现在在屏上的位置，不用当时的行号。
        let remove: () -> Void = { [weak self] in self?.removeThreadHit(id: hit.id) }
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
    applyLike(id: id, liked: next)
    // 搜索接口不给首楼 id，由提交器按需去帖子首页取。
    likeSubmitter.submit(
      threadId: id,
      knownFirstPostId: current.item.firstPostId,
      liked: next
    ) { [weak self] outcome in
      guard let self else { return }
      applyLike(id: id, liked: outcome.liked)
      outcome.announce(on: self, in: view)
    }
  }

  func applyLike(id: String, liked: Bool) {
    var changed = false
    for index in threadHits.indices where threadHits[index].id == id {
      if threadHits[index].item.setLiked(liked) {
        if liked, !threadHits[index].isLikeKnown { threadHits[index].mayCountLikeTwice = true }
        changed = true
      } else if !liked, !threadHits[index].isLikeKnown {
        // 以前赞过、刚在别处取消：接口给的赞数里还算着自己那一个。
        threadHits[index].item.zanNum = max(0, threadHits[index].item.zanNum - 1)
        changed = true
      }
      threadHits[index].isLikeKnown = true
    }
    if changed, activeTab == .thread { publish(fresh: false) }
  }

  /// 搜索接口不说自己赞没赞过，结果一律按没赞显示。服务端回「点过赞」时，接口给的赞数里
  /// 已经有自己这一个，点亮红心时加的 1 要减回去。没加过的（比如刚重新搜的）不动。
  func removeCountedLike(id: String) {
    var changed = false
    for index in threadHits.indices
    where threadHits[index].id == id && threadHits[index].mayCountLikeTwice {
      threadHits[index].mayCountLikeTwice = false
      let item = threadHits[index].item
      let count = max(item.hasAgree ? 1 : 0, item.zanNum - 1)
      guard count != item.zanNum else { continue }
      threadHits[index].item.zanNum = count
      changed = true
    }
    if changed, activeTab == .thread { publish(fresh: false) }
  }

  /// 换了账号：去掉上一个账号的红心。赞数不动，那些赞还在。
  func clearLikes() {
    for index in threadHits.indices {
      threadHits[index].isLikeKnown = false
      threadHits[index].mayCountLikeTwice = false
    }
    guard threadHits.contains(where: { $0.item.hasAgree }) else { return }
    for index in threadHits.indices { threadHits[index].item.hasAgree = false }
    if activeTab == .thread { publish(fresh: false) }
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
