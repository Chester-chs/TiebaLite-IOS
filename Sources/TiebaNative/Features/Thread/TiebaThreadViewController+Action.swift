// TiebaThreadViewController 的动作片（由 TiebaThreadViewController.swift 拆出，逐字搬运；
// 成员跨文件可见性只在确实被引用的那一处放宽）。
//
// 浮动胶囊/更多 sheet 的事件分发、收藏/点赞/点踩/投票、分享与跳页弹窗，以及
// TiebaPostRowInlineActionHost 的扩展实现。

import UIKit

extension TiebaThreadViewController {

  func handleBarAction(_ action: TiebaThreadFloatingBar.Action) {
    switch action {
    case .copyLink:
      TiebaSceneHaptics.fire("press")
      copyLink(postId: nil)
    case .agree:
      agreeThread()
    case .collect:
      TiebaSceneHaptics.fire("favorite")
      toggleCollect()
    case .more:
      TiebaSceneHaptics.fire("sheet-present")
      // title/forumId/forumName/isCollected 在迁移前也只是随路由携带、sheet 从未读取，
      // 类型化后不再传（sheet 实际消费的只有这四项）。
      // 档位给屏上这份列表的，不给还在请求的那一档。
      TiebaNavigator.shared.navigate(
        .threadMore(
          id: threadId,
          canDelete: thread?.authorId == TiebaBackgroundSnapshot.shared.uid,
          seeLz: landedSeeLz,
          sort: landedSort
        )
      )
    }
  }

  func handleMoreAction(_ action: TiebaThreadMoreSignal.Action) {
    switch action {
    case .seeLz(let next):
      // 菜单打开期间那一档可能已经在请求了，再翻一次就成了关掉它。
      guard next != seeLz else { return }
      seeLz = next
      TiebaSceneHaptics.fire("toggle")
      TiebaStatusPill.shared.show(message: seeLz ? "只看楼主" : "显示全部回复", style: .info)
      reloadReplies()
    case .selectSort(let next):
      guard next != sort else { return }
      sort = next
      TiebaSceneHaptics.fire("toggle")
      reloadReplies()
    case .jump:
      presentJumpDialog()
    case .share:
      share(post: nil)
    }
  }

  // MARK: - 动作

  /// 帖级写操作的 post_id（帖级点赞 / 收藏的锚点）：**必须是首楼的 post id，不能是
  /// 帖子 id**。`thread.firstPostId` 不可信——服务端不回 ThreadInfo.first_post_id(40)
  /// 时映射层会拿**帖子 id** 顶上（TiebaThreadAPI 的兜底），拿它当 post_id 发出去
  /// 服务端按"该楼层不存在"回错，表现就是"点收藏永远失败"（旧实现/Kotlin 传的都是
  /// 首楼 id：旧实现 = 钉住主贴 id，Kotlin = 可见楼 id）。
  ///
  /// 屏上钉着的主贴也可能是整页第一条顶替的（见 apply），楼层号是 1 才算数；没有就回空串。
  private var firstFloorPostId: String {
    if let main = mainPost, main.floor == 1, !main.id.isEmpty { return main.id }
    let fromThread = thread?.firstPostId ?? ""
    // 与帖子 id 相同即可断定那是映射层的兜底值，不是真首楼 id。
    return (fromThread.isEmpty || fromThread == threadId) ? "" : fromThread
  }

  /// 收藏/取消：先翻星标、先弹提示，不等网络；没成由账本退回服务端确认过的状态。
  /// 图片快照（收藏页缩略图 KV）跟着确认过的状态走——那写的是本地缓存，
  /// 失败时留在里面等于把"没收藏成功"的帖子塞进收藏页。
  private func toggleCollect() {
    guard requireLogin() else { return }
    favoritesHintUid = nil
    let next = !isCollected
    let key = ledgerKey(.collect)
    let owner = TiebaInteractionAccount.current
    // 收藏接口认任何一层的 id，它同时是「上次看到哪」：没有首楼就用屏上第一条。
    let postId = firstFloorPostId.isEmpty
      ? (mainPost?.id ?? posts.first?.id ?? "") : firstFloorPostId
    TiebaThreadLedger.shared.set(
      next,
      for: key,
      send: { store in
        try await TiebaThreadActionAPI.setStore(
          threadId: key.threadId, firstPostId: postId, store: store, owner: owner)
      },
      // 强引用本页：缩略图取自主贴，退出帖子页之后才等到结果也要写进去。
      finish: { collected, failure in
        let isUnknown = failure.map(TiebaThreadActionAPI.isOutcomeUnknown) ?? false
        // 结果没确认就先不动缩略图：收藏可能其实成功了，删掉收藏页就没有图了。
        if !isUnknown {
          if collected {
            self.saveFavoriteImages(threadId: key.threadId)
          } else {
            self.removeFavoriteImages(threadId: key.threadId)
          }
        }
        guard let failure else {
          if self.isOnScreen {
            TiebaSceneHaptics.fire("action-success")
            TiebaStatusPill.shared.show(message: collected ? "已收藏" : "已取消收藏", style: .success)
          }
          return
        }
        TiebaSceneHaptics.fire("action-fail")
        guard !isUnknown else {
          TiebaStatusPill.shared.show(message: "网络中断，收藏结果未确认，刷新后可查看", style: .error)
          return
        }
        // 透出真实原因：LocalizedError 的文案优先；网络层错误（超时/断连）不是
        // LocalizedError，只有 localizedDescription 有内容——只读前者会让失败一律
        // 退化成兜底的"收藏失败"，查不到真因（用户 2026-09-19 复报）。
        let detail = (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription
        let fallback = collected ? "取消收藏失败" : "收藏失败"
        TiebaStatusPill.shared.show(message: detail.isEmpty ? fallback : detail, style: .error)
      }
    )
  }

  /// 收藏态落 UI（乐观写入与失败回滚**同一份**）：isCollected + 浮条星标。
  func applyCollectedState(_ value: Bool) {
    favoritesHintUid = nil
    isCollected = value
    syncFloatingBar()
  }

  /// 浮条（底栏）三态落 UI：赞/踩数、已赞、已收藏。thread 尚未回来时按未赞/0 显示。
  private func syncFloatingBar() {
    floatingBar.configure(
      hasAgree: thread?.hasAgree ?? false,
      zanNum: thread?.zanNum ?? 0,
      isCollected: isCollected,
      palette: list.palette.base
    )
  }

  /// 点赞 / 取消。改显示、失败退回都由账本经 showLedgerValue 送回来，楼中楼里的父楼也会跟着变。
  func toggleAgree(_ post: TiebaThreadPost) {
    // 主贴（1 楼）的赞在服务端是**帖级赞**：obj_type=3 + 首楼 pid。拿 obj_type=1 打首楼
    // 会被服务端按"楼层不存在"拒绝——issue #13 反馈的"帖子页主贴右上角红心 100% 失败"，
    // 而底栏浮条用同一个 pid + obj_type=3 是成功的。所以主贴红心也走帖级链路。
    if post.id == firstFloorPostId {
      agreeThread()
      return
    }
    // 踩和赞是服务端同一个互斥状态，同时在途时谁先回来都会把另一个退错。
    guard requireLogin(), !inFlight.contains("disagree:\(post.id)") else { return }
    submitLike(
      !(sourcePost(id: post.id) ?? post).isAgree,
      item: .postLike(post.id), postId: post.id, objType: 1)
  }

  /// 帖级点赞：底栏浮条和主贴红心共用。
  private func agreeThread() {
    guard let thread, requireLogin(),
          !inFlight.contains("disagree:\(firstFloorPostId)")
    else { return }
    // 触觉在**触摸回调里同步发**，不等请求也不等界面刷新。
    TiebaSceneHaptics.fire("like")
    submitLike(
      !thread.hasAgree,
      item: .threadLike,
      // 没有首楼 id 时传空串，提交前会现查（见 sendThreadLike）。
      postId: firstFloorPostId,
      objType: 3, total: Double(thread.zanNum))
  }

  /// markEdited 里代表「整帖的赞」的键。
  static let threadAgreeKey = "threadAgree"

  /// 整帖赞的显示态写入：thread.hasAgree/zanNum + 浮条。
  func setThreadAgreed(_ agreed: Bool) {
    if let current = thread, current.hasAgree != agreed {
      thread?.setAgree(agreed)
      markEdited(Self.threadAgreeKey)
    }
    syncFloatingBar()
  }

  /// 楼层赞的显示态写入。
  func setAgreed(_ agreed: Bool, postId: String) {
    patchPost(postId) { $0.setAgree(agreed) }
  }

  /// 点赞的单行重建（乐观态与失败回滚同路径）：整页 publish 会把每层楼的富文本
  /// 装配与 TextKit 测量全部重跑一遍，而点赞只改本行的 isAgree/agreeNum。
  func republishRow(postId: String) {
    guard let index = rowPosts.firstIndex(where: { $0.id == postId }),
          let current = TiebaPostRowMetrics.shared.row(pageKey: pageKey, index: index),
          let updated = sourcePost(id: postId)
    else { return }
    rowPosts[index] = updated
    let key = pageKey
    Task { @MainActor in
      let model = await Task.detached(priority: .userInitiated) {
        TiebaPostRowModel(replacing: current, post: updated)
      }.value
      // 期间这一层又改过：后一次重建会带着最新状态来，这份作废。
      guard self.pageKey == key,
            let latest = self.sourcePost(id: postId), latest.hasSameInteraction(as: updated)
      else { return }
      let main = model.isMain
        ? MainRowContext(title: model.sourceTitle, toolbar: self.lastPublishedToolbar)
        : nil
      let keys = Self.rowKeys(for: updated, main: main)
      // 期间整页重发过：可能已经带上这次改动，也可能换了宽度或挪了行号，都要重新对一遍。
      guard self.lastPublishedFingerprints[postId] != keys.fingerprint else { return }
      guard let row = self.rowPosts.firstIndex(where: { $0.id == postId }),
            self.lastPublishedModels.indices.contains(row),
            self.lastPublishedIdentities.indices.contains(row)
      else { return }
      guard TiebaPostRowMetrics.shared.row(pageKey: key, index: row) === current else {
        self.republishRow(postId: postId)
        return
      }
      // 复用缓存跟着一起换，否则下一次翻页会拿改动前的模型盖回来。
      self.rowPosts[row] = updated
      self.lastPublishedModels[row] = model
      self.lastPublishedFingerprints[postId] = keys.fingerprint
      self.lastPublishedIdentities[row] = keys.identity
      TiebaPostRowMetrics.shared.replace(pageKey: key, index: row, model: model)
      self.list.setPage(pageKey: key, identities: self.lastPublishedIdentities)
    }
  }

  /// 按 id 取当前楼：主贴钉在 mainPost、回复在 posts。
  /// 主贴被排除出 posts（第 0 行单独发布），只查一个集合会让主贴的乐观更新、
  /// 失败回滚、单行重建三条链路一起空转（点红心不动、失败也不回滚）。
  func sourcePost(id: String) -> TiebaThreadPost? {
    if let parent = mainPost, parent.id == id { return parent }
    return posts.first { $0.id == id }
  }

  private func patchPost(_ postId: String, _ patch: (inout TiebaThreadPost) -> Void) {
    if let index = posts.firstIndex(where: { $0.id == postId }) {
      patch(&posts[index])
    } else if var parent = mainPost, parent.id == postId {
      patch(&parent)
      mainPost = parent
    } else {
      return
    }
    markEdited(postId)
  }

  func share(post: TiebaThreadPost?) {
    TiebaSceneHaptics.fire("press")
    let url = post.map { buildThreadUrl(postId: $0.id) } ?? buildThreadUrl(postId: nil)
    // 分享文案 = 标题 + 吧名 + 链接。吧名对收件人是有用信息（判断这是哪个吧的帖子），
    // 贴在标题下面一行，和吧页分享的「XX吧\n链接」同构。
    let forumName = thread?.forumName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let title = thread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var lines: [String] = []
    if title.isEmpty == false { lines.append(title) }
    if forumName.isEmpty == false { lines.append("\(forumName)吧") }
    lines.append(url)
    TiebaShareSheet.present(text: lines.joined(separator: "\n"), from: presenterViewController)
  }

  func copyLink(postId: String?) {
    TiebaClipboard.setString(buildThreadUrl(postId: postId))
    TiebaSceneHaptics.fire("action-success")
    TiebaStatusPill.shared.show(message: "已复制", style: .success)
  }

  private func buildThreadUrl(postId: String?) -> String {
    guard let postId, !postId.isEmpty else { return "https://tieba.baidu.com/p/\(threadId)" }
    return "https://tieba.baidu.com/p/\(threadId)?pid=\(postId)\(landedSeeLz ? "&see_lz=1" : "")"
  }

  func openSubPosts(_ post: TiebaThreadPost) {
    guard !post.id.isEmpty else { return }
    // 楼中楼页靠楼层号认出首楼，赞它时才会按整帖的赞提交。
    let floor = post.id == firstFloorPostId ? 1 : post.floor
    TiebaNavigator.shared.navigate(
      .subposts(
        threadId: threadId,
        postId: post.id,
        forumId: thread?.forumId ?? "",
        // 热门档服务端不回楼层号（floor=0）：传 nil 让楼中楼页显示"第?楼"，
        // 首包后由 floorPost.floor 补——传 0 会顶栏固定成"第0楼回复"（用户实证）。
        floor: floor > 0 ? floor : nil,
        threadAuthorId: thread?.authorId ?? "",
        forumName: thread?.forumName ?? "",
        threadTitle: thread?.title ?? ""
      )
    )
  }

  func openImageBrowser(post: TiebaThreadPost, index: Int, rect: CGRect) {
    let contextTitle = post.id == mainPost?.id
      ? (thread?.title ?? "")
      : Self.floorSummary(post)
    presentImageBrowser(post: post, index: index, rect: rect, contextTitle: contextTitle)
  }

  // MARK: - 弹窗 / 顶栏

  private func presentJumpDialog() {
    let alert = UIAlertController(title: "跳转页面", message: nil, preferredStyle: .alert)
    alert.addTextField { field in
      field.keyboardType = .numberPad
      field.placeholder = self.totalPages > 0 ? "1-\(self.totalPages)" : "页码"
      field.text = String(max(self.currentPage, 1))
    }
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "跳转", style: .default) { [weak self, weak alert] _ in
      guard let self else { return }
      let raw = alert?.textFields?.first?.text ?? ""
      // 协议里页码是 Int32，更大的数发不出去，也当成无效页码。
      guard let number = Int32(raw.trimmingCharacters(in: .whitespaces)), number >= 1,
            self.totalPages == 0 || Int(number) <= self.totalPages
      else {
        TiebaStatusPill.shared.show(
          message: self.totalPages > 0
            ? "请输入 1-\(self.totalPages) 之间的页码"
            : "请输入有效的页码",
          style: .info
        )
        return
      }
      let page = Int(number)
      guard page != self.currentPage || self.isPartialAnchorPage else { return }
      self.jump(to: page)
    })
    presenterViewController.present(alert, animated: true)
  }
}

// MARK: - 行内扩展动作（F-B 投票 / F-C 点踩）

/// 行内投票卡与踩按钮的回调宿主：两个动作都要「网络状态机 + 单行模型重建 +
/// 失败回滚」，行视图只负责命中与画，状态全在这里收敛（与点赞 toggleAgree 同纪律：
/// 乐观更新 → republishRow 局部重贴 → 失败整段回滚 → pill 提示）。
extension TiebaThreadViewController: TiebaPostRowInlineActionHost {
  func postRow(_ row: TiebaPostRowView, didRequestPollVoteFor postId: String, optionIndex: Int) {
    votePoll(postId: postId, optionIndex: optionIndex)
  }

  func postRow(_ row: TiebaPostRowView, didRequestDisagreeFor postId: String) {
    toggleDisagree(postId: postId)
  }

  /// F-B：投票。单选 = 换选（点已选项只提示、不撤票：百度没有撤票接口）；
  /// 多选 = 逐项加减。乐观结算后走 cmd=309006，失败把整份 poll 回滚。
  private func votePoll(postId: String, optionIndex: Int) {
    guard let snapshot = sourcePost(id: postId), let poll = snapshot.poll else { return }
    guard poll.isClosed == false else {
      TiebaStatusPill.shared.show(message: "投票已结束", style: .info)
      return
    }
    guard requireLogin(), runOnce("poll:\(postId)") else { return }
    var nextPolled = poll.polledIndexes
    if poll.isMulti {
      if let index = nextPolled.firstIndex(of: optionIndex) {
        nextPolled.remove(at: index)
      } else {
        nextPolled.append(optionIndex)
      }
    } else if poll.hasVoted(optionIndex) {
      nextPolled = []
    } else {
      nextPolled = [optionIndex]
    }
    guard nextPolled != poll.polledIndexes else {
      finishOnce("poll:\(postId)")
      return
    }
    guard nextPolled.isEmpty == false else {
      // 单选再点已选项 = 想撤票：本地不重置，只提示（与网页/安卓一致）。
      TiebaStatusPill.shared.show(message: "投票后不能撤销", style: .info)
      finishOnce("poll:\(postId)")
      return
    }
    let targetThreadId = thread?.id ?? threadId
    patchPost(postId) { post in
      guard var updated = post.poll else { return }
      updated.applyingVote(indexes: nextPolled)
      post.poll = updated
    }
    republishRow(postId: postId)
    let epoch = accountEpoch
    Task { @MainActor in
      var isDone = true
      do {
        try await TiebaThreadActionAPI.votePoll(
          threadId: targetThreadId,
          optionIndexes: nextPolled
        )
      } catch {
        isDone = false
      }
      // 途中换了账号：屏上已经是另一个账号的内容，在途标记也清过了。
      guard self.accountEpoch == epoch else { return }
      self.finishOnce("poll:\(postId)")
      if isDone {
        self.markEdited(postId)
      } else {
        self.patchPost(postId) { $0.poll = poll }
        self.republishRow(postId: postId)
      }
      self.announce(success: isDone, text: isDone ? "投票成功" : "投票失败，请稍后重试")
    }
  }

  /// F-C：点踩/取消点踩。与赞互斥：踩下去先本地清赞（服务端 agree_type=5 会顶掉赞，
  /// 不额外发一次取消赞请求），失败把赞态与 thread 浮条一起回滚。
  private func toggleDisagree(postId: String) {
    guard let snapshot = sourcePost(id: postId) else { return }
    let isMain = postId == firstFloorPostId
    let owner = TiebaInteractionAccount.current
    guard owner.uid == accountUid else { return }
    let actionKey = "disagree:\(postId)"
    // 踩和赞是服务端同一个互斥状态，同时在途时谁先回来都会把另一个退错。
    guard requireLogin(),
          !TiebaThreadLedger.shared.isSubmitting(ledgerKey(isMain ? .threadLike : .postLike(postId))),
          runOnce(actionKey)
    else { return }
    let next = !snapshot.isDisagree
    // obj_type 与点赞同判据：3 = 帖级（首楼）、1 = 楼层。
    let objType = isMain ? 3 : 1
    let clearsAgree = next && snapshot.isAgree
    let clearsThreadAgree = next && isMain && thread?.hasAgree == true
    TiebaSceneHaptics.fire("toggle")
    if clearsThreadAgree { setThreadAgreed(false) }
    if clearsAgree { setAgreed(false, postId: postId) }
    let likeMark = TiebaThreadLedger.shared.revision
    setDisagreed(next, postId: postId)
    republishRow(postId: postId)
    let epoch = accountEpoch
    Task { @MainActor in
      var isDone = true
      do {
        try await TiebaThreadActionAPI.setDisagree(
          threadId: self.thread?.id ?? self.threadId,
          postId: postId,
          disagree: next,
          objType: objType,
          owner: owner
        )
      } catch {
        isDone = false
      }
      // 途中换了账号，规则同 votePoll。
      guard self.accountEpoch == epoch else { return }
      self.finishOnce(actionKey)
      guard isDone else {
        if clearsThreadAgree { self.setThreadAgreed(true) }
        if clearsAgree { self.setAgreed(true, postId: postId) }
        self.setDisagreed(!next, postId: postId)
        self.republishRow(postId: postId)
        self.announce(success: false, text: "点踩失败，请稍后重试")
        return
      }
      self.markEdited(postId)
      if clearsThreadAgree {
        self.markEdited(Self.threadAgreeKey)
        TiebaThreadLedger.shared.confirmedElsewhere(
          false, for: self.ledgerKey(.threadLike), since: likeMark)
      }
      self.announce(success: true, text: next ? "已点踩" : "已取消点踩")
    }
  }

  /// 楼层踩的显示态写入，规则同 setThreadAgreed。
  private func setDisagreed(_ disagreed: Bool, postId: String) {
    patchPost(postId) {
      guard $0.isDisagree != disagreed else { return }
      $0.isDisagree = disagreed
      $0.disagreeNum = max(0, $0.disagreeNum + (disagreed ? 1 : -1))
    }
  }
}
