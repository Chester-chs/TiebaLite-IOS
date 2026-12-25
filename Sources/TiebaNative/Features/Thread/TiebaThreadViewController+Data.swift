// TiebaThreadViewController 的数据片（由 TiebaThreadViewController.swift 拆出，逐字搬运；
// 成员跨文件可见性只在确实被引用的那一处放宽）。
//
// 网络请求 / 分页 / 统一发布 / 首屏两段发布 / 行模型测量与指纹；
// 与同目录 +Action（行事件与动作）、+Layout（外观与滚动）一起构成原 1292 行巨石。

import UIKit

extension TiebaThreadViewController {

  /// 只看楼主 / 排序：只重取回复（主贴卡与工具栏整块不动，也不出现骨架）。
  /// 与 reload() 的区别只有两点：keepMain（不覆盖钉住的主贴）与不换页键。
  func reloadReplies() {
    // 点了就换：作废在飞的旧请求（代际自增）而不是被 isLoading 挡回去——挡回去的话
    // 药丸已显示新档位、列表还是上一次的内容（用户实证"残留切换前的内容"）。
    loadGeneration += 1
    let generation = loadGeneration
    let edits = editRevision
    isLoading = true
    isLoadingMore = false
    // 换档要等一次服务端往返（~1.3s）：期间挂个 spinner 药丸，否则点完界面毫无反应
    //（用户实证"没有加载动画"）。
    pill.show(text: "正在加载", progress: nil)
    Task { @MainActor in
      defer {
        // 连着换档时旧的那次不管收尾，规则同 reload。
        if generation == self.loadGeneration {
          self.isLoading = false
          self.list.endRefreshing()
        }
      }
      do {
        let page = try await TiebaThreadAPI.page(
          threadId: self.threadId,
          page: TiebaThreadPaging.first(descending: self.sort == .desc),
          postId: nil,
          seeLz: self.seeLz,
          sort: self.sort,
          // 换排序/只看楼主是用户显式动作，他要的是按新档位重新拉一遍，不吃缓存。
          preferCache: false,
          // 断网时也不退回旧缓存：几小时前的一页会被当成换档成功。
          cacheNotBefore: TiebaPageCache.nowMilliseconds()
        )
        guard self.isCurrent(generation) else { return }
        self.apply(
          page, replacing: true, generation: generation, editsBefore: edits, keepMain: true)
        self.pill.hide()
      } catch {
        guard self.isCurrent(generation) else { return }
        // 列表还是上一档的内容：选项退回去，按钮不谎报，同一档也能再点一次。
        self.seeLz = self.landedSeeLz
        self.sort = self.landedSort
        self.pill.hide()
        self.recoverAfterFailedReplace()
        if self.isOnScreen { self.showNotice(success: false, text: "加载失败") }
      }
    }
  }

  func jump(to page: Int) {
    guard !isLoading else { return }
    isLoading = true
    isLoadingMore = false
    loadGeneration += 1
    let generation = loadGeneration
    let edits = editRevision
    Task { @MainActor in
      let response = try? await TiebaThreadAPI.page(
        threadId: self.threadId,
        page: page,
        postId: nil,
        seeLz: self.seeLz,
        sort: self.sort,
        cacheNotBefore: self.listFetchedAt
      )
      guard self.isCurrent(generation) else { return }
      defer { self.isLoading = false }
      // 页码超出范围时服务端会回别的页：没跳成就留着原来的列表和页码。
      guard let result = response,
            TiebaThreadPaging.matches(requested: page, current: result.current, total: result.total)
      else {
        self.recoverAfterFailedReplace()
        if self.isOnScreen { self.showNotice(success: false, text: "跳转失败") }
        return
      }
      self.apply(result, replacing: true, generation: generation, editsBefore: edits)
      self.list.scrollToTop(animated: true)
    }
  }

  /// keepMain = 只看楼主/正序倒序的"只换回复"：主贴引用与页键都不动（换页键会让
  /// 列表走整页 reload，观感像整页重新加载了一遍——用户实证）。
  /// editsBefore = 发请求时的 editRevision：之后在本机点的赞、投的票，响应里还没有。
  func apply(
    _ response: TiebaThreadPage,
    replacing: Bool,
    generation: Int,
    editsBefore: Int,
    keepMain: Bool = false
  ) {
    guard generation == loadGeneration else { return }
    var page = response
    var trimmed = false
    postsRevision += 1
    restoreLocalState(in: &page, since: editsBefore)
    if replacing {
      listFetchedAt = page.fetchedAt
      landedSeeLz = seeLz
      landedSort = sort
      let anchor = postId
      isPartialAnchorPage = anchor != nil
      postId = nil
      // 消息里的 pid 也可能是楼中楼的回复：落到带着它的那一层。
      landingPostId = anchor.flatMap { anchor in
        page.posts.first { post in
          post.id == anchor || post.subPosts.contains { $0.id == anchor }
        }?.id
      }
      thread = page.thread ?? thread
      if let info = page.thread {
        // 刚在本机点过的以账本为准，其余以服务端为准（从收藏页进来的见 favoritesHintUid）。
        isCollected = TiebaThreadLedger.shared.value(
          for: ledgerKey(.collect), since: editsBefore, fetchedAt: page.fetchedAt)
          ?? (info.isCollected || favoritesHintUid == accountUid)
      }
      // 楼主楼恒按 floor == 1 定位；倒序/只看楼主时服务端可能整页都不回吐楼主楼，
      // 那就保留上一份钉住的主贴（换掉 = 主贴卡整块消失，用户实证"切排序主贴没了"）。
      // 拿整页第一条顶替只限普通方式打开的第 1 页：带锚点或跳到后面的页，第一条是普通回复。
      let op = page.posts.first { $0.floor == 1 }
      if keepMain {
        // 屏上的主贴是顶替的（见下），等到真首楼就换过来。
        if let op, mainPost?.floor != 1 { mainPost = op }
      } else if let op = op ?? (anchor == nil && page.current <= 1 ? page.posts.first : nil) {
        mainPost = op
      }
      posts = Self.uniquePosts(page.posts, excluding: Set([mainPost?.id].compactMap { $0 }))
      scrollsToReplies = keepMain
      restoresReadingPosition = false
      autoFilledPages = 0
      owesBlockedLanding = false
    } else {
      isPartialAnchorPage = false
      // 翻页回来的帖子信息可能比屏上的旧（点赞数、已赞、回复数）：只在还没有时补上。
      if thread == nil { thread = page.thread }
      // 服务端每页都会回吐楼主楼层：按 id 去重（主贴单独钉着，不进回复数组）。
      var known = Set(posts.map(\.id))
      if let mainId = mainPost?.id { known.insert(mainId) }
      posts.append(contentsOf: Self.uniquePosts(page.posts, excluding: known))
      if posts.count > Self.maxPosts {
        posts = Array(posts.suffix(Self.maxPosts))
        // 裁尾丢头会整体前移既有行下标，而快照标识是位置身份 (pageKey#index)：必须视同
        // 整页替换（换页键重测），否则屏上 cell 还显旧楼、行内事件已指向别的楼。
        trimmed = true
        restoresReadingPosition = true
      }
    }
    currentPage = page.current
    totalPages = page.total
    hasMore = page.hasMore
    if posts.isEmpty, page.hasMore {
      hasMore = true
    }
    // 主贴是钉住的：没有回复时不能走整页空态（那会把主贴卡一起藏起来——用户
    // 实证"点只看楼主后整页变暂无回复、连主贴都没了"），只在页脚说明。
    if posts.isEmpty, mainPost == nil {
      showState(.empty)
    } else {
      showList()
      list.footerState = restingFooter
      // ⚠️ 只有"整页替换"才换页键。loadMore 是**追加**：换键 = 快照里所有
      // item 标识 (pageKey#index) 全变 → TiebaKindListView 走 applySnapshotUsingReloadData，
      // 可见楼层 cell 全部回收重建（每行 UITextView 全文重排 10-30ms、图片请求重发、
      // 可见 GIF 从第 0 帧重播、滚动位置可能弹动）。
      // 同页键 + 行数变化走的是另一条路（TiebaKindListView.setPage 的 isSamePage 分支）：
      // diff 追加 + 可见行重配 → 页码等行内内容照样刷新，但 cell 不重建。
      publish(fresh: (replacing && !keepMain) || trimmed)
    }
    floatingBar.configure(
      hasAgree: thread?.hasAgree ?? false,
      zanNum: thread?.zanNum ?? 0,
      isCollected: isCollected,
      palette: list.palette.base
    )
    recordVisitIfNeeded()
    if let host = parent as? TiebaRouteHostViewController { host.syncNativeScreenChrome() }
    #if DEBUG
    if ProcessInfo.processInfo.environment["TIEBA_UI_OPEN_SUBPOSTS"] == "1",
      didAutoOpenSubposts == false,
      let post = posts.first
    {
      didAutoOpenSubposts = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
        self?.openSubPosts(post)
      }
    }
    #endif
  }

  /// 请求在途时本机改过的赞 / 踩 / 投票，响应里还是改之前的样子：这些楼层沿用本机状态，
  /// 其中赞再按账本对一遍（楼中楼里点的、还没等到结果的也在账本里）。
  private func restoreLocalState(in page: inout TiebaThreadPage, since revision: Int) {
    let ledger = TiebaThreadLedger.shared
    for index in page.posts.indices {
      let id = page.posts[index].id
      if keepsLocalState(id, since: revision), let local = sourcePost(id: id) {
        page.posts[index].adoptInteraction(from: local)
      }
      if let liked = ledger.value(for: ledgerKey(.postLike(id)), since: revision) {
        page.posts[index].setAgree(liked)
      }
    }
    if isEdited(Self.threadAgreeKey, since: revision), let local = thread {
      page.thread?.hasAgree = local.hasAgree
      page.thread?.zanNum = local.zanNum
    }
    if let info = page.thread, !isEdited(Self.threadAgreeKey, since: revision) {
      ledger.observeLike(info.hasAgree, for: ledgerKey(.threadLike), since: revision, fetchedAt: page.fetchedAt)
    }
    // 进帖时可能消费的是事先预热的那一份；按这份数据的取回时间比较。
    if let liked = ledger.value(
      for: ledgerKey(.threadLike), since: revision, fetchedAt: page.fetchedAt
    ) {
      page.thread?.setAgree(liked)
    }
  }

  /// 一次后台测量的结果。每次测量各返回一份，互不共享。
  private struct PreparedThreadPage: Sendable {
    var models: [TiebaPostRowModel]
    var posts: [TiebaThreadPost]
    var identities: [TiebaRowDiff.Entry.Identity]
    var fingerprints: [String: String]
  }

  /// 主贴行除了楼层内容还要看的两样：标题（改标题会换行）和工具栏（换档要重配按钮）。
  struct MainRowContext: Sendable {
    let title: String
    let toolbar: String
  }

  /// 一行的内容指纹（模型复用判据）和列表身份。整页发布与单行重建都从这里取，两边必须一致。
  /// main 只给主贴行传；普通回复的身份与标题、工具栏无关。
  nonisolated static func rowKeys(
    for post: TiebaThreadPost,
    main: MainRowContext?
  ) -> (fingerprint: String, identity: TiebaRowDiff.Entry.Identity) {
    let content = TiebaPostRowIdentity.fingerprint(of: post)
    guard let main else { return (content, TiebaPostRowIdentity.make(post, fingerprint: content)) }
    let fingerprint = "\(content)|title:\(main.title)"
    // 切换只看楼主或排序时，正文没变，主帖上的按钮却要跟着新模型重配。
    let identity = TiebaPostRowIdentity.make(
      post, fingerprint: "\(fingerprint)|toolbar:\(main.toolbar)")
    return (fingerprint, identity)
  }

  /// publish 的统一实现。
  ///
  /// - Parameter samePageAppend: true = 走 `TiebaRowPageDriver.appendPrepared` 同页增量
  ///   入口（首屏尾批）：页键不变、不做 fresh/appendOnly 判定；false = 常规
  ///   `publishPrepared`（fresh 换键 / appendOnly 判据都归它）。
  func publish(fresh: Bool, samePageAppend: Bool) {
    // 行来源 = 钉住的主贴（第 0 行）+ 回复；主贴卡与回复工具栏只挂在第 0 行上。
    let allSource = threadPageSource
    // 首包之前、换号清空之后也会因为宽度或主题变化走到这里：没有内容就不发布空页。
    guard !allSource.isEmpty else { return }
    // [B5] 首屏两段发布（见 scheduleFirstScreenTailAppend）：首次填充整页时第一段只发
    // 「主贴 + 前 4 楼」，骨架据此先撤；其余楼层后台测完后经同页增量入口补齐。
    if fresh { cancelFirstScreenStaging() }
    // 重推（宽度就位 / 换宽度）也可能发生在首屏落地之前，所以不看 fresh。要滚到某一楼时
    // 不分段：那一楼多半不在头批里。
    let staging = !samePageAppend && !hasLandedFirstPage && landingPostId == nil
      && allSource.count > firstScreenHeadCount
    if staging { firstScreenStagingActive = true }
    let source = staging ? Array(allSource.prefix(firstScreenHeadCount)) : allSource
    let generation = loadGeneration
    // 纯追加判据：新行以旧行**逐行为前缀**（只比 id，O(行数) 的整数比较）。
    // 加载下一页时成立 ⇒ 驱动不换页键 ⇒ diffable 只 insert 尾部，既有 cell 不销毁。
    // 内容变化（点赞/编辑/换排序）由内容身份 diffable 处理，不该靠换页键 ——
    // 换键是整页 reload，而那恰好发生在"滚到底加载下一页"这一刻。
    let previousIds = lastPublishedModels.map(\.post.id)
    let appendOnly =
      !previousIds.isEmpty
      && source.count >= previousIds.count
      && zip(source, previousIds).allSatisfy { $0.id == $1 }
    let threadAuthorId = thread?.authorId ?? ""
    let forumName = thread?.forumName ?? ""
    let threadTitle = thread?.title ?? ""
    let mainId = mainPost?.id
    // 进帖转场的配对 id 在跨域之前算好（detached 块里不读 self）。
    let heroThreadId = threadId
    let toolbar = toolbarModel()
    let preferences = TiebaPostPreferences.load()
    let blockFilter = TiebaPostBlockFilter.load()
    let palette = list.palette.base
    let accountUid = TiebaBackgroundSnapshot.shared.uid
    let hideBlocked = TiebaPreferenceSnapshot.bool("hideBlockedContent", default: false)
    // 行复用输入：上一轮模型/指纹 + 宽度/工具栏（变化即全量重造）。
    // 工具栏指纹**不含页码**：翻页只刷工具栏，见下面 toolbarFingerprint 的注释。
    let previousById = Dictionary(
      lastPublishedModels.map { ($0.post.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let previousFingerprints = lastPublishedFingerprints
    let previousWidth = lastPublishedWidth
    let previousToolbar = lastPublishedToolbar
    // 页码**不进**指纹：翻页只改工具栏那行文案，主贴行的行高/plan/正文都不变。
    // 进了指纹就是每翻一页把主贴卡重建 + 重测一次（正文一次完整 CoreText 排版）。
    let toolbarFingerprint = "\(toolbar.replyNum)|\(toolbar.seeLz)|\(toolbar.sort.rawValue)"
    let mainContext = MainRowContext(title: threadTitle, toolbar: toolbarFingerprint)
    let editsBefore = editRevision
    let epoch = accountEpoch
    let revision = postsRevision
    let prepare: @Sendable (String, CGFloat) -> PreparedThreadPage = { key, width in
      var models: [TiebaPostRowModel] = []
      var kept: [TiebaThreadPost] = []
      var identities: [TiebaRowDiff.Entry.Identity] = []
      var fingerprints: [String: String] = [:]
      for post in source {
        // 主贴缺失（深链落中间页/切排序）时第 0 行不能顶替成主贴：它会被渲染成主贴卡
        //（放大头像、注入标题、挂主帖工具栏）并躲过下面的 hideBlocked 过滤 —— 与 apply() 同口径。
        let isMain = mainId.map { $0 == post.id } ?? false
        if hideBlocked, !isMain {
          if blockFilter.isUserBlocked(uid: post.authorId, name: post.authorName) { continue }
          if blockFilter.isContentBlocked(post.plainText) { continue }
        }
        // 内容指纹只算一次：既是模型复用判据，也是 diffable/帧高缓存的内容身份来源。
        // 页码不在里面，仍走下方的局部刷新。
        let keys = Self.rowKeys(for: post, main: isMain ? mainContext : nil)
        fingerprints[post.id] = keys.fingerprint
        identities.append(keys.identity)
        // 未变行复用：同一 id、行指纹相同、宽度与主贴工具栏未变 → 上一份模型
        // 原样复用（emoji 升级缓存/plan/测量全部继承，零重测）。
        if width == previousWidth,
           let prev = previousById[post.id],
           previousFingerprints[post.id] == keys.fingerprint,
           (!isMain || toolbarFingerprint == previousToolbar)
        {
          models.append(prev)
          kept.append(post)
          continue
        }
        models.append(TiebaPostRowModel(
          pageKey: key,
          index: models.count,
          post: post,
          isMain: isMain,
          canDelete: !accountUid.isEmpty && post.authorId == accountUid,
          threadAuthorId: threadAuthorId,
          toolbar: isMain ? toolbar : nil,
          preferences: preferences,
          blockFilter: blockFilter,
          palette: palette,
          forumName: forumName,
          containerWidth: width,
          title: threadTitle,
          // 进帖转场的目标端：只有主贴卡参与配对（回复卡不配对，避免与
          // 列表里的行抢同一个 id）。
          heroThreadId: isMain ? heroThreadId : nil
        ))
        kept.append(post)
      }
      return PreparedThreadPage(
        models: models, posts: kept, identities: identities, fingerprints: fingerprints)
    }
    let land: @MainActor (String, PreparedThreadPage) -> Void = { [weak self] key, prepared in
      // 测量途中换了账号：这份还是上一个账号的。
      guard let self, self.accountEpoch == epoch else { return }
      // 量完发现全被屏蔽，但用户又在跳页或换档了：屏上还是更早那一页，先别动它。
      if prepared.models.isEmpty, generation != self.loadGeneration {
        if self.isLoading {
          self.owesBlockedLanding = true
        } else if revision == self.postsRevision {
          // 那次已经失败了，不会再有人来补：手上还是这批回复，按现在的代次再走一遍。
          self.publish(fresh: false)
        }
        return
      }
      self.owesBlockedLanding = false
      var page = prepared
      // 测量期间点的赞、投的票只改了数据源：先补上再上屏，不然红心会灭一下又亮。
      if self.editRevision != editsBefore {
        self.refreshEditedRows(in: &page, since: editsBefore, main: mainContext)
      }
      let anchor = self.restoresReadingPosition
        ? self.readingAnchor(within: Set(page.posts.map(\.id)))
        : nil
      self.hasLandedFirstPage = true
      self.rowPosts = page.posts
      self.lastPublishedModels = page.models
      self.lastPublishedFingerprints = page.fingerprints
      self.lastPublishedIdentities = page.identities
      self.lastPublishedWidth = self.driver.publishedWidth
      self.lastPublishedToolbar = toolbarFingerprint
      // 复用主贴行时把新页码就地写回模型：主贴行沿用同一实例，行视图的 apply 会按身份
      // 提前返回，页码只能走「就地更新 + 只刷工具栏」；写回放在 MainActor 上，
      // 避免后台测量线程去动行视图已经持有的模型。
      if let main = page.models.first(where: { $0.isMain }) { main.updateToolbar(toolbar) }
      guard !page.models.isEmpty else {
        self.landBlockedPage(stagedHeadKey: staging ? key : nil, generation: generation)
        return
      }
      self.autoFilledPages = 0
      TiebaPostRowMetrics.shared.prepare(pageKey: key, models: page.models)
      TiebaKindRowPages.shared.publish(
        pageKey: key, kinds: Array(repeating: .post, count: page.models.count))
      self.list.setPage(pageKey: key, identities: page.identities)
      // 主贴行（下标 0）的模型实例没换，重配时 apply 直接返回 —— 页码必须显式只刷工具栏，
      // 否则翻页后工具栏还停在上一个页码。
      self.list.refreshToolbar(index: 0)
      if self.restoresReadingPosition || self.scrollsToReplies {
        self.settleScrollPosition(readingAnchor: anchor)
      }
      self.scrollToLandingPostIfNeeded()
      self.refreshMediaVisibility()
      // [B5] 头批（主贴 + 前 4 楼）已上屏：让帧后把其余楼层经同页增量入口补齐。
      if staging {
        self.scheduleFirstScreenTailAppend(headKey: key, generation: generation)
      }
    }
    // 重推按当前数据重新发布：这次的闭包里装的是旧数据，原样再跑会把之后点的赞退回去。
    let replay: @MainActor () -> Void = { [weak self] in self?.publish(fresh: false) }
    if samePageAppend {
      driver.appendPrepared(prepare: prepare, land: land, replay: replay)
    } else {
      driver.publishPrepared(
        fresh: fresh, appendOnly: appendOnly, prepare: prepare, land: land, replay: replay)
    }
  }

  /// 没有主贴（从中间某页进来），这批回复又全被屏蔽规则藏掉了。列表没有行就不会露出来，
  /// 也报不了触底，要在这里接着往后找；连着几页都没有就停下，由用户点「继续加载」。
  private func landBlockedPage(stagedHeadKey: String?, generation: Int) {
    scrollsToReplies = false
    restoresReadingPosition = false
    // 只是首屏头几楼没有，后面的楼层还没测。
    if let stagedHeadKey {
      owesBlockedLanding = true
      scheduleFirstScreenTailAppend(headKey: stagedHeadKey, generation: generation)
      return
    }
    // 上一页的行还在列表里：不拿掉的话，下次 showList 会先把它们露出来。
    list.setPage(pageKey: "\(pageKey)-cleared")
    refreshMediaVisibility()
    if hasMore, autoFilledPages < Self.maxAutoFilledPages {
      autoFilledPages += 1
      showState(.loading)
      loadMore()
    } else {
      showState(.blocked(canLoadMore: hasMore))
    }
  }

  /// 把测量期间改过的楼层换成当前状态（通常只有一两行，直接在主线程补测）。
  private func refreshEditedRows(
    in page: inout PreparedThreadPage,
    since revision: Int,
    main: MainRowContext
  ) {
    for index in page.posts.indices where isEdited(page.posts[index].id, since: revision) {
      guard let current = sourcePost(id: page.posts[index].id),
            !current.hasSameInteraction(as: page.posts[index])
      else { continue }
      let model = TiebaPostRowModel(replacing: page.models[index], post: current)
      let keys = Self.rowKeys(for: current, main: model.isMain ? main : nil)
      page.models[index] = model
      page.posts[index] = current
      page.identities[index] = keys.identity
      page.fingerprints[current.id] = keys.fingerprint
    }
  }

  /// 首屏第一段发布的行数：有主贴卡时 = 主贴 + 前 4 楼；深链没有主贴时 = 前 4 楼。
  private var firstScreenHeadCount: Int {
    (mainPost == nil ? 0 : 1) + Self.firstScreenReplyHeadCount
  }

  /// 当前行来源 = 钉住的主贴（第 0 行）+ 回复。首屏两段发布与尾批校验共用。
  private var threadPageSource: [TiebaThreadPost] {
    (mainPost.map { [$0] } ?? []) + posts
  }

  /// 取消渐进发布（下一趟 fresh 发布直接对齐全量）。
  func cancelFirstScreenStaging() {
    firstScreenTailTask?.cancel()
    firstScreenTailTask = nil
    firstScreenStagingActive = false
  }

  /// 首屏尾批（两段发布的第二段）：头批已上屏、让过一帧后，把**其余楼层**交给
  /// `TiebaRowPageDriver.appendPrepared` 同页增量入口 —— 后台 prepare 按内容指纹/宽度
  /// 复用头批模型（不重测），只测新增行；落地时 diffable 只在尾部 insert，既有行不重建、
  /// 滚动位置不动。旋转/分屏的同页重推按当前数据源造整页，不会只剩头批那几行。
  ///
  /// 为什么不一次发全量：一次 publish 的 prepare 在后台把整页所有行测完才 land，首屏
  /// 16 楼 = 主贴正文 + 15 楼正文的 CoreText 串行排版，几十到上百毫秒；骨架要等它
  /// land 才撤。两段后首帧只要 5 行就能出，剩余楼层在用户看首屏的同时补齐。
  private func scheduleFirstScreenTailAppend(headKey: String, generation: Int) {
    guard firstScreenStagingActive, firstScreenTailTask == nil else { return }
    firstScreenTailTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.firstScreenFrameDelay)
      guard let self else { return }
      defer {
        self.firstScreenTailTask = nil
        self.firstScreenStagingActive = false
      }
      // 期间数据被整页替换（切排序/只看楼主/返回重载）：本轮作废，由新代际自己发。
      guard !Task.isCancelled,
            generation == self.loadGeneration,
            self.pageKey == headKey,
            self.threadPageSource.count > self.firstScreenHeadCount
      else { return }
      self.publish(fresh: false, samePageAppend: true)
    }
  }

  /// 用容器宽预置 driver 的宽度闸门（首帧布局趟之前就位：数据先到时不必等布局再
  /// 补发一次发布）。
  ///
  /// 与基类 viewDidLayoutSubviews 用**同一算式**（行宽 = 容器宽 − 2×列内缩）：此时
  /// list 还没布局、bounds 为 0，用 view.bounds 顶替；`columnInset` 按同一容器宽
  /// 算，保证与布局趟读回的值一致。拿不到宽度（0）就跳过，退回基类的常规路径。
  func primeDriverWidthIfNeeded() {
    guard driver.publishedWidth == 0 else { return }
    let containerWidth = view.bounds.width
    guard containerWidth > 0 else { return }
    let inset = TiebaLayout.columnInset(for: containerWidth)
    driver.updateWidth(containerWidth - inset * 2)
  }

  /// 档位取列表实际对应的那一档：换档请求还没回来、或者失败了，按钮都不能先变。
  private func toolbarModel() -> TiebaPostToolbarModel {
    TiebaPostToolbarModel(
      replyNum: thread?.replyNum ?? 0,
      pageLabel: totalPages > 1 ? "\(max(currentPage, 1))/\(totalPages)页" : nil,
      seeLz: landedSeeLz,
      sort: landedSort
    )
  }
}
