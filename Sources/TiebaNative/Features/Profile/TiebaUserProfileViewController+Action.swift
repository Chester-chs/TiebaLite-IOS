// TiebaUserProfileViewController 的 动作/导航 分片（由 TiebaUserProfileViewController.swift 逐字拆出，行为与原实现完全一致）。
// 拆分纪律：只搬方法/嵌套类型；跨文件访问的 private 成员已放宽为 internal。
import UIKit

extension TiebaUserProfileViewController {
  // MARK: - 顶栏

  func shareBarItem() -> [UIBarButtonItem]? {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "square.and.arrow.up"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "分享主页"
    item.tintColor = TiebaChromeTheme.current.navTint
    item.primaryAction = UIAction { [weak self] _ in self?.shareProfile() }
    return [item]
  }

  func forumCardBarItem() -> [UIBarButtonItem] {
    guard forumCard != nil else { return [] }
    let item = UIBarButtonItem(
      image: UIImage(systemName: "person.text.rectangle"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "吧内名片"
    item.tintColor = TiebaChromeTheme.current.navTint
    item.primaryAction = UIAction { [weak self] _ in self?.openForumCard() }
    return [item]
  }

  func openForumCard() {
    guard let forumContext else { return }
    TiebaSceneHaptics.fire("press")
    present(
      TiebaUserCardViewController.makeSheet(
        forumId: forumContext.forumId,
        forumName: forumContext.forumName,
        uid: uid,
        portrait: forumCard?.portrait.isEmpty == false ? forumCard!.portrait : (detail?.portrait ?? "")
      ),
      animated: true
    )
  }

  func shareProfile() {
    guard let detail else { return }
    let id = detail.portrait.isEmpty ? uid : detail.portrait
    // [采用] 单个参数值编码集，见 TiebaURLQueryValue。
    let link = "https://tieba.baidu.com/home/main?id=\(id.addingPercentEncoding(withAllowedCharacters: .tiebaURLQueryValueAllowed) ?? id)"
    TiebaClipboard.setString(link)
    TiebaSceneHaptics.fire("action-success")
    TiebaStatusPill.shared.show(message: "已复制用户主页链接", style: .success)
  }

  // MARK: - 事件

  func handleEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .headerAction(let action, let payload):
      handleHeaderAction(action: action, payload: payload)
    case .rowTap(let index, let region, let actionIndex):
      handleRowTap(index: index, region: region, actionIndex: actionIndex)
    case .menuAction(let index, let action):
      handleMenuAction(index: index, action: action)
    case .mediaAction(let index, _, let action, let url, let originURL):
      handleMediaAction(index: index, action: action, url: url, originURL: originURL)
    case .reachEnd, .footerTap:
      loadMore()
    case .refreshRequested:
      isUserRefresh = true
      reload()
    default:
      break
    }
  }

  /// 页头动作（本页页头 = TiebaUserProfileHeaderAction；payload 只带 avatar 的测量矩形）。
  func handleHeaderAction(action: TiebaKindListHeaderAction, payload: [String: Any]) {
    guard case .userProfile(let headerAction) = action else { return }
    switch headerAction {
    case .avatar:
      openAvatarPreview(payload)
    case .follow:
      toggleFollow()
    case .block:
      toggleBlock()
    case .copyUid:
      copyUid()
    case .social(let mode):
      presentSocial(mode: mode)
    case .tab(let value):
      switchTab(value)
    }
  }

  func openAvatarPreview(_ payload: [String: Any]) {
    guard let detail, !detail.portrait.isEmpty,
      let url = TiebaSimpleRowParser.avatarURL(detail.portrait)
    else { return }
    TiebaSceneHaptics.fire("press")
    // payload 只带页头测量的头像矩形（协议约定的唯一字典通路）→ 转场取测量值。
    let sourceFrame = TiebaPhotoTransition.measuredFrame(in: payload)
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
        frame: sourceFrame,
        contextTitle: nil
      ),
      // 页头头像是圆形：源 Cell 直接点名圆角，省掉查看器对整窗视图树的扫描。
      sourceCornerRadius: sourceFrame.map { $0.width / 2 }
    )
  }

  func switchTab(_ value: String) {
    guard value != activeTab else { return }
    TiebaSceneHaptics.fire("toggle")
    activeTab = value
    list.scrollToTop(animated: false)
    syncHeader()
    clearRows()
    Task { @MainActor in await loadList(reset: true) }
  }

  func loadMore() {
    guard hasMore, !isLoading, !isLoadingMore else { return }
    isLoadingMore = true
    list.footerState = .loading
    let epoch = accountEpoch
    Task { @MainActor in
      await loadList(reset: false)
      if epoch == accountEpoch { isLoadingMore = false }
    }
  }

  func handleRowTap(index: Int, region: String, actionIndex: Int?) {
    guard displayedRows.indices.contains(index) else { return }
    switch displayedRows[index] {
    case .forumCard:
      openForumCard()
    case .placeholder:
      // 只重取列表：资料可能还在刷新，整页刷新这时会被挡掉。
      if listPhase == .failed { Task { @MainActor in await loadList(reset: true) } }
    case .content(.forum(let forum)):
      openForum(forum.forumName)
    case .content(.post(let item)):
      handlePostTap(item, region: region, actionIndex: actionIndex)
    }
  }

  /// 屏上第 index 行的帖子；吧名片、占位行和吧行返回 nil。
  func displayedPost(at index: Int) -> TiebaTypedFeedItem? {
    guard displayedRows.indices.contains(index),
      case .content(.post(let item)) = displayedRows[index]
    else { return nil }
    return item
  }

  func handlePostTap(_ item: TiebaTypedFeedItem, region: String, actionIndex: Int?) {
    switch region {
    case "chip":
      openForum(item.forumName)
    case "avatar":
      openUser(item.authorId)
    case "showMore":
      let key = rowKey(item)
      guard expandedKeys.insert(key).inserted else { return }
      TiebaSceneHaptics.fire("toggle")
      updatePosts { input in
        guard !input.expanded, rowKey(input.item) == key else { return false }
        input.expanded = true
        return true
      }
    case "action":
      switch actionIndex {
      case 1: shareThread(item)
      case 2: toggleLike(item)
      default: openThread(item)
      }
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
    guard let item = displayedPost(at: index) else { return }
    switch action {
    case "block":
      blockAuthor(item)
    case "copy-title":
      guard !item.title.isEmpty else { return }
      TiebaClipboard.setString(item.title)
    default:
      break
    }
  }

  /// 行内图片长按菜单（保存照片 / 分享照片），取原图优先。
  func handleMediaAction(index: Int, action: String, url: String?, originURL: String?) {
    guard let item = displayedPost(at: index) else { return }
    let source = (originURL.flatMap { $0.isEmpty ? nil : $0 }) ?? url ?? ""
    guard !source.isEmpty else { return }
    if action == "save-image" {
      TiebaFeedImageActions.save(url: source, forumName: item.forumName, presenter: self)
    } else {
      TiebaFeedImageActions.share(
        url: source,
        forumName: item.forumName,
        presenter: self,
        sourceRect: CGRect(x: view.bounds.midX, y: view.bounds.maxY - 40, width: 1, height: 1)
      )
    }
  }

  /// 本机屏蔽，与信息流的「屏蔽作者」同一张表。主页上全是这个人的帖子，
  /// 删行会只剩空页，所以保留内容，只把页头切到已拉黑并提示。
  func blockAuthor(_ item: TiebaTypedFeedItem) {
    let authorId = item.authorId
    guard !authorId.isEmpty else { return }
    let name = item.authorNameShow.isEmpty ? item.authorName : item.authorNameShow
    do {
      try TiebaBlockStore.add(user: TiebaBlockedUser(
        id: String(Int(Date().timeIntervalSince1970 * 1000)),
        uid: authorId,
        username: name.isEmpty ? nil : name
      ))
    } catch {
      TiebaSceneHaptics.fire("action-fail")
      TiebaStatusPill.shared.show(message: "屏蔽失败，请稍后重试", style: .error)
      return
    }
    if authorId == uid {
      isBlocked = true
      syncHeader()
    }
    TiebaSceneHaptics.fire("action-success")
    TiebaStatusPill.shared.show(message: "已屏蔽该作者", style: .success)
  }

  func openThread(_ item: TiebaTypedFeedItem) {
    guard !item.threadId.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.thread(id: item.threadId))
  }

  func openForum(_ name: String) {
    guard !name.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.forum(name: name))
  }

  func openUser(_ uid: String) {
    guard !uid.isEmpty, uid != self.uid else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.user(uid: uid))
  }

  func shareThread(_ item: TiebaTypedFeedItem) {
    guard !item.threadId.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    let url = "https://tieba.baidu.com/p/\(item.threadId)"
    TiebaShareSheet.present(text: item.title.isEmpty ? url : "\(item.title)\n\(url)", from: self)
  }

  func toggleLike(_ item: TiebaTypedFeedItem) {
    let id = item.threadId
    // 屏上这一行可能还没换成最新数据：点赞态以当前数据为准。
    guard !id.isEmpty, let current = currentPost(threadId: id) else { return }
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    let next = !current.hasAgree
    TiebaSceneHaptics.fire("like")
    applyLike(threadId: id, liked: next)
    likeSubmitter.submit(
      threadId: id,
      // 回复 tab 里这个字段是回复自己的楼层 id，拿它点赞会点到别的楼：传空串去现查首楼。
      knownFirstPostId: activeTab == "threads" ? current.firstPostId : "",
      liked: next
    ) { [weak self] outcome in
      // 红心已经由 onLikeChange、onLikeUnknown 改过。
      guard let self else { return }
      outcome.announce(on: self)
    }
  }

  private func currentPost(threadId: String) -> TiebaTypedFeedItem? {
    for row in rows {
      if case .feed(let input) = row, input.item.threadId == threadId { return input.item }
    }
    return nil
  }

  /// 点赞是帖子级的：回复 tab 里同一帖可能占好几行，要一起变。
  /// 主页接口不给赞数，只点红心，不从 0 数起。
  func applyLike(threadId: String, liked: Bool) {
    updatePosts { input in
      guard input.item.threadId == threadId, input.item.hasAgree != liked else { return false }
      input.item.hasAgree = liked
      return true
    }
  }

  /// 换了账号：去掉上一个账号的红心。赞数不动，那些赞还在。
  func clearLikes() {
    updatePosts { input in
      guard input.item.hasAgree else { return false }
      input.item.hasAgree = false
      return true
    }
  }

  // MARK: - 动作

  func toggleFollow() {
    guard let detail else { return }
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    guard !isSubmittingFollow, !awaitsAccountState else { return }
    let portrait = detail.portrait
    let epoch = accountEpoch
    let next = !isFollowing
    isSubmittingFollow = true
    followRevision += 1
    isFollowing = next
    syncHeader()
    Task { @MainActor in
      // 途中换了账号：按钮和标记都已归新账号。
      defer {
        if epoch == accountEpoch {
          isSubmittingFollow = false
          followRevision += 1
        }
      }
      do {
        try await TiebaProfileAPI.follow(uid: uid, portrait: portrait, follow: next)
        guard epoch == accountEpoch else { return }
        TiebaSceneHaptics.fire("action-success")
        TiebaStatusPill.shared.show(message: next ? "已关注" : "已取消关注", style: .success)
      } catch {
        guard epoch == accountEpoch else { return }
        isFollowing = !next
        syncHeader()
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: error.localizedDescription, style: .error)
      }
    }
  }

  func toggleBlock() {
    guard let detail else { return }
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    let next = !isBlocked
    Task { @MainActor in
      do {
        try await TiebaProfileAPI.setBlack(uid: uid, black: next)
        if next {
          try? TiebaBlockStore.add(user: TiebaBlockedUser(
            id: String(Int(Date().timeIntervalSince1970 * 1000)),
            uid: uid,
            username: detail.displayName
          ))
        } else {
          try? TiebaBlockStore.removeUser(uid: uid)
        }
        isBlocked = next
        syncHeader()
        TiebaSceneHaptics.fire(next ? "action-success" : "toggle")
        TiebaStatusPill.shared.show(message: next ? "已拉黑该用户" : "已取消拉黑", style: .success)
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: next ? "拉黑失败" : "取消拉黑失败", style: .error)
      }
    }
  }

  func copyUid() {
    guard let detail else { return }
    TiebaClipboard.setString(detail.uidText)
    TiebaSceneHaptics.fire("action-success")
    TiebaStatusPill.shared.show(message: "已复制贴吧UID：\(detail.uidText)", style: .success)
  }

  func presentSocial(mode: String) {
    guard !uid.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    let controller = TiebaUserSocialViewController(uid: uid, fans: mode != "follows")
    let nav = UINavigationController(rootViewController: controller)
    if let sheet = nav.sheetPresentationController {
      sheet.detents = [.large()]
      sheet.prefersGrabberVisible = true
    }
    present(nav, animated: true)
  }

}
