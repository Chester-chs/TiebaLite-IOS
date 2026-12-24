// 吧页交互面：顶栏菜单、列表事件、行/名片动作、关注签到、FAB 按压与滚动驱动
// （原 TiebaForumViewController.swift 拆分而来，函数体逐字节搬运，仅把 private 放宽为
// internal，行为不变）。
import UIKit

extension TiebaForumViewController {
  func barItems() -> [UIBarButtonItem]? {
    // UIKit 语义：下标 0 在最右——视觉从左到右是 [搜索][更多]（与旧实现一致）。
    [moreItem, searchItem]
  }

  func refreshMoreMenu() {
    moreItem.menu = moreMenu()
  }

  func moreMenu() -> UIMenu {
    var actions: [UIMenuElement] = [
      UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
        self?.shareForum()
      },
      UIAction(title: "复制链接", image: UIImage(systemName: "link")) { [weak self] _ in
        TiebaClipboard.setString(TiebaForumLink.forum(self?.forumName ?? ""))
        TiebaSceneHaptics.fire("action-success")
        TiebaStatusPill.shared.show(message: "吧链接已复制到剪贴板", style: .success)
      },
    ]
    actions += boardMenus()
    if isLoggedIn, card?.isLike == true {
      actions.append(
        UIAction(
          title: "取消关注",
          image: UIImage(systemName: "heart.slash"),
          attributes: .destructive
        ) { [weak self] _ in self?.handleFollow() }
      )
    }
    return UIMenu(children: actions)
  }

  /// 当前板块能换的排序和精品分类，选中的打勾。
  func boardMenus() -> [UIMenuElement] {
    guard pagingBuilt, boards.indices.contains(currentTab) else { return [] }
    let board = boards[currentTab]
    var menus: [UIMenuElement] = []
    let sorts = board.sortOptions
    if !sorts.isEmpty {
      let selected = semantics(currentTab).sort
      let items = sorts.map { option in
        UIAction(title: option.title, state: option.id == selected ? .on : .off) { [weak self] _ in
          self?.setSort(option.id)
        }
      }
      menus.append(UIMenu(title: "排序", options: [.displayInline, .singleSelection], children: items))
    }
    // 服务端的分类表里可能自带一项 id 为 0 的「全部」，和固定的第一项重复。
    let choices = classifies.filter { $0.id != "0" }
    if board.supportsClassify, !choices.isEmpty {
      var items = [
        UIAction(title: "全部", state: classifyId == nil ? .on : .off) { [weak self] _ in
          self?.setClassify(nil)
        }
      ]
      for choice in choices {
        items.append(
          UIAction(title: choice.name, state: choice.id == classifyId ? .on : .off) { [weak self] _ in
            self?.setClassify(choice.id)
          }
        )
      }
      let current = selectedClassifyLabel ?? "全部"
      menus.append(UIMenu(title: "精品分类：\(current)", options: .singleSelection, children: items))
    }
    return menus
  }

  func openSearch() {
    guard !forumName.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(
      .forumSearch(name: forumName, forumId: card?.forumId ?? routeForumId)
    )
  }

  func shareForum() {
    let text = "\(forumName)吧\n\(TiebaForumLink.forum(forumName))"
    TiebaShareSheet.present(text: text, from: presenterViewController)
  }

  var presenterViewController: UIViewController { parent ?? self }

  // MARK: - 列表事件

  /// 板块子页转发的事件：先把 currentTab 对齐到该子页（横滑落位后事件可能先于
  /// didAppear 回调到达），再走同一套事件处理，避免两套实现。
  func handleListEvent(_ event: TiebaKindListEvent, boardIndex: Int) {
    if boardIndex != currentTab, boards.indices.contains(boardIndex) {
      // 后台测量落地也会触发滚动事件，离屏列表不能据此把用户切回旧板块。
      switch event {
      case .visibleRangeChange, .reachEnd: return
      default: break
      }
      currentTab = boardIndex
      lastWarmupRange = nil
      boardsBar.setSelected(boardIndex, animated: false)
      updateHeader()
      republishIfStale()
      refreshBoardState(boardIndex)
    }
    handleListEvent(event)
  }

  func handleListEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .rowTap(let index, let region, let actionIndex):
      handleRowTap(index: index, region: region, actionIndex: actionIndex)
    case .menuAction(let index, let action):
      handleMenuAction(index: index, action: action)
    case .mediaAction(let index, _, let action, let url, let originURL):
      handleMediaAction(index: index, action: action, url: url, originURL: originURL)
    case .headerAction(let action, let payload):
      handleHeaderAction(action, payload)
    case .reachEnd:
      // 内容不足一屏时列表自己也会报触底，不能当成用户又滑了一次。
      loadMore(auto: boardLists[currentTab]?.content.isTouchInteractionActive != true)
    case .footerTap:
      loadMore()
    case .visibleRangeChange(let start, let end, _):
      // 可视区预热：进帖首屏图片/首楼提前拉（style/perf：吧页进帖触发点）。
      // B 队 TiebaThreadWarmup 自带 320ms 防抖 + 每轮 2 条，这里只负责给 id。
      scheduleWarmup(start: start, end: end)
    case .refreshRequested:
      load(tab: currentTab, page: 1, userRefresh: true)
    default:
      break
    }
  }

  /// 按下预载：吧内列表按住某帖就开始拉它的首屏（行下标 → 帖子 id 与可视区预热同一来源）。
  func warmThreadOnPress(_ row: Int) {
    let inputs = cachedInputs()
    guard inputs.indices.contains(row) else { return }
    let id = inputs[row].item.id
    guard !id.isEmpty else { return }
    TiebaThreadWarmup.warmNow(id)
  }

  /// 列表可视区变化 → 预热范围内的帖子（只读行缓存，不重派）。
  func scheduleWarmup(start: Int, end: Int) {
    guard end > start else { return }
    // 触发条件收紧：滚动回调每帧都会带同一段可见区间，只有起点移动 ≥3 行
    //（翻过一屏）或终点扩大 ≥6 行（新一批行进入可见区）才重新排一次。
    // TiebaThreadWarmup 自身还有 320ms 合并 + 每轮 2 个上限，这里只去掉重复调用。
    if let last = lastWarmupRange {
      let moved = abs(start - last.start)
      let grew = end - last.end
      if moved < 3, grew < 6 { return }
    }
    let inputs = cachedInputs()
    guard !inputs.isEmpty else { return }
    let range = TiebaFeedPaging.visibleRows(start: start, end: end, count: inputs.count)
    let ids = inputs[range].compactMap { input -> String? in
      input.item.id.isEmpty ? nil : input.item.id
    }
    guard !ids.isEmpty else { return }
    lastWarmupRange = (start, end)
    TiebaThreadWarmup.schedule(ids)
  }

  /// 页头动作（本页页头 = TiebaForumHeaderAction；payload 只带 avatar 的测量矩形）。
  func handleHeaderAction(_ action: TiebaKindListHeaderAction, _ payload: [String: Any]) {
    guard case .forum(let headerAction) = action else { return }
    switch headerAction {
    case .avatar:
      openAvatarViewer(payload)
    case .card:
      openForumDetail()
    case .follow:
      handleFollow()
    case .sign:
      handleSign()
    case .segment(let index):
      switchTab(index)
    case .sort(let value):
      setSort(value)
    case .clearClassify:
      setClassify(nil)
    case .classifyPicker:
      openClassifyPicker()
    }
  }

  /// 旧的写死三档切换入口（页头 .segment）。动态板块模式下页头分段行已隐藏，
  /// 这里只作为回退路径保留：直接转成板块切换。
  func switchTab(_ tab: Int) {
    switchBoard(to: tab, animated: true)
  }

  func handleRowTap(index: Int, region: String, actionIndex: Int?) {
    let inputs = cachedInputs()
    guard inputs.indices.contains(index) else { return }
    let item = inputs[index].item
    switch region {
    case "avatar":
      guard !item.authorId.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: item.authorId))
    case "chip":
      guard !item.forumName.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.forum(name: item.forumName))
    case "showMore":
      guard !item.id.isEmpty, expandedIds.insert(item.id).inserted else { return }
      rowInputsVersion += 1
      TiebaSceneHaptics.fire("toggle")
      publish(fresh: false)
    case "action":
      switch actionIndex {
      case 0: openThread(item)
      case 1: shareThread(item)
      case 2: toggleLike(item)
      default: break
      }
    case "media":
      openThread(item)
    case "quote":
      if let quoteId = item.originThread?.threadId, !quoteId.isEmpty {
        TiebaSceneHaptics.fire("press")
        TiebaNavigator.shared.navigate(.thread(id: quoteId))
      } else {
        openThread(item)
      }
    default:
      openThread(item)
    }
  }

  func handleMenuAction(index: Int, action: String) {
    let inputs = cachedInputs()
    guard inputs.indices.contains(index) else { return }
    let item = inputs[index].item
    switch action {
    case "share":
      shareThread(item)
    case "copy-content":
      copyPostContent(item)
    case "block":
      blockAuthor(item)
    case "dislike":
      presentDislikeSheet(item)
    case "copy-title":
      guard !item.title.isEmpty else { return }
      TiebaClipboard.setString(item.title)
    default:
      break
    }
  }

  func handleMediaAction(index: Int, action: String, url: String?, originURL: String?) {
    let inputs = cachedInputs()
    guard inputs.indices.contains(index) else { return }
    let item = inputs[index].item
    let source = (originURL.flatMap { $0.isEmpty ? nil : $0 }) ?? url ?? ""
    guard !source.isEmpty else { return }
    let forum: String? = item.forumName.isEmpty ? nil : item.forumName
    if action == "save-image" {
      TiebaFeedImageActions.save(url: source, forumName: forum, presenter: presenterViewController)
    } else {
      TiebaFeedImageActions.share(
        url: source,
        forumName: forum,
        presenter: presenterViewController,
        sourceRect: CGRect(x: view.bounds.midX, y: view.bounds.maxY - 40, width: 1, height: 1)
      )
    }
  }

  // MARK: - 行动作

  func presentDislikeSheet(_ item: TiebaTypedFeedItem) {
    TiebaSceneHaptics.fire("sheet-present")
    // 面板开着时列表可能刷新、翻页，提交途中也可能切了板块：只记板块和帖子 id，不记行号。
    let tab = currentTab
    let sheet = TiebaDislikeSheetViewController { [weak self] ids in
      self?.submitDislike(item, tab: tab, ids: ids)
    }
    present(sheet, animated: true)
  }

  func submitDislike(_ item: TiebaTypedFeedItem, tab: Int, ids: String) {
    let threadId = item.id
    guard !threadId.isEmpty else { return }
    Task { @MainActor in
      do {
        try await TiebaFeedAPI.submitDislike(
          threadId: threadId,
          dislikeIds: ids,
          forumId: card?.forumId ?? ""
        )
        TiebaSceneHaptics.fire("action-success")
        guard tab == self.currentTab, let list = self.boardLists[tab],
          let index = self.landedInputs[tab]?.firstIndex(where: { $0.item.id == threadId })
        else {
          self.removeThreads { $0.id == threadId }
          return
        }
        list.content.collapseRowThen(atIndex: index) { [weak self] in
          self?.removeThreads { $0.id == threadId }
        }
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "提交失败，请稍后重试", style: .error)
      }
    }
  }

  /// 从所有板块去掉这些帖子。当前板块马上重排，其余板块切回时由 republishIfStale 更新。
  func removeThreads(where shouldRemove: (TiebaTypedFeedItem) -> Bool) {
    for tab in buckets.indices { buckets[tab].removeAll(where: shouldRemove) }
    for tab in Array(pendingBoardPages.keys) {
      pendingBoardPages[tab]?.result.threads.removeAll(where: shouldRemove)
    }
    rowInputsVersion += 1
    publish(fresh: true)
    if makeTypedInputs().isEmpty { showState(.empty) }
    fillIfEmptied()
  }

  func openThread(_ item: TiebaTypedFeedItem) {
    guard !item.id.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.thread(id: item.id))
  }

  func shareThread(_ item: TiebaTypedFeedItem) {
    guard !item.id.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    let url = "https://tieba.baidu.com/p/\(item.id)"
    TiebaShareSheet.present(
      text: item.title.isEmpty ? url : "\(item.title)\n\(url)",
      from: presenterViewController
    )
  }

  func copyPostContent(_ item: TiebaTypedFeedItem) {
    let text = item.plainTextForCopy
    guard !text.isEmpty else { return }
    TiebaClipboard.setString(text)
    TiebaSceneHaptics.fire("action-success")
    TiebaStatusPill.shared.show(message: "已复制帖子内容", style: .success)
  }

  func toggleLike(_ item: TiebaTypedFeedItem) {
    let id = item.id
    guard !id.isEmpty else { return }
    guard isLoggedIn else {
      promptLogin("请先登录后再操作")
      return
    }
    // 刚点过的那次可能还没重排落地，item 仍是点之前的样子：以最近发布的那一行为准。
    let shown = publishedRows[currentTab]?.inputs.first { $0.item.id == id }?.item ?? item
    let liked = !shown.hasAgree
    var state = likes[id] ?? LikeState(liked: liked)
    let isSubmitting = state.isSubmitting
    state.liked = liked
    state.version += 1
    state.isSubmitting = true
    likes[id] = state
    TiebaSceneHaptics.fire("like")
    applyLike(id: id, liked: liked)
    // 请求在途时再点只改目标状态，等它回来再决定要不要接着提交。各发各的话，先点的那次迟到
    // 失败会把后点的状态和计数也退回去。
    guard !isSubmitting else { return }
    submitLike(item, confirmed: shown.hasAgree)
  }

  /// 把 `likes` 里的目标状态提交给服务端。`confirmed` 是服务端当前的状态，失败时退回它。
  func submitLike(_ item: TiebaTypedFeedItem, confirmed: Bool) {
    let id = item.id
    let threadId = item.threadId.isEmpty ? id : item.threadId
    let knownPostId = item.firstPostId
    let epoch = accountEpoch
    Task { @MainActor in
      var serverState = confirmed
      // 列表没给首楼 id 时要现查；拿帖子 id 顶替会赞到不存在的楼层。
      let postId = await TiebaThreadActionAPI.resolveThreadFirstPostId(
        threadId: threadId, known: knownPostId)
      while self.isCurrentAccount(epoch), let target = self.likes[id], target.liked != serverState {
        var succeeded = true
        do {
          guard let postId else { throw TiebaForumAPIError.invalidResponse }
          try await TiebaThreadActionAPI.setAgree(
            threadId: threadId, postId: postId, agree: target.liked)
        } catch {
          // 「已经点过赞」：目标状态其实已经达成。
          succeeded = TiebaThreadActionAPI.isAlreadyAgreed(error)
        }
        if succeeded { serverState = target.liked }
        // 等结果时换了账号：页面上已经是（或马上换成）别人的状态，这次的成败都不写回去。
        guard self.isCurrentAccount(epoch), let latest = self.likes[id] else { break }
        // 已经离开本页就不出声，否则提示会弹在别的页面上。
        let isShowing = self.viewIfLoaded?.window != nil
        if succeeded, latest.liked == serverState {
          if isShowing {
            TiebaSceneHaptics.fire("action-success")
            TiebaStatusPill.shared.show(message: serverState ? "点赞成功" : "已取消点赞", style: .success)
          }
        } else if !succeeded, latest.version == target.version {
          self.likes[id]?.liked = serverState
          self.applyLike(id: id, liked: serverState)
          if isShowing {
            TiebaSceneHaptics.fire("action-fail")
            TiebaStatusPill.shared.show(message: "点赞失败，请稍后重试", style: .error)
          }
        }
        // 其余是等结果时又点过：旧请求的成败都不算数，回到循环按最后一次点击决定还要不要提交。
      }
      // 换过账号的话整份点赞状态已经清掉重记，这里不能再动。
      guard epoch == self.accountEpoch else { return }
      self.likes[id]?.isSubmitting = false
      self.likes[id]?.settledSeq = self.loadSeq
    }
  }

  /// 同一帖可能在几个板块里各有一份。已经是目标状态的不再加减，否则来回点几次计数就错了。
  func applyLike(id: String, liked: Bool) {
    var changed = false
    for tab in buckets.indices {
      for index in buckets[tab].indices where buckets[tab][index].id == id {
        if buckets[tab][index].setLiked(liked) { changed = true }
      }
    }
    for tab in Array(pendingBoardPages.keys) {
      guard var pending = pendingBoardPages[tab] else { continue }
      for index in pending.result.threads.indices where pending.result.threads[index].id == id {
        pending.result.threads[index].setLiked(liked)
      }
      pendingBoardPages[tab] = pending
    }
    guard changed else { return }
    rowInputsVersion += 1
    publish(fresh: false)
  }

  /// 新数据落地时对一遍点赞。`seq` 是取这份数据的请求序号：点赞还没结果、数据是旧缓存，或请求
  /// 在点赞有结果之前就发出去了，都沿用用户点的状态；其余以服务端为准。
  func reconcileLikes(in threads: inout [TiebaTypedFeedItem], seq: Int, isFromCache: Bool) {
    guard !likes.isEmpty else { return }
    for index in threads.indices {
      let id = threads[index].id
      guard let state = likes[id] else { continue }
      if state.isSubmitting || isFromCache || seq <= state.settledSeq {
        threads[index].setLiked(state.liked)
      } else {
        // 不删记录：别的板块可能还有更早发出的请求没回来，到时要拿这次的结果挡住它。
        likes[id]?.liked = threads[index].hasAgree
        likes[id]?.settledSeq = seq
      }
    }
  }

  func blockAuthor(_ item: TiebaTypedFeedItem) {
    let uid = item.authorId
    guard !uid.isEmpty else { return }
    let name = item.authorNameShow.isEmpty ? item.authorName : item.authorNameShow
    do {
      try TiebaBlockStore.add(
        user: TiebaBlockedUser(id: uid, uid: uid, username: name.isEmpty ? nil : name)
      )
    } catch {
      TiebaSceneHaptics.fire("action-fail")
      return
    }
    TiebaSceneHaptics.fire("action-success")
    removeThreads { $0.authorId == uid }
  }

  // MARK: - 关注 / 签到

  func handleFollow() {
    guard isLoggedIn else {
      promptLogin("请先登录后再操作")
      return
    }
    // 刚换过账号，还不知道这个账号关没关注：先取到再说，不能拿公开资料当「没关注」发出去。
    guard let card, !needsAccountState else {
      reloadCard()
      TiebaStatusPill.shared.show(message: "正在更新关注状态，请稍后再试", style: .info)
      return
    }
    TiebaSceneHaptics.fire("favorite")
    // 先翻页头（关注/已关注按钮与更多菜单同一判据），失败回滚——与主页关注
    // （TiebaUserProfileViewController.toggleFollow）同一条乐观策略：不等网络。
    let wasLike = card.isLike
    self.card?.isLike = !wasLike
    updateHeader()
    let epoch = accountEpoch
    Task { @MainActor in
      // 卡片带的 tbs 优先；否则现取（缺失会向 /c/s/login 续期，对齐旧实现的 tbs 续期判据）
      let tbs = card.tbs.isEmpty ? ((try? await TiebaSession.requireTbs()) ?? "") : card.tbs
      // 请求带的是当前账号的凭据，换了账号就不能再按旧账号的关注状态发；结果回来后同样要核对。
      guard self.isCurrentAccount(epoch) else { return }
      do {
        // 用捕获时的原态分派（card 是值类型快照，但乐观翻转后读它容易误判方向）。
        if wasLike {
          try await TiebaForumFeedAPI.unlike(forumId: card.forumId, forumName: self.forumName, tbs: tbs)
          guard self.isCurrentAccount(epoch) else { return }
          self.card?.isLike = false
          self.updateHeader()
          TiebaStatusPill.shared.show(message: "取消关注成功", style: .success)
        } else {
          let result = try await TiebaForumFeedAPI.like(
            forumId: card.forumId,
            forumName: self.forumName,
            tbs: tbs
          )
          guard self.isCurrentAccount(epoch) else { return }
          self.card?.isLike = true
          if let levelId = result.levelId, levelId > 0 { self.card?.levelId = levelId }
          if let levelName = result.levelName, !levelName.isEmpty { self.card?.levelName = levelName }
          if let curScore = result.curScore { self.card?.curScore = curScore }
          if let levelupScore = result.levelupScore { self.card?.levelupScore = levelupScore }
          if let memberSum = result.memberSum, memberSum > 0 { self.card?.memberCount = memberSum }
          self.updateHeader()
          let text = (result.memberSum ?? 0) > 0
            ? "关注成功，本吧会员\(TiebaForumFormat.count(result.memberSum ?? 0))人"
            : "关注成功"
          TiebaStatusPill.shared.show(message: text, style: .success)
        }
        (self.parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
        self.refreshMoreMenu()
      } catch {
        guard self.isCurrentAccount(epoch) else { return }
        // 回滚乐观翻转：按钮/菜单一起回到原态，再报错。
        self.card?.isLike = wasLike
        self.updateHeader()
        TiebaSceneHaptics.fire("action-fail")
        let message = (error as? TiebaViewModelError)?.message ?? "网络错误，请稍后重试"
        TiebaStatusPill.shared.show(message: message, style: .error)
      }
    }
  }

  func handleSign() {
    guard isLoggedIn else {
      promptLogin("请先登录")
      return
    }
    // 「已签到」也能点：页面开着过了零点，昨天的勾号不算数，校正后接着签今天的。
    refreshSignState()
    guard let card, !needsAccountState else { return }
    if card.isSignIn {
      TiebaStatusPill.shared.show(message: "今天已经签到过了", style: .success)
      return
    }
    guard !isSubmittingSign else { return }
    isSubmittingSign = true
    TiebaSceneHaptics.fire("action-success")
    // 换号或跨天后才返回的结果不能记到新账号、新一天名下。
    let epoch = accountEpoch
    let generation = TiebaFollowedForums.generation
    let day = TiebaFollowedForums.today()
    Task { @MainActor in
      // 换号时标记已经清过，之后它归新账号的签到用。
      defer { if epoch == self.accountEpoch { self.isSubmittingSign = false } }
      // 卡片带的 tbs 优先；否则现取（缺失会向 /c/s/login 续期，对齐旧实现的 tbs 续期判据）
      let tbs = card.tbs.isEmpty ? ((try? await TiebaSession.requireTbs()) ?? "") : card.tbs
      guard self.isCurrentAccount(epoch) else { return }
      do {
        let outcome = try await TiebaForumFeedAPI.sign(
          forumName: self.forumName,
          tbs: tbs,
          forumId: card.forumId
        )
        guard self.isCurrentAccount(epoch), generation == TiebaFollowedForums.generation,
          day == TiebaFollowedForums.today()
        else { return }
        // 「我的」、签到页和关注列表共用这份勾号。
        TiebaFollowedForums.markSigned([card.forumId], generation: generation)
        if case .signed(let exp) = outcome {
          self.markSigned(exp: exp)
          TiebaStatusPill.shared.show(
            message: exp > 0 ? "签到成功，经验+\(exp)" : "签到成功",
            style: .success
          )
        } else {
          // 别处已经签过：只补勾号，连续天数和经验等下次刷新。
          self.card?.isSignIn = true
          self.updateHeader()
          TiebaStatusPill.shared.show(message: "今天已经签到过了", style: .success)
        }
      } catch {
        guard self.isCurrentAccount(epoch) else { return }
        let reason = (error as? TiebaViewModelError)?.message
          ?? (error as? TiebaSignSummary.BatchError)?.message ?? ""
        TiebaStatusPill.shared.show(
          message: reason.isEmpty ? "签到失败，请稍后重试" : "签到失败：\(reason)", style: .error
        )
      }
    }
  }

  /// 原 markForumSigned：签到态立即上卡，经验直接加进进度（否则要等下次加载）。
  func markSigned(exp: Int) {
    card?.isSignIn = true
    // 先读后写：`card?.x = (card?.x ?? 0) + n` 的读写重叠会触发独占访问错误。
    let contSign = (card?.contSignNum ?? 0) + 1
    card?.contSignNum = contSign
    if exp > 0 {
      let curScore = (card?.curScore ?? 0) + exp
      card?.curScore = curScore
    }
    updateHeader()
  }

  /// 名片上的签到状态只管取到它的那一天（北京时间）：页面开着过了零点，昨天的勾号就不算数。
  /// 在「我的」或签到页签过的，以关注列表里今天的勾号为准。返回显示有没有变。
  @discardableResult
  func syncSignState() -> Bool {
    guard let current = card, !needsAccountState else { return false }
    let today = TiebaFollowedForums.today()
    let isSigned = current.isSignIn && current.signDay == today
      || TiebaFollowedForums.currentSnapshot()?
        .contains(where: { $0.forumId == current.forumId && $0.isSign }) == true
    card?.signDay = today
    guard isSigned != current.isSignIn else { return false }
    card?.isSignIn = isSigned
    return true
  }

  /// 回到本页、回到前台、过了零点或点签到时核对一次，变了才重画页头。
  func refreshSignState() {
    if syncSignState() { updateHeader() }
  }

  func promptLogin(_ message: String) {
    let alert = UIAlertController(title: "提示", message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "去登录", style: .default) { _ in
      TiebaNavigator.shared.navigate(.login)
    })
    presenterViewController.present(alert, animated: true)
  }

  // MARK: - 吧名片动作

  func openAvatarViewer(_ payload: [String: Any]) {
    guard let card, let url = TiebaSimpleRowParser.avatarURL(card.avatar), !card.avatar.isEmpty else {
      return
    }
    TiebaSceneHaptics.fire("press")
    // payload 只带页头测量的头像矩形（协议约定的唯一字典通路）→ 转场取测量值。
    TiebaPhotoBrowser.present(
      items: [
        TiebaPhotoItem(
          url: url,
          thumbUrl: url,
          isLong: false,
          width: 0,
          height: 0
        )
      ],
      initialIndex: 0,
      transition: TiebaPhotoTransition(
        frame: TiebaPhotoTransition.measuredFrame(in: payload),
        contextTitle: "\(forumName)吧"
      )
    )
  }

  func openForumDetail() {
    guard !forumName.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(
      .forumDetail(name: forumName, forumId: card?.forumId ?? routeForumId)
    )
  }

  /// 换排序只管当前板块：别的板块已经按原来的顺序翻了几页，跟着换会前后对不上。
  func setSort(_ value: Int) {
    guard value != semantics(currentTab).sort else { return }
    TiebaSceneHaptics.fire("toggle")
    boardSorts[currentTab] = value
    resetBoard(currentTab)
    updateHeader()
    load(tab: currentTab, page: 1)
  }

  func setClassify(_ id: String?) {
    guard id != classifyId else { return }
    TiebaSceneHaptics.fire("toggle")
    classifyId = id
    let goodTab = boards.firstIndex { $0.kind == .good } ?? 2
    guard boards.indices.contains(goodTab) else { return }
    // 旧分类的在途请求一并作废，避免分类来回切时旧键挡住新分类请求（审计 B3：取消而非静默丢弃）。
    resetBoard(goodTab)
    updateHeader()
    if currentTab == goodTab { load(tab: goodTab, page: 1) }
  }

  func openClassifyPicker() {
    let sheet = TiebaForumClassifySheetViewController(classifies: classifies, selectedId: classifyId) {
      [weak self] id in
      self?.setClassify(id)
    }
    presenterViewController.present(sheet, animated: true)
  }

  func handleFabPress() {
    switch fabFunction {
    case "back_to_top":
      revealFabIfHidden()
      boardLists[currentTab]?.scrollToTop(animated: true)
    default:
      refreshFromFab()
    }
  }

  /// FAB 刷新：回顶 + 重拉当前分段（原实现还伪造 -60 偏移强拉刷新控件，原生不必）。
  func refreshFromFab() {
    if lastScrollY > 1 { boardLists[currentTab]?.scrollToTop(animated: true) }
    revealFabIfHidden()
    animateRefreshGlyph()
    load(tab: currentTab, page: 1, userRefresh: true)
  }

  @objc func fabTouchDown() {
    guard fabHidden == false else { return }
    if fabPressActive == false {
      fabPressActive = true
      // 原生 prominentGlass 自带按压反馈，不再手写缩放。
      TiebaSceneHaptics.fire("press")
    }
  }

  @objc func fabTouchUp() {
    fabPressActive = false
  }

  /// FAB 的按压/回弹与显隐共用一个表示层 transform：先读 presentation 当前值，

  func handleScroll(_ scrollView: UIScrollView) {
    let y = scrollView.contentOffset.y
    lastScrollY = y
    let isAtTop = y <= 1
    if isAtTop {
      let wasFabHidden = fabHidden
      revealFabIfHidden()
      if wasAtTop == false, wasFabHidden == false, fab.isHidden == false,
         fab.layer.animation(forKey: "tieba.fab.presentation") == nil {
        TiebaInteractiveMotion.pulse(fab, from: 0.94)
      }
      fabDirectionGate.reset()
    }
    wasAtTop = isAtTop
    // 累积方向门：一次同向滚动只翻一次；这里只做 O(1) 状态机，不触发布局/材质创建。
    guard fabFunction != "hide" else {
      fabDirectionGate.reset()
      return
    }
    guard let direction = fabDirectionGate.update(scrollView: scrollView) else { return }
    switch direction {
    case .forward:
      hideFabIfVisible()
    case .backward:
      revealFabIfHidden()
    }
  }

  // MARK: - 浏览记录（原 recordForumVisit；incognitoMode 下不记）

  func recordVisitIfNeeded() {
    guard !recordedVisit, !forumName.isEmpty else { return }
    guard !TiebaPreferenceSnapshot.bool("incognitoMode", default: false) else { return }
    recordedVisit = true
    let forumId = card?.forumId ?? routeForumId
    let avatar = card?.avatar ?? ""
    let name = forumName
    let values: [[String: Any]] = [
      ["v": "forum"], ["v": ""], ["v": forumId], ["v": name],
      ["v": avatar], ["v": "\(name)吧"], ["v": ""], ["v": ""],
      ["v": Int(Date().timeIntervalSince1970 * 1000)],
    ]
    Task.detached(priority: .utility) {
      let database = TiebaSQLite.mainDatabase
      _ = try? TiebaSQLite.shared.run(
        database: database,
        sql: "DELETE FROM visit_history WHERE type = ? AND forum_name = ?",
        params: [["v": "forum"], ["v": name]]
      )
      _ = try? TiebaSQLite.shared.run(
        database: database,
        sql: """
          INSERT INTO visit_history (
            type, thread_id, forum_id, forum_name, avatar, title, author_name, author_portrait, timestamp
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        params: values
      )
      _ = try? TiebaSQLite.shared.run(
        database: database,
        sql: """
          DELETE FROM visit_history WHERE id NOT IN (
            SELECT id FROM visit_history ORDER BY timestamp DESC, id DESC LIMIT ?
          )
          """,
        params: [["v": 200]]
      )
    }
  }
}

private extension TiebaTypedFeedItem {
  /// 改红心并同步计数；本来就是这个状态时不动，返回 false。
  @discardableResult
  mutating func setLiked(_ liked: Bool) -> Bool {
    guard hasAgree != liked else { return false }
    hasAgree = liked
    zanNum = max(0, zanNum + (liked ? 1 : -1))
    return true
  }
}
