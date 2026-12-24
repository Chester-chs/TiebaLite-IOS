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
      TiebaNavigator.shared.navigate(
        .threadMore(
          id: threadId,
          canDelete: thread?.authorId == TiebaBackgroundSnapshot.shared.uid,
          seeLz: seeLz,
          sort: sort
        )
      )
    }
  }

  func handleMoreAction(_ action: TiebaThreadMoreSignal.Action) {
    switch action {
    case .seeLz:
      seeLz.toggle()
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
    case .floorAgreed(let postId, let agreed):
      // 本页同一层正有请求在途时，以本页那次的结果为准。
      guard !inFlight.contains("agree:\(postId)") else { return }
      setAgreed(agreed, postId: postId)
      republishRow(postId: postId)
    }
  }

  // MARK: - 动作

  /// 帖级写操作的 post_id（帖级点赞 / 收藏的锚点）：**必须是首楼的 post id，不能是
  /// 帖子 id**。`thread.firstPostId` 不可信——服务端不回 ThreadInfo.first_post_id(40)
  /// 时映射层会拿**帖子 id** 顶上（TiebaThreadAPI 的兜底），拿它当 post_id 发出去
  /// 服务端按"该楼层不存在"回错，表现就是"点收藏永远失败"（旧实现/Kotlin 传的都是
  /// 首楼 id：旧实现 = 钉住主贴 id，Kotlin = 可见楼 id）。
  private var firstFloorPostId: String {
    if let id = mainPost?.id, !id.isEmpty { return id }
    let fromThread = thread?.firstPostId ?? ""
    // 与帖子 id 相同即可断定那是映射层的兜底值，不是真首楼 id。
    return (fromThread.isEmpty || fromThread == threadId) ? "" : fromThread
  }

  /// 收藏/取消：**乐观翻转 + 失败回滚**（先翻星标、先弹提示，不等网络）。
  /// 图片快照（收藏页缩略图 KV）仍在服务端确认后才写——那写的是本地缓存，
  /// 失败时留在里面等于把"没收藏成功"的帖子塞进收藏页。
  private func toggleCollect() {
    guard requireLogin(), runOnce("collect") else { return }
    let wasCollected = isCollected
    let next = !wasCollected
    collectToggledUid = TiebaSession.activeUid
    applyCollectedState(next)
    TiebaStatusPill.shared.show(message: next ? "已收藏" : "已取消收藏", style: .success)
    Task { @MainActor in
      defer { finishOnce("collect") }
      do {
        try await TiebaThreadActionAPI.setStore(
          threadId: threadId,
          firstPostId: firstFloorPostId,
          store: next
        )
        if next {
          saveFavoriteImages(threadId: threadId)
        } else {
          removeFavoriteImages(threadId: threadId)
        }
        TiebaSceneHaptics.fire("action-success")
      } catch {
        applyCollectedState(wasCollected)
        TiebaSceneHaptics.fire("action-fail")
        // 透出真实原因：LocalizedError 的文案优先；网络层错误（超时/断连）不是
        // LocalizedError，只有 localizedDescription 有内容——只读前者会让失败一律
        // 退化成兜底的"收藏失败"，查不到真因（用户 2026-09-19 复报）。
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let fallback = wasCollected ? "取消收藏失败" : "收藏失败"
        TiebaStatusPill.shared.show(message: detail.isEmpty ? fallback : detail, style: .error)
      }
    }
  }

  /// 收藏态落 UI（乐观写入与失败回滚**同一份**）：isCollected + 浮条星标。
  private func applyCollectedState(_ value: Bool) {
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

  func toggleAgree(_ post: TiebaThreadPost) {
    // 主贴（1 楼）的赞在服务端是**帖级赞**：obj_type=3 + 首楼 pid。拿 obj_type=1 打首楼
    // 会被服务端按"楼层不存在"拒绝——issue #13 反馈的"帖子页主贴右上角红心 100% 失败"，
    // 而底栏浮条用同一个 pid + obj_type=3 是成功的。所以主贴红心改走帖级链路，
    // 并同步翻转/回滚浮条与主贴行两处显示，避免两个显示面状态漂移。
    if let mainPost, post.id == mainPost.id {
      agreeMainPost(post)
      return
    }
    guard requireLogin(), runOnce("agree:\(post.id)") else { return }
    let next = !post.isAgree
    setAgreed(next, postId: post.id)
    republishRow(postId: post.id)
    Task { @MainActor in
      defer { finishOnce("agree:\(post.id)") }
      do {
        try await TiebaThreadActionAPI.setAgree(
          threadId: threadId,
          postId: post.id,
          agree: next,
          objType: 1
        )
        // 请求期间列表可能刷新过，响应里还是点赞前的样子：以这次成功的结果为准。
        markEdited(post.id)
        TiebaSceneHaptics.fire("action-success")
        TiebaStatusPill.shared.show(message: next ? "点赞成功" : "已取消点赞", style: .success)
      } catch {
        // 「已经点过赞了」= 目标态已达成（幂等翻转）：保持乐观态不回滚。
        if next, TiebaThreadActionAPI.isAlreadyAgreed(error) {
          markEdited(post.id)
          TiebaSceneHaptics.fire("action-success")
          TiebaStatusPill.shared.show(message: "点赞成功", style: .success)
          return
        }
        setAgreed(!next, postId: post.id)
        republishRow(postId: post.id)
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "点赞失败，请稍后重试", style: .error)
      }
    }
  }

  /// 主贴红心 = 帖级点赞（见 toggleAgree 顶部注释）：与底栏浮条同一条链路，
  /// 额外同步主贴行的 isAgree/agreeNum（两处显示同一个"已赞"状态）。
  private func agreeMainPost(_ post: TiebaThreadPost) {
    // 优先信 thread（浮条的数据源）；线程信息还没回来时退回主贴行自己。
    submitThreadAgree(!(thread?.hasAgree ?? post.isAgree), mainPostId: post.id)
  }

  /// 底栏浮条点赞。只动浮条：主贴行不画赞，不必为它重建一次主贴卡。
  private func agreeThread() {
    guard let thread else { return }
    submitThreadAgree(!thread.hasAgree, mainPostId: nil)
  }

  /// 帖级赞的在途标记，也是 markEdited 里代表「整帖」的键。赞和踩共用，两者不会同时在途。
  static let threadAgreeKey = "threadAgree"

  /// 帖级赞的提交：乐观翻转 → 请求 → 失败退回。
  private func submitThreadAgree(_ next: Bool, mainPostId: String?) {
    guard requireLogin(), runOnce(Self.threadAgreeKey) else { return }
    // 触觉在**触摸回调里同步发**（改前在下面的 Task 体内：主 actor 调度一跳才振，
    // 且排在乐观更新之后——主线程正忙时这一跳就是可感的延迟）。
    TiebaSceneHaptics.fire("like")
    applyThreadAgree(next, mainPostId: mainPostId)
    Task { @MainActor in
      defer { finishOnce(Self.threadAgreeKey) }
      do {
        try await TiebaThreadActionAPI.setAgree(
          threadId: threadId,
          // 拿不到首楼 id 时退回帖子 id（旧实现同判据「首楼 id 缺省回落帖子 id」；帖子页
          // 几乎恒有 mainPost，这条只是兜底）。
          postId: firstFloorPostId.isEmpty ? threadId : firstFloorPostId,
          agree: next,
          objType: 3
        )
      } catch {
        // 「已经点过赞了」= 目标态已达成（幂等翻转）：保持乐观态不回滚。
        guard next, TiebaThreadActionAPI.isAlreadyAgreed(error) else {
          applyThreadAgree(!next, mainPostId: mainPostId)
          TiebaSceneHaptics.fire("action-fail")
          TiebaStatusPill.shared.show(message: "点赞失败，请稍后重试", style: .error)
          return
        }
      }
      // 请求期间列表可能刷新过，响应里还是点赞前的样子：以这次成功的结果为准。
      markEdited(Self.threadAgreeKey)
      if let mainPostId { markEdited(mainPostId) }
      TiebaSceneHaptics.fire("action-success")
      TiebaStatusPill.shared.show(message: next ? "点赞成功" : "已取消点赞", style: .success)
    }
  }

  /// 帖级赞的显示态写入（乐观态与失败退回同一份）：thread.hasAgree/zanNum + 浮条，
  /// 从主贴红心点的还要带上主贴行。
  private func applyThreadAgree(_ agreed: Bool, mainPostId: String?) {
    setThreadAgreed(agreed)
    if let mainPostId {
      setAgreed(agreed, postId: mainPostId)
      republishRow(postId: mainPostId)
    }
  }

  /// 从当前值起算，状态没变就不动计数：拿点击前存下的旧值去加减，失败时会多减一次；
  /// 期间刷新到新数据，也不该再被退一次。
  private func setThreadAgreed(_ agreed: Bool) {
    if var current = thread, current.hasAgree != agreed {
      current.hasAgree = agreed
      current.zanNum = max(0, current.zanNum + (agreed ? 1 : -1))
      thread = current
      markEdited(Self.threadAgreeKey)
    }
    syncFloatingBar()
  }

  /// 楼层赞的显示态写入，规则同 setThreadAgreed。
  private func setAgreed(_ agreed: Bool, postId: String) {
    patchPost(postId) {
      guard $0.isAgree != agreed else { return }
      $0.isAgree = agreed
      $0.agreeNum = max(0, $0.agreeNum + (agreed ? 1 : -1))
    }
  }

  /// 点赞的单行重建（乐观态与失败回滚同路径）：整页 publish 会把每层楼的富文本
  /// 装配与 TextKit 测量全部重跑一遍，而点赞只改本行的 isAgree/agreeNum。
  private func republishRow(postId: String) {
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
    return "https://tieba.baidu.com/p/\(threadId)?pid=\(postId)\(seeLz ? "&see_lz=1" : "")"
  }

  func openSubPosts(_ post: TiebaThreadPost) {
    guard !post.id.isEmpty else { return }
    TiebaNavigator.shared.navigate(
      .subposts(
        threadId: threadId,
        postId: post.id,
        forumId: thread?.forumId ?? "",
        // 热门档服务端不回楼层号（floor=0）：传 nil 让楼中楼页显示"第?楼"，
        // 首包后由 floorPost.floor 补——传 0 会顶栏固定成"第0楼回复"（用户实证）。
        floor: post.floor > 0 ? post.floor : nil,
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
      guard let page = Int(raw.trimmingCharacters(in: .whitespaces)), page >= 1,
            self.totalPages == 0 || page <= self.totalPages
      else {
        TiebaStatusPill.shared.show(
          message: self.totalPages > 0
            ? "请输入 1-\(self.totalPages) 之间的页码"
            : "请输入有效的页码",
          style: .info
        )
        return
      }
      guard page != self.currentPage else { return }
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
    Task { @MainActor in
      defer { self.finishOnce("poll:\(postId)") }
      do {
        try await TiebaThreadActionAPI.votePoll(
          threadId: targetThreadId,
          optionIndexes: nextPolled
        )
        self.markEdited(postId)
        TiebaSceneHaptics.fire("action-success")
        TiebaStatusPill.shared.show(message: "投票成功", style: .success)
      } catch {
        self.patchPost(postId) { $0.poll = poll }
        self.republishRow(postId: postId)
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "投票失败，请稍后重试", style: .error)
      }
    }
  }

  /// F-C：点踩/取消点踩。与赞互斥：踩下去先本地清赞（服务端 agree_type=5 会顶掉赞，
  /// 不额外发一次取消赞请求），失败把赞态与 thread 浮条一起回滚。
  private func toggleDisagree(postId: String) {
    guard let snapshot = sourcePost(id: postId) else { return }
    let isMain = postId == mainPost?.id
    // 踩和赞是服务端同一个互斥状态，共用一个在途标记：同时在途时谁先回来都会把另一个退错。
    let actionKey = isMain ? Self.threadAgreeKey : "agree:\(postId)"
    guard requireLogin(), runOnce(actionKey) else { return }
    let next = !snapshot.isDisagree
    // 主贴踩落到首楼 id（与点赞同判据）；objs_type 3 = 帖级、1 = 楼层。
    let targetPostId = isMain && firstFloorPostId.isEmpty == false ? firstFloorPostId : postId
    let objType = isMain ? 3 : 1
    let clearsAgree = next && snapshot.isAgree
    let clearsThreadAgree = next && isMain && thread?.hasAgree == true
    TiebaSceneHaptics.fire("toggle")
    if clearsThreadAgree { setThreadAgreed(false) }
    if clearsAgree { setAgreed(false, postId: postId) }
    setDisagreed(next, postId: postId)
    republishRow(postId: postId)
    Task { @MainActor in
      defer { self.finishOnce(actionKey) }
      do {
        try await TiebaThreadActionAPI.setDisagree(
          threadId: self.thread?.id ?? self.threadId,
          postId: targetPostId,
          disagree: next,
          objType: objType
        )
        self.markEdited(postId)
        if clearsThreadAgree { self.markEdited(Self.threadAgreeKey) }
        TiebaSceneHaptics.fire("action-success")
        TiebaStatusPill.shared.show(message: next ? "已点踩" : "已取消点踩", style: .success)
      } catch {
        if clearsThreadAgree { self.setThreadAgreed(true) }
        if clearsAgree { self.setAgreed(true, postId: postId) }
        self.setDisagreed(!next, postId: postId)
        self.republishRow(postId: postId)
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: "点踩失败，请稍后重试", style: .error)
      }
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
