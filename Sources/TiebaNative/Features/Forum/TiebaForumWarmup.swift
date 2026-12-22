// TiebaForumWarmup —— 进吧预热（按下预载，参照 cilicili 的 pressed preload）
//
// 在「关注的吧」里手指按下某个吧（还没松开）就开始拉吧页首屏的 bootstrap（frs/page rn=1：
// 板块表 + 吧名片 + 精品分类）。吧页打开时直接接手这个任务：在途就等它，已经拿到就直接用，
// 省掉「按下 → 松手 → 压栈 → 吧页发请求」这一段等待。20 秒内没被接手就作废（不占内存，
// 也不会把旧数据喂给晚些才打开的吧页）。只在内存里，不落盘。
import Foundation

@MainActor
enum TiebaForumWarmup {
  private struct Pending {
    let task: Task<TiebaForumBoardBootstrap, Error>
    let startedAt: Date
    /// 发起时的账号：名片里的关注、签到状态和凭据都属于它，换号后作废。
    let uid: String
  }

  private static var pending: [String: Pending] = [:]
  private static let maxAge: TimeInterval = 20

  /// 按下某个吧时调用；同一个吧已在预热就不重复发。
  static func prefetch(forumName: String) {
    let name = forumName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    prune()
    guard pending[name] == nil else { return }
    let task = Task { try await TiebaForumBoardAPI.bootstrap(forumName: name) }
    pending[name] = Pending(task: task, startedAt: Date(), uid: TiebaSession.activeUid)
  }

  /// 吧页首屏调用：当前账号有 20 秒内的预热就交出那个任务（接手一次即移除），否则 nil。
  static func take(forumName: String) -> Task<TiebaForumBoardBootstrap, Error>? {
    prune()
    let name = forumName.trimmingCharacters(in: .whitespacesAndNewlines)
    return pending.removeValue(forKey: name)?.task
  }

  private static func prune() {
    let now = Date()
    let uid = TiebaSession.activeUid
    pending = pending.filter {
      $0.value.uid == uid && now.timeIntervalSince($0.value.startedAt) < maxAge
    }
  }
}
