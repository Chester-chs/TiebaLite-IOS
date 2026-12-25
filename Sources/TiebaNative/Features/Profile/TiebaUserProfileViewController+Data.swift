// TiebaUserProfileViewController 的 数据 分片（由 TiebaUserProfileViewController.swift 逐字拆出，行为与原实现完全一致）。
// 拆分纪律：只搬方法/嵌套类型；跨文件访问的 private 成员已放宽为 internal。
import UIKit

extension TiebaUserProfileViewController {
  // MARK: - 数据

  @objc func reload() {
    guard !isLoading else {
      list.endRefreshing()
      return
    }
    guard !uid.isEmpty else {
      list.endRefreshing()
      showState(.error("缺少用户 ID"))
      return
    }
    isLoading = true
    if detail == nil { showState(.loading) }
    let epoch = accountEpoch
    let revision = followRevision
    Task { @MainActor in
      defer {
        // 途中换了账号：标记已经归新账号那一次。
        if epoch == accountEpoch {
          isLoading = false
          isUserRefresh = false
          list.endRefreshing()
        }
      }
      // 列表 tab 校正要在并发前定下来（loadList 一进去就读 activeTab）：回复 tab
      // 只在本人主页存在，别人的主页被指到 replies 时回落贴子（旧实现同判据）。
      if uid != TiebaBackgroundSnapshot.shared.uid, activeTab == "replies" { activeTab = "threads" }
      // 资料卡与第一页列表**并发**（原来 profile → userpost 串两个 RTT，首屏白等
      // 一个来回）。两边都回来后各走各的落地：列表落地在 loadList 里。
      async let profileTask = TiebaProfileAPI.profile(uid: uid)
      async let listTask: Void = loadList(reset: true)
      do {
        let result = try await profileTask
        guard epoch == accountEpoch else { return }
        detail = result
        awaitsAccountState = false
        // 请求途中点过关注：以刚才的操作为准。
        if revision == followRevision, !isSubmittingFollow { isFollowing = result.isConcerned }
        isOwn = result.uid == TiebaBackgroundSnapshot.shared.uid
        if !isOwn, activeTab == "replies" { activeTab = "threads" }
        // 行还没测量落地时不让位：列表行由 loadList 另路发布，数据到手 ≠ 行能画，
        // 这里提前让位就是页头先画出来、正文空白。
        list.revealWhenReady { [weak self] in
          self?.stateView.isHidden = true
          self?.skeletonView.isHidden = true
          self?.list.isHidden = false
        }
        syncHeader()
        loadForumCardIfNeeded()
        // 标题来自资料卡（路由表标题为空），到数据后让壳重刷一次。
        (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
        await listTask
        if isUserRefresh { TiebaSceneHaptics.fire("toggle") }
      } catch {
        guard epoch == accountEpoch else { return }
        if detail == nil {
          showState(.error(error.localizedDescription))
        } else {
          TiebaStatusPill.shared.show(message: "主页信息刷新失败", style: .error)
          // 不等它的话，任务一结束列表请求就被取消了。整页都没出来时不等，好让「重试」马上能点。
          await listTask
        }
      }
    }
  }

  /// 列表加载（reset = 回第 1 页；否则追加下一页）。
  func loadList(reset: Bool) async {
    let seq = reset ? (loadSeq + 1) : loadSeq
    if reset { loadSeq += 1 }
    let tab = activeTab
    if reset, rows.isEmpty, listPhase != .loading {
      listPhase = .loading
      publish(fresh: true)
    }
    let targetPage = reset ? 1 : page + 1
    do {
      let result = try await fetch(tab: tab, page: targetPage)
      guard seq == loadSeq, tab == activeTab else { return }
      if reset {
        rows = result.rows
        rowItems = result.items
        page = 1
        expandedKeys.removeAll()
      } else {
        rows.append(contentsOf: result.rows)
        // 与 rows 严格同序同步追加：rowItems 曾是「整表替换」，翻到第 2 页后
        // 前半段行的点击索引会错位/越界（上一页数据被新页 items 顶掉）。
        rowItems.append(contentsOf: result.items)
        page = targetPage
      }
      hasMore = result.hasMore
      listPhase = .loaded
      // 吧头像补齐（userPost 不下发吧头像）：命中先写回行，未命中异步拉取后重推。
      if tab != "forums" {
        fillCachedForumAvatars()
        ensureForumAvatars(seq: seq, tab: tab)
      }
      // 分页同页键重推（换页键会整页重测）；刷新/切 tab 才换页键。
      publish(fresh: reset)
      list.footerState = hasMore ? .more : .none
    } catch {
      guard seq == loadSeq, tab == activeTab, !Task.isCancelled else { return }
      if reset {
        TiebaStatusPill.shared.show(message: error.localizedDescription, style: .error)
        // 刷新失败：已经看到的帖子留着，页码没动，还能接着往下翻。
        guard rows.isEmpty else {
          list.footerState = hasMore ? .more : .none
          return
        }
        hasMore = false
        listPhase = .failed
        publish(fresh: true)
        // 重试在占位行上，页脚不再叠一颗。
        list.footerState = .none
      } else {
        // 翻页失败：页脚留唯一一颗可点的「重试」（点它 = 再触发一次 loadMore）。
        list.footerState = .retry
        TiebaStatusPill.shared.show(message: "加载失败", style: .error)
      }
    }
  }

  struct FetchResult {
    var rows: [TiebaTypedKindRow]
    var items: [ProfileRowItem]
    var hasMore: Bool
  }

  func fetch(tab: String, page: Int) async throws -> FetchResult {
    switch tab {
    case "forums":
      let result = try await TiebaProfileAPI.likedForums(uid: uid, page: page)
      let theme = TiebaTypedSimpleRowColors.currentTheme()
      return FetchResult(
        rows: result.items.map { forumRow($0, theme: theme) },
        items: result.items.map { .forum($0) },
        hasMore: result.hasMore
      )
    default:
      var result = try await TiebaProfileAPI.posts(
        uid: uid,
        page: page,
        isThread: tab == "threads",
        detail: detail
      )
      for index in result.items.indices {
        result.items[index].hasAgree =
          likeSubmitter.knownLike(threadId: result.items[index].threadId)?.shown == true
      }
      let options = postRowOptions()
      let prepared: [TiebaTypedKindRow] = result.items.map { item in
        .feed(TiebaTypedFeedRowInput(
          item: item,
          options: options,
          expanded: expandedKeys.contains(rowKey(item)),
          timeType: "create",
          flushContent: true
        ))
      }
      return FetchResult(
        rows: prepared,
        items: result.items.map { .post($0) },
        hasMore: result.hasMore
      )
    }
  }

  func postRowOptions() -> TiebaTypedFeedRowOptions {
    TiebaTypedFeedRowOptions.current(
      // 自己的主页不给「屏蔽作者」：屏蔽自己会让自己的帖子到处消失。
      closeMenuOptions: uid == TiebaBackgroundSnapshot.shared.uid
        ? ["copy-title"] : ["block", "copy-title"],
      imageContextMenu: true,
      cardContextMenu: false
    )
  }

  func rowKey(_ item: TiebaTypedFeedItem) -> String {
    "\(item.threadId)-\(item.firstPostId)"
  }

  func ensureForumAvatars(seq: Int, tab: String) {
    let entries: [(forumId: String, forumName: String)] = rows.compactMap { row in
      guard case .feed(let input) = row else { return nil }
      return (forumId: input.item.forumId, forumName: input.item.forumName)
    }
    let pending = TiebaForumAvatarCache.entries(from: entries)
    guard !pending.isEmpty else { return }
    TiebaForumAvatarCache.shared.ensure(entries: pending) { [weak self] in
      guard let self, self.loadSeq == seq, self.activeTab == tab else { return }
      self.scheduleAvatarRepublish(seq: seq, tab: tab)
    }
  }

  func scheduleAvatarRepublish(seq: Int, tab: String) {
    avatarRepublishWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.loadSeq == seq, self.activeTab == tab, !self.rows.isEmpty
      else { return }
      self.fillCachedForumAvatars()
      // 只是给几行补头像：换页键会整页重载，把已经往下翻的位置带偏。
      self.publish(fresh: self.driver.pageKey.isEmpty)
    }
    avatarRepublishWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
  }

  func fillCachedForumAvatars() {
    for index in rows.indices {
      guard case .feed(var input) = rows[index],
        input.item.forumAvatar.isEmpty,
        let key = TiebaForumAvatarCache.key(forumId: input.item.forumId, forumName: input.item.forumName)
      else { continue }
      let avatar = TiebaForumAvatarCache.shared.cached(key: key)
      if !avatar.isEmpty {
        input.item.forumAvatar = avatar
        rows[index] = .feed(input)
      }
    }
  }

  func forumRow(_ forum: TiebaProfileForum, theme: TiebaTypedSimpleRowColors) -> TiebaTypedKindRow {
    .simple(TiebaTypedSimpleRow(
      variant: .user,
      a11y: "\(forum.forumName)吧",
      title: "\(forum.forumName)吧",
      subtitle: forum.levelName,
      avatar: forum.avatar,
      avatarInitial: String(forum.forumName.prefix(2)),
      showsChevron: true,
      marginV: Double(TiebaDesignSystem.Space.xs),
      paddingH: Double(Metrics.contentInsetH),
      paddingV: 12,
      gap: Double(TiebaDesignSystem.Space.s),
      radius: Double(TiebaDesignSystem.Radius.card),
      avatarSize: 36,
      subtitleMarginTop: Double(TiebaDesignSystem.Space.xxs),
      titleSize: 14,
      titleWeight: 600,
      subtitleSize: 11,
      subtitleWeight: 400,
      colors: theme
    ))
  }

  // MARK: - 强类型发布

  /// 整页发布的唯一入口。fresh = false 是同页原地重测（翻页、展开长文、点赞、补头像），不跳滚动位置。
  /// - Parameter keepsReadingRow: 行没换、只是排版变了：先记下正在看的那一行，落地后滚回去
  ///   （与推荐流同款，见 TiebaKindListContentView.rowBeingRead）。
  func publish(fresh: Bool, keepsReadingRow: Bool = false) {
    list.horizontalInset = 0
    driver.updateWidth(list.bounds.width - list.horizontalInset * 2)
    lastRowSignature = TiebaTypedFeedRowOptions.current().layoutSignature
    // 记成状态而不是跟着这一次发布走：落地前又点赞、翻页时，要由后一次发布来滚。
    if fresh { readingRow = keepsReadingRow ? list.rowBeingRead : nil }
    // 两份在同一刻取，行号才对得上；驱动按宽度重推时用的也是这一份。
    let typedRows = displayRows()
    let displayed = displayedRowsSnapshot()
    driver.publishTypedRows(
      fresh: fresh,
      onLanded: { [weak self] in
        guard let self else { return }
        displayedRows = displayed
        guard let row = readingRow else { return }
        readingRow = nil
        list.scrollToRow(index: row, animated: false)
      },
      makeRows: { typedRows }
    )
  }

  func displayRows() -> [TiebaTypedKindRow] {
    let content = rows.isEmpty ? emptyRows() : rows
    guard let cardRow = forumCardRow else { return content }
    return [cardRow] + content
  }

  /// 与 displayRows 逐行同序的行内容。
  private func displayedRowsSnapshot() -> [DisplayedRow] {
    var result: [DisplayedRow] = forumCard == nil ? [] : [.forumCard]
    guard !rows.isEmpty else { return result + [.placeholder] }
    for (row, source) in zip(rows, rowItems) {
      if case .feed(let input) = row {
        result.append(.content(.post(input.item)))
      } else {
        result.append(.content(source))
      }
    }
    return result
  }

  /// 逐条改帖子行，真的有行变了才重发。
  func updatePosts(_ change: (inout TiebaTypedFeedRowInput) -> Bool) {
    var changed = false
    for index in rows.indices {
      guard case .feed(var input) = rows[index] else { continue }
      guard change(&input) else { continue }
      rows[index] = .feed(input)
      changed = true
    }
    if changed { publish(fresh: false) }
  }

  /// 帖子行的排版偏好在拉数据时就写进了行里，变化后要逐行换成新的再重发。
  /// 「关注的吧」的行里没有这份选项（字号在造行时现取），没有一行要换也照样重发。
  func republishIfPreferencesChanged() {
    let options = postRowOptions()
    guard !rows.isEmpty || !displayedRows.isEmpty,
      options.layoutSignature != lastRowSignature
    else { return }
    for index in rows.indices {
      guard case .feed(var input) = rows[index] else { continue }
      input.options = options
      rows[index] = .feed(input)
    }
    // 资料卡的字号在建视图时就定了，资料没变它不会自己重建。
    list.refreshHeaderForContentSizeChange()
    publish(fresh: true, keepsReadingRow: true)
  }

  var forumCardRow: TiebaTypedKindRow? {
    guard let card = forumCard else { return nil }
    return .simple(TiebaTypedSimpleRow(
      variant: .user,
      a11y: "在本吧等级 Lv.\(card.levelId)",
      title: "在本吧等级 Lv.\(card.levelId)",
      subtitle: forumCardSubtitle(card),
      avatar: card.forumAvatar,
      avatarInitial: String(card.forumName.prefix(2)),
      showsChevron: true,
      marginV: Double(TiebaDesignSystem.Space.xs),
      paddingH: Double(Metrics.contentInsetH),
      paddingV: 12,
      gap: Double(TiebaDesignSystem.Space.s),
      radius: Double(TiebaDesignSystem.Radius.card),
      avatarSize: 36,
      subtitleMarginTop: Double(TiebaDesignSystem.Space.xxs),
      titleSize: 14,
      titleWeight: 600,
      subtitleSize: 11,
      subtitleWeight: 400,
      colors: TiebaTypedSimpleRowColors.currentTheme()
    ))
  }

  func forumCardSubtitle(_ card: TiebaUserCardAPI.ForumUserCard) -> String {
    var parts: [String] = []
    if !card.forumName.isEmpty { parts.append("\(card.forumName)吧") }
    parts.append("头衔 \(card.levelName.isEmpty ? "Lv.\(card.levelId)" : card.levelName)")
    if card.levelUpScore > 0 {
      parts.append("经验 \(card.currentScore)/\(card.levelUpScore)")
    } else if card.currentScore > 0 {
      parts.append("经验 \(card.currentScore)")
    }
    return parts.joined(separator: " · ")
  }

  /// 可选吧内等级：仅当入口带吧上下文且资料卡已就绪才拉；失败静默不插行（降级 = 主页照旧）。
  func loadForumCardIfNeeded() {
    guard let forumContext, !forumCardRequested, let detail else { return }
    guard !detail.portrait.isEmpty else {
      self.forumContext = nil
      return
    }
    forumCardRequested = true
    let forumId = forumContext.forumId
    let portrait = detail.portrait
    Task { @MainActor in
      do {
        forumCard = try await TiebaUserCardAPI.userForumInfo(
          forumId: forumId,
          portrait: portrait
        )
        publish(fresh: true)
        (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
      } catch {
        // 降级：不展示吧内等级（无数据隐藏），主页其余功能不受影响。
        forumCard = nil
      }
    }
  }

  /// 同一个列表换数据：先清空成占位行，旧数据不残留，也不会接着旧的页码往下翻。
  func clearRows() {
    // 在途的那一次不能再落回来。
    loadSeq += 1
    rows = []
    rowItems = []
    page = 1
    hasMore = false
    listPhase = .loading
    publish(fresh: true)
  }

  /// 空 tab 的占位行（列表头仍在，滚动不塌）。
  func emptyRows() -> [TiebaTypedKindRow] {
    let title: String
    let description: String
    let icon: String
    switch listPhase {
    case .loading:
      title = "正在加载"
      description = "请稍候"
      icon = "ellipsis"
    case .failed:
      title = "加载失败"
      description = "轻点这里重试"
      icon = "exclamationmark.triangle"
    case .loaded:
      title = "暂无内容"
      icon = "tray"
      switch activeTab {
      case "replies": description = "还没有回复"
      case "forums": description = "还没有关注的吧"
      default: description = "还没有发过贴子"
      }
    }
    return [
      .simple(TiebaTypedSimpleRow(
        variant: .summary,
        a11y: "\(title)，\(description)",
        title: title,
        subtitle: description,
        icon: icon
      ))
    ]
  }

}
