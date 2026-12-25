import Foundation
import UserNotifications

/// 自动签到：BGProcessingTask 工作体、签到协调状态（day-scoped、uid 命名空间）、
/// 签到提醒本地通知。
extension TiebaBackgroundSync {
  func performAutoSign() async throws {
    let snapshot = TiebaBackgroundSnapshot.shared
    guard !snapshot.bduss.isEmpty else { return }
    let run = TiebaSignRun(
      uid: snapshot.uid, generation: TiebaFollowedForums.generation,
      day: TiebaFollowedForums.today(), background: true)
    do {
      // 后台不续期。走下面的未完成通知，让用户知道需要回到前台。
      guard run.tokenSource(hasToken: !snapshot.tbs.isEmpty) == .existing else {
        throw TiebaSignRun.Unavailable()
      }
      try await runAutoSign(run)
    } catch {
      // 失败也要告诉用户，否则会以为今天已经自动签过。
      if run.isCurrent {
        let reason = Task.isCancelled ? "系统提前结束了后台任务" : error.localizedDescription
        notifyAutoSign("自动签到未完成", "\(reason)，打开 App 可手动签到")
      }
      throw error
    }
  }

  /// 和手动签到同一套口径：先取最新关注列表，批量签，漏掉的逐个补签。
  private func runAutoSign(_ run: TiebaSignRun) async throws {
    let uid = run.uid
    let day = run.day
    try run.checkCurrent()
    let forums = try await TiebaFollowedForums.fetchAll(force: true)
    try run.checkCurrent()

    // 服务端列表的勾号有延迟，本机今天确认过的不再重复提交。
    let confirmedToday = Set(loadAutoSignSuccessIds(uid: uid, day: day))
    let targets = forums.filter { !$0.isSign && !confirmedToday.contains($0.forumId) }
    guard !targets.isEmpty else { return }

    var summary = TiebaSignSummary(total: forums.count, targets: targets.map(\.forumId))
    let slow = TiebaPreferenceSnapshot.bool("slowSignMode", default: false)
    if !slow, TiebaPreferenceSnapshot.bool("useOfficialSign", default: true) {
      let ids = targets.map(\.forumId)
      do {
        let rows = try await TiebaSignAPI.msign(forumIds: ids, run: run)
        try run.checkCurrent()
        for (id, outcome) in TiebaSignSummary.batchResults(rows, requested: ids) {
          summary.record(outcome, for: id)
        }
      } catch {
        guard run.isCurrent else { throw CancellationError() }
        try TiebaSignAPI.checkBatchFallback(error)
      }
    }

    let failAutoStop = TiebaPreferenceSnapshot.bool("failAutoStop", default: true)
    var interruption: Error?
    for forum in targets where summary.pendingIDs.contains(forum.forumId) {
      guard !Task.isCancelled, run.isCurrent else { break }
      let outcome: TiebaSignSummary.Outcome
      do {
        outcome = try await TiebaSignAPI.sign(forum, run: run)
      } catch {
        // 断网或系统收回后台时间时保留已确认的结果，当前吧仍算未处理。
        if TiebaSignAPI.failure(error) == .interrupted {
          interruption = error
          break
        }
        outcome = .failed
      }
      guard !Task.isCancelled, run.isCurrent else { break }
      summary.record(outcome, for: forum.forumId)
      if failAutoStop, outcome == .failed { break }
      let delay = slow ? Double.random(in: 3.5...8.0) : 1.2
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }

    guard run.isCurrent else { throw CancellationError() }
    saveAutoSignSuccessIds(uid: uid, day: day, ids: Array(confirmedToday.union(summary.signedIDs)))
    saveLastAutoSignSummary(
      uid: uid, day: day, success: summary.newlySigned, fail: summary.failed,
      alreadySigned: summary.signedIDs.count - summary.newlySigned, exp: summary.exp
    )
    TiebaFollowedForums.markSigned(summary.signedIDs, generation: run.generation, day: day)
    if let interruption { throw interruption }
    notifyAutoSign(summary.title, summary.resultText)
  }

  private func notifyAutoSign(_ title: String, _ body: String) {
    sendNotification(
      title, body, identifier: "sign_complete", deepLink: "tiebalite://settings/oksign",
      silent: TiebaPreferenceSnapshot.bool("signSilent", default: false)
    )
  }

  // Auto-sign coordination state (day-scoped, uid-namespaced)

  // getLastAutoSignSummary / clearAutoSignSummary 已于 2026-08-25 删除：
  // 全仓零引用（旧实现侧从未接入，前台签到走自己的协调状态），保留
  // saveLastAutoSignSummary / clearBackgroundSnapshot 的写路径。
  private func loadAutoSignSuccessIds(uid: String, day: String) -> [String] {
    guard let raw = defaults.string(forKey: autoSignSuccessKey(uid)),
          let json = decodeJSON(raw) as? [String: Any],
          json["day"] as? String == day
    else {
      return []
    }
    return json["ids"] as? [String] ?? []
  }

  private func saveAutoSignSuccessIds(uid: String, day: String, ids: [String]) {
    saveJSON(["day": day, "ids": ids], forKey: autoSignSuccessKey(uid))
  }

  private func saveLastAutoSignSummary(
    uid: String,
    day: String,
    success: Int,
    fail: Int,
    alreadySigned: Int,
    exp: Int
  ) {
    let payload: [String: Any] = [
      "day": day,
      "success": success,
      "fail": fail,
      "alreadySigned": alreadySigned,
      "exp": exp,
      "timestamp": Int(Date().timeIntervalSince1970 * 1000)
    ]
    saveJSON(payload, forKey: autoSignSummaryKey(uid))
  }

  func scheduleSignReminder(hour: Int, minute: Int) {
    var date = DateComponents()
    date.hour = hour
    date.minute = minute
    // 固定 id 重排即覆盖（同 id 的 pending 请求被替换），无需先 remove。
    TiebaNotificationCenter.shared.deliver(
      identifier: "auto_sign_reminder",
      title: "一键签到",
      body: "已安排，将在系统空闲时尝试",
      playSound: true,
      dataType: "auto_sign_reminder",
      trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: true)
    )
  }

  func cancelSignReminder() {
    TiebaNotificationCenter.shared.cancel(identifier: "auto_sign_reminder")
  }
}
