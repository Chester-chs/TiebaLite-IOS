// 首页「一键签到」的实现：
// 官方批量 msign（与后台自动签到同一条通道）为主，失败/关闭官方接口时按吧串行
// sign 兜底；结果走应用内 pill + 触觉，勾号回填关注列表。
// 展示位二选一（设置）：灵动岛 Live Activity / 通知栏进度横幅。
import Foundation
import UIKit
import UserNotifications
import os

extension TiebaSignRun {
  var isCurrent: Bool {
    matches(uid: TiebaBackgroundSnapshot.shared.uid, generation: TiebaFollowedForums.generation,
            day: TiebaFollowedForums.today())
  }

  func checkCurrent() throws {
    try Task.checkCancellation()
    guard isCurrent else { throw CancellationError() }
  }

  struct Unavailable: LocalizedError {
    var errorDescription: String? { "登录信息需要更新" }
  }
}

/// 批量与单吧签到的唯一请求入口：前台一键签到与后台自动签到（BGTask）共用，
/// 避免 user_id / stoken 这类参数在两条路径上漂移。
nonisolated enum TiebaSignAPI {
  private static let log = Logger(subsystem: "com.tiebalite.app", category: "sign")

  static func failure(_ error: Error) -> TiebaSignSummary.RequestFailure {
    guard !Task.isCancelled, TiebaNetworkMonitor.shared.snapshot().isConnected else { return .interrupted }
    if error is TiebaSignRun.Unavailable { return .interrupted }
    // 续期 tbs 途中换了账号：这一轮签到是上一个账号的，和 checkCurrent 发现换号时一样按中断收场。
    if error is TiebaAccountChangedError { return .interrupted }
    if let client = error as? TiebaClientError {
      switch client {
      case .httpStatus, .invalidResponse: return .retryIndividually
      case .cancelled: return .interrupted
      default: return .other
      }
    }
    return .classify(error)
  }

  static func checkBatchFallback(_ error: Error) throws {
    guard failure(error) == .retryIndividually else { throw error }
    // 只记错误类别和码，服务端正文可能带有用户信息。
    let reason: String
    if let batch = error as? TiebaSignSummary.BatchError {
      reason = batch.code.map { "接口错误 \($0)" } ?? "批量结果无效"
    } else if let client = error as? TiebaClientError {
      reason = client.localizedDescription
    } else {
      let cause = error as NSError
      reason = "\(cause.domain) \(cause.code)"
    }
    log.error("批量签到改为逐吧补签：\(reason, privacy: .public)")
  }

  // 每次取用都检查，防止后台取名单时或两次补签之间 tbs 已被清掉。
  private static func token(for run: TiebaSignRun) async throws -> String {
    try run.checkCurrent()
    let existing = TiebaBackgroundSnapshot.shared.tbs
    switch run.tokenSource(hasToken: !existing.isEmpty) {
    case .existing: return existing
    case .renew: return try await TiebaSession.requireTbs()
    case .unavailable: throw TiebaSignRun.Unavailable()
    }
  }

  static func msign(forumIds: [String], run: TiebaSignRun, timeout: Double = 25) async throws -> [[String: Any]] {
    let snapshot = TiebaBackgroundSnapshot.shared
    let tbs = try await token(for: run)
    try run.checkCurrent()
    let response = try await TiebaNativeClient.shared.postForm(
      urlString: "https://c.tieba.baidu.com/c/c/forum/msign",
      fields: [
        "forum_ids": forumIds.joined(separator: ","),
        "tbs": tbs,
        "authsid": "null",
        "stoken": snapshot.stoken,
        "user_id": run.uid,
      ],
      includeCommon: true,
      includeSign: true,
      requestId: "native-msign-\(UUID().uuidString)",
      timeout: timeout
    )
    return try TiebaSignSummary.batchRows(response)
  }

  static func sign(_ forum: TiebaForumInfo, run: TiebaSignRun) async throws -> TiebaSignSummary.Outcome {
    try Task.checkCancellation()
    guard TiebaNetworkMonitor.shared.snapshot().isConnected else { throw URLError(.notConnectedToInternet) }
    let tbs = try await token(for: run)
    try run.checkCurrent()
    return try await TiebaForumFeedAPI.sign(
      forumName: forum.forumName,
      tbs: tbs,
      forumId: forum.forumId
    )
  }
}

@MainActor
final class TiebaSignService {
  static let shared = TiebaSignService()

  private(set) var isSigning = false

  /// 逐吧进度（设置页「进度列表」消费；关注列表只看 isSigning）。
  struct ProgressItem {
    var forumId = ""
    var forumName = ""
    /// pending / signing / success / alreadySigned / failed
    var status = "pending"
    var exp = 0
  }
  private(set) var progressItems: [ProgressItem] = []
  private(set) var summary: TiebaSignSummary?
  private var generation: UInt?
  private var day = ""
  var hasCurrentRun: Bool {
    generation == TiebaFollowedForums.generation && day == TiebaFollowedForums.today()
  }
  var shouldCelebrate: Bool {
    hasCurrentRun && lastError == nil && summary?.allSigned == true && (summary?.newlySigned ?? 0) > 0
  }
  /// 整轮中断的原因（设置页错误区块用；开始新一次签到即清空）。
  private(set) var lastError: String?
  /// 本轮第一个没签上的吧和服务端给的原因，结果页用它说明为什么停下。
  private(set) var failureReason: String?
  /// 关注列表可能同时有两个实例，进度统一走多观察者。
  private var progressObservers: [UUID: () -> Void] = [:]
  private var cancelRequested = false

  /// 请求取消：当前吧结束后停止（旧页「取消签到」同语义）。
  func cancel() { cancelRequested = true }

  @discardableResult
  func addProgressObserver(_ observer: @escaping () -> Void) -> UUID {
    let id = UUID()
    progressObservers[id] = observer
    return id
  }

  func removeProgressObserver(_ id: UUID) {
    progressObservers.removeValue(forKey: id)
  }

  private func notifyProgress() {
    for observer in progressObservers.values { observer() }
  }

  /// 一次进度刷新：页内观察者 + 灵动岛一起推。展示位原来只在开始与结束各写一次，
  /// 中途完全不动（用户："没有实时同步进度"）。
  /// ⚠️ 只推灵动岛：通知栏那条进度横幅（原 signDisplayMode=notification）实测永远停在
  /// 0/N（投递后无人更新），用户在通知中心看到一条卡死 0 的通知，已整体删除。
  private func publishProgress(_ progress: TiebaSignSummary, activityId: String?, name: String = "") {
    summary = progress
    notifyProgress()
    guard let activityId else { return }
    let state = TiebaLiveActivityKitAttributes.ContentState(raw: activityState(name: name, signing: true))
    Task { await TiebaLiveActivityManager.shared.update(activityId: activityId, state: state) }
  }

  private func apply(_ outcome: TiebaSignSummary.Outcome, at index: Int, to progress: inout TiebaSignSummary) {
    progress.record(outcome, for: progressItems[index].forumId)
    switch outcome {
    case .signed(let points):
      progressItems[index].status = "success"
      progressItems[index].exp = points
    case .alreadySigned:
      progressItems[index].status = "alreadySigned"
    case .failed:
      progressItems[index].status = "failed"
    }
  }

  private init() {}

  func start(presenter: UIViewController) {
    guard !isSigning else { return }
    let snapshot = TiebaBackgroundSnapshot.shared
    guard !snapshot.bduss.isEmpty else {
      TiebaSceneHaptics.fire("action-fail")
      TiebaAppHooks.showSignToast("未登录或登录信息已过期，请重新登录", success: false, on: presenter)
      return
    }
    isSigning = true
    cancelRequested = false
    lastError = nil
    failureReason = nil
    progressItems = []
    summary = nil
    let uid = snapshot.uid
    let generation = TiebaFollowedForums.generation
    self.generation = generation
    day = TiebaFollowedForums.today()
    let run = TiebaSignRun(uid: uid, generation: generation, day: day, background: false)
    notifyProgress()

    // 展示位只有灵动岛（liveActivitySignEnabled 关掉就后台静默完成）。
    let islandMode = TiebaPreferenceSnapshot.bool("liveActivitySignEnabled", default: true)
    let activityId: String? = islandMode ? startActivity() : nil

    Task { @MainActor in
      // 最后一批进度在写回勾号之前发布。所有结束路径都要在写回、退出签到态后再刷新一次。
      defer {
        isSigning = false
        notifyProgress()
      }
      // 慢速签到可能跨天或换号。旧任务不能回填新一天或新账号的勾号。
      @MainActor func checkList() throws {
        try run.checkCurrent()
      }
      do {
        try checkList()
        let forums = try await TiebaFollowedForums.fetchAll(force: true)
        try checkList()
        let targets = forums.filter { !$0.isSign }
        var progress = TiebaSignSummary(total: forums.count, targets: targets.map(\.forumId))
        progressItems = targets.map { ProgressItem(forumId: $0.forumId, forumName: $0.forumName) }
        publishProgress(progress, activityId: activityId)

        let official = TiebaPreferenceSnapshot.bool("useOfficialSign", default: true)
          && !TiebaPreferenceSnapshot.bool("slowSignMode", default: false)
        var remaining = targets
        if official {
          // 官方 msign 原来一次提交全部吧：服务端一次返回，进度只能"从准备中直接跳
          // 完成"（用户实证"没有实时同步进度"）。按每批 5 个切块，每批回来就推进度。
          let chunkSize = 5
          var offset = 0
          while offset < targets.count, !cancelRequested {
            try checkList()
            let chunk = targets[offset..<min(offset + chunkSize, targets.count)]
            for index in chunk.indices { progressItems[index].status = "signing" }
            publishProgress(progress, activityId: activityId, name: chunk.first?.forumName ?? "")
            let ids = chunk.map(\.forumId)
            let outcomes: [String: TiebaSignSummary.Outcome]
            do {
              outcomes = try await Self.signBatch(ids, run: run)
            } catch {
              try checkList()
              for index in chunk.indices { progressItems[index].status = "pending" }
              if cancelRequested { break }
              // 超时不代表没签上，保留未确认的吧，由单吧返回确认是否已签。
              try TiebaSignAPI.checkBatchFallback(error)
              failureReason = error.localizedDescription
              break
            }
            try checkList()
            for index in chunk.indices {
              if let outcome = outcomes[targets[index].forumId] {
                apply(outcome, at: index, to: &progress)
              } else {
                progressItems[index].status = "pending"
              }
            }
            publishProgress(progress, activityId: activityId, name: chunk.last?.forumName ?? "")
            offset += chunkSize
          }
          remaining = targets.filter { progress.pendingIDs.contains($0.forumId) }
        }
        let failAutoStop = TiebaPreferenceSnapshot.bool("failAutoStop", default: true)
        let slow = TiebaPreferenceSnapshot.bool("slowSignMode", default: false)
        for (index, forum) in remaining.enumerated() {
          try checkList()
          if cancelRequested { break }
          guard let itemIndex = progressItems.firstIndex(where: { $0.forumId == forum.forumId }) else { continue }
          progressItems[itemIndex].status = "signing"
          publishProgress(progress, activityId: activityId, name: forum.forumName)
          let result: TiebaSignSummary.Outcome
          do {
            result = try await TiebaSignAPI.sign(forum, run: run)
          } catch {
            if TiebaSignAPI.failure(error) == .interrupted {
              progressItems[itemIndex].status = "pending"
              throw error
            }
            result = .failed
            if progress.failed == 0 { failureReason = "\(forum.displayName)：\(error.localizedDescription)" }
          }
          try checkList()
          apply(result, at: itemIndex, to: &progress)
          publishProgress(progress, activityId: activityId, name: forum.forumName)
          if failAutoStop, result == .failed { break }
          if index < remaining.count - 1 {
            // slowSignMode 对齐 Kotlin 的 3.5–8s 随机间隔；常规路径 1.2s 防风控。
            let delay = slow ? Double.random(in: 3.5...8.0) : 1.2
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
          }
        }
        try checkList()
        if progress.failed == 0 { failureReason = nil }
        if !progress.signedIDs.isEmpty {
          TiebaFollowedForums.markSigned(progress.signedIDs, generation: generation, day: day)
        }
        // 成长签到与吧签独立，全部已签也补一次，失败不回滚吧签。
        let growthDone = !cancelRequested && (targets.isEmpty || !progress.signedIDs.isEmpty)
          ? await performGrowthSign() : false
        try checkList()
        finishDisplay(activityId: activityId)
        if progress.allSigned {
          TiebaSceneHaptics.fire("action-success")
        } else if progress.signedToday > 0 {
          TiebaSceneHaptics.fire("action-warning")
        } else {
          TiebaSceneHaptics.fire("action-fail")
        }
        let growthSuffix = growthDone && progress.total > 0 ? " · 成长签到成功" : ""
        TiebaAppHooks.showSignToast(progress.resultText + growthSuffix, success: progress.allSigned, on: presenter)
      } catch {
        if !hasCurrentRun || uid != snapshot.uid {
          progressItems = []
          summary = nil
          if let activityId {
            let state = TiebaLiveActivityKitAttributes.ContentState(raw: ["title": "签到已中断"])
            await TiebaLiveActivityManager.shared.end(activityId: activityId, state: state, dismissalPolicy: .immediate)
          }
          return
        }
        lastError = error.localizedDescription
        // 后续批次出错，之前已确认的勾号仍需落地。
        if let summary, !summary.signedIDs.isEmpty {
          TiebaFollowedForums.markSigned(summary.signedIDs, generation: generation, day: day)
        }
        finishDisplay(activityId: activityId)
        TiebaSceneHaptics.fire("action-fail")
        let text = summary.map { "签到中断，\($0.resultText)" } ?? "签到失败：\(error.localizedDescription)"
        TiebaAppHooks.showSignToast(text, success: false, on: presenter)
      }
    }
  }

  /// 成长每日签到（sign_growth）。官方协议只回 BoolResponse，**没有经验值字段**，
  /// 所以只能返回「是否提交成功」，UI 提示不带 +N（见报告「未确认字段/跨域需求」）。
  /// 任何失败（未登录、tbs 缺失、allowlist 拒绝、风控）都返回 false，由调用方静默。
  private func performGrowthSign() async -> Bool {
    do {
      _ = try await TiebaSocialAPI.signGrowth()
      return true
    } catch {
      return false
    }
  }

  // MARK: - 接口

  /// 在网络侧解析非 Sendable 的 JSON，只把本批各吧的结果带回主线程。
  private nonisolated static func signBatch(_ ids: [String], run: TiebaSignRun) async throws -> [String: TiebaSignSummary.Outcome] {
    let rows = try await TiebaSignAPI.msign(forumIds: ids, run: run)
    return TiebaSignSummary.batchResults(rows, requested: ids)
  }

  // MARK: - 展示位

  private func startActivity() -> String? {
    try? TiebaLiveActivityManager.shared.start(
      payload: TiebaLiveActivityPayload(raw: activityState(name: "", signing: true))
    )
  }

  /// 收尾：先把灵动岛改成完成态并**弹一条通知**（用户要的"签到完成提醒"），
  /// 再按系统默认策略结束（结束后仍短暂留在锁屏/灵动岛，用户点得到）。
  /// 通知文案与页内 pill 同源（成功数/失败数/经验），不另造一套措辞。
  private func finishDisplay(activityId: String?) {
    guard let activityId else { return }
    let state = TiebaLiveActivityKitAttributes.ContentState(raw: activityState(name: "", signing: false))
    let alert = TiebaLiveActivityAlert(title: state.title, body: state.body ?? "")
    // 弹出提示分两条通道，按前后台二选一（都走会重复弹）：
    //   - 前台：ActivityKit 的 alertConfiguration **只在 App 不在前台时展示**，
    //     而一键签到几乎总在前台跑完 ⇒ 只靠它用户什么也看不到、要下拉通知中心
    //     才知道结果（用户 2026-09-19 报）。前台改用本地通知，横幅照常弹。
    //   - 后台/锁屏：交回 ActivityKit 的 alert（灵动岛/锁屏原生形态）。
    let inForeground = UIApplication.shared.applicationState == .active
    if inForeground {
      Task { @MainActor [generation, day] in
        // 没授权就不投递（投了也是静默丢弃），此时灵动岛仍会更新到完成态。
        var status = await TiebaNotificationCenter.shared.permissionStatus()
        if status == .notDetermined {
          status = await TiebaNotificationCenter.shared.requestPermission()
        }
        guard TiebaForegroundNotifier.allowsDelivery(status),
          generation == TiebaFollowedForums.generation, day == TiebaFollowedForums.today()
        else { return }
        TiebaNotificationCenter.shared.deliver(
          identifier: "sign-complete-\(Int(Date().timeIntervalSince1970))",
          title: alert.title,
          body: alert.body,
          playSound: true,
          dataType: "sign_complete",
          deepLink: "tiebalite://settings/oksign"
        )
      }
    }
    Task {
      await TiebaLiveActivityManager.shared.end(
        activityId: activityId,
        state: state,
        dismissalPolicy: .default,
        alert: inForeground ? nil : alert
      )
    }
  }

  /// 灵动岛的数字与圆环都表示今日已签比例。未取到关注列表时不虚构分母。
  private func activityState(name: String, signing: Bool) -> [String: Any] {
    let complete = summary?.allSigned == true
    var state: [String: Any] = [
      "title": signing ? "一键签到" : (summary?.title ?? "签到失败"),
      "subtitle": signing
        ? (name.isEmpty ? "正在准备签到" : "正在签到 \(name)")
        : (summary?.todayText ?? "未能加载关注列表"),
      "body": signing ? (summary?.todayText ?? "正在加载关注列表") : (summary?.resultText ?? "请稍后重试"),
      "currentForum": name,
      "status": signing ? "准备中" : "未完成",
      "imageName": signing ? "checkmark.circle.fill" : (complete ? "checkmark.seal.fill" : "exclamationmark.circle"),
      "tintColorHex": "#3B82F6",
    ]
    if let summary, summary.total > 0 {
      state["status"] = "\(summary.signedToday)/\(summary.total)"
      state["progress"] = Double(summary.signedToday) / Double(summary.total)
      state["extra"] = [
        "currentForum": name, "success": "\(summary.signedToday)",
        "fail": "\(summary.failed)", "exp": "\(summary.exp)",
      ]
    }
    if signing {
      state["date"] = Date().addingTimeInterval(60).timeIntervalSince1970 * 1000
    }
    return state
  }
}

// MARK: - 结果 toast（玻璃 pill）

/// 签到结果 toast：尺寸沿用旧查看器 pill（圆角 18 / 图标 18 / 2.2s 自动消失），
/// 材质走系统玻璃（部署底线 iOS 26，UIGlassEffect 恒可用），不再手写深色底。
/// ⚠️ TiebaPhotoBrowser 里还有同名用途的旧 pill（那个文件不在本批改动范围）。