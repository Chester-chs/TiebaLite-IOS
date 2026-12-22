// 帖子卡片点赞的提交器（推荐流 / 话题 / 搜索 / 用户主页共用）。
//
// 页面点下去先改屏上的状态，再把"想要的状态"交给这里。同一帖同一时间只有一个请求在途，
// 连点只会改变最终要提交的状态 —— 各发各的请求时，迟到的失败会把后点的状态也退回去，
// 计数跟着多减一次。
import Foundation

@MainActor
final class TiebaThreadLikeSubmitter {
  enum Outcome {
    /// 服务端已是 liked 这个状态。
    case done(liked: Bool)
    /// 服务端回「已经点过赞」：同样以 liked 为准，只是不必再报一次成功。
    case alreadyDone(liked: Bool)
    /// 没提交成功：页面退回 restore 这个状态并提示。
    case failed(restore: Bool)
    /// 途中切了账号：退回 restore，不提示（那是上一个账号的操作）。
    case accountChanged(restore: Bool)
  }

  private struct Request {
    let liked: Bool
    let finish: @MainActor (Outcome) -> Void
  }

  /// 每个帖子最后一次点击要的状态；有值 = 这个帖子正有请求在途。
  private var pending: [String: Request] = [:]

  /// - Parameters:
  ///   - knownFirstPostId: 列表接口给的首楼 id；不可信时传空串，这里会按需拉一次帖子首页。
  ///   - finish: 只在"用户没有再改主意"时回调一次；连点抵消掉的不回调。
  func submit(
    threadId: String,
    knownFirstPostId: String,
    liked: Bool,
    finish: @escaping @MainActor (Outcome) -> Void
  ) {
    let isRunning = pending[threadId] != nil
    pending[threadId] = Request(liked: liked, finish: finish)
    guard !isRunning else { return }
    let uid = TiebaSession.activeUid
    Task { @MainActor in
      defer { pending[threadId] = nil }
      // 服务端当前的状态：每成功一次就跟着变，失败时页面退回到它。
      var confirmed = !liked
      let postId = await TiebaThreadActionAPI.resolveThreadFirstPostId(
        threadId: threadId, known: knownFirstPostId)
      while let request = pending[threadId], request.liked != confirmed {
        guard TiebaSession.activeUid == uid else {
          request.finish(.accountChanged(restore: confirmed))
          return
        }
        guard let postId else {
          request.finish(.failed(restore: confirmed))
          return
        }
        var outcome = Outcome.done(liked: request.liked)
        do {
          try await TiebaThreadActionAPI.setAgree(
            threadId: threadId, postId: postId, agree: request.liked)
          confirmed = request.liked
        } catch {
          if TiebaThreadActionAPI.isAlreadyAgreed(error) {
            confirmed = request.liked
            outcome = .alreadyDone(liked: request.liked)
          } else {
            outcome = .failed(restore: confirmed)
          }
        }
        // 等结果时用户又点了一次：这次的结果作废，回到循环按最新的状态决定还要不要提交。
        guard let latest = pending[threadId], latest.liked == request.liked else { continue }
        guard TiebaSession.activeUid == uid else {
          latest.finish(.accountChanged(restore: confirmed))
          return
        }
        latest.finish(outcome)
        if case .failed = outcome { return }
      }
    }
  }
}
