// 帖子卡片点赞的提交器（推荐流 / 话题 / 搜索 / 用户主页共用）。
//
// 页面点下去先改屏上的状态，再把"想要的状态"交给这里。同一账号对同一帖同一时间只有一个
// 请求在途，连点只会改变最终要提交的状态 —— 各发各的请求时，迟到的失败会把后点的状态也
// 退回去，计数跟着多减一次。
import UIKit

@MainActor
final class TiebaThreadLikeSubmitter {
  enum Outcome {
    /// 服务端已是 liked 这个状态。
    case done(liked: Bool)
    /// 服务端回「已经点过赞」：同样以 liked 为准，只是不必再报一次成功。
    case alreadyDone(liked: Bool)
    /// 最后一次点击没提交成功：页面退回 restore 这个状态并提示。
    case failed(restore: Bool)

    /// 页面该显示的点赞态。
    var liked: Bool {
      switch self {
      case .done(let liked), .alreadyDone(let liked): return liked
      case .failed(let restore): return restore
      }
    }
  }

  /// 按账号分开排队：换号后新账号点同一帖要自己发请求，不能并进上一个账号的那一次。
  private struct Key: Hashable {
    let uid: String
    let threadId: String
  }

  private struct Request {
    /// 每次点击都是新的一版。赞、取消、再赞，第三次要的状态和第一次一样，
    /// 只比状态的话，第一次失败会把第三次也当成失败退回去。
    let version: Int
    let liked: Bool
    let finish: @MainActor (Outcome) -> Void
    let alreadyLiked: (@MainActor () -> Void)?
  }

  /// 每个帖子最后一次点击要的状态；有值 = 这个帖子正有请求在途。
  private var pending: [Key: Request] = [:]
  private var lastVersion = 0

  /// 换了账号时回调。屏上的红心还是上一个账号的，再点就成了替新账号取消点赞，
  /// 页面要在这里把它们按没赞重画；新账号自己赞过哪些，等下次刷新再取。
  var onAccountChange: (@MainActor () -> Void)?
  private var accountUid = TiebaSession.activeUid
  private var sessionObservation: TiebaPreferenceObservation?

  init() {
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.accountMayHaveChanged() }
    }
    sessionObservation = TiebaPreferenceObservation(observer: token)
  }

  /// 登录会连发几次会话通知，资料回填也发同一条，uid 没变就不动。
  /// 从没登录变成登录也不用动：没登录时屏上没有红心。
  private func accountMayHaveChanged() {
    let previous = accountUid
    accountUid = TiebaSession.activeUid
    if !previous.isEmpty, previous != accountUid { onAccountChange?() }
  }

  /// - Parameters:
  ///   - knownFirstPostId: 列表接口给的首楼 id；不可信时传空串，这里会按需拉一次帖子首页。
  ///   - finish: 只在"用户没有再改主意、账号也没换"时回调一次；连点抵消掉的不回调。
  ///   - alreadyLiked: 服务端说这帖早就赞过了。赞完马上又取消时 finish 只报取消的结果，
  ///     所以单独通知；接口不给点赞态的列表（搜索）靠它改正计数。
  func submit(
    threadId: String,
    knownFirstPostId: String,
    liked: Bool,
    finish: @escaping @MainActor (Outcome) -> Void,
    alreadyLiked: (@MainActor () -> Void)? = nil
  ) {
    let key = Key(uid: TiebaSession.activeUid, threadId: threadId)
    let isRunning = pending[key] != nil
    lastVersion += 1
    pending[key] = Request(
      version: lastVersion, liked: liked, finish: finish, alreadyLiked: alreadyLiked)
    guard !isRunning else { return }
    Task { @MainActor in
      defer { pending[key] = nil }
      // 服务端当前的状态：每成功一次就跟着变，失败时页面退回到它。
      var confirmed = !liked
      var postId: String?
      while TiebaSession.activeUid == key.uid, let request = pending[key], request.liked != confirmed {
        if postId == nil {
          postId = await TiebaThreadActionAPI.resolveThreadFirstPostId(
            threadId: threadId, known: knownFirstPostId)
          // 查首楼期间可能又点了一次，或者换了账号：回去重新核对，再决定发什么。
          if postId != nil { continue }
        }
        var outcome = Outcome.failed(restore: confirmed)
        if let postId {
          do {
            try await TiebaThreadActionAPI.setAgree(
              threadId: threadId, postId: postId, agree: request.liked)
            confirmed = request.liked
            outcome = .done(liked: confirmed)
          } catch {
            if TiebaThreadActionAPI.isAlreadyAgreed(error) {
              confirmed = request.liked
              outcome = .alreadyDone(liked: confirmed)
            }
          }
        }
        // 途中换了账号：页面可能已经是新账号的内容，上一个账号的结果不能写回去。
        guard TiebaSession.activeUid == key.uid, let latest = pending[key] else { return }
        if case .alreadyDone(liked: true) = outcome { latest.alreadyLiked?() }
        if latest.version != request.version {
          // 等结果时又点过：旧请求失败不算数，按最后一次点击决定还要不要提交。
          if latest.liked != confirmed { continue }
          if case .failed = outcome { return }
        }
        latest.finish(outcome)
        return
      }
    }
  }
}

extension TiebaThreadLikeSubmitter.Outcome {
  /// 触觉加顶部提示。结果回来时用户已经离开这一页就不出声，否则提示会弹在别的页面上。
  @MainActor
  func announce(on page: UIViewController, in host: UIView? = nil) {
    guard page.isShowingToUser else { return }
    switch self {
    case .done(let liked):
      TiebaSceneHaptics.fire("action-success")
      TiebaStatusPill.shared.show(
        message: liked ? "点赞成功" : "已取消点赞", style: .success, in: host)
    case .alreadyDone:
      TiebaSceneHaptics.fire("action-success")
    case .failed:
      TiebaSceneHaptics.fire("action-fail")
      TiebaStatusPill.shared.show(message: "点赞失败，请稍后重试", style: .error, in: host)
    }
  }
}

private extension UIViewController {
  /// 用户此刻看的就是这一页：在窗口里，没被推进来的页面盖住，也没横滑到屏幕外（首页分段）。
  var isShowingToUser: Bool {
    guard let view = viewIfLoaded, let window = view.window else { return false }
    var child: UIViewController = self
    while let parent = child.parent {
      if let navigation = parent as? UINavigationController, navigation.topViewController !== child {
        return false
      }
      child = parent
    }
    let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    return window.bounds.contains(view.convert(center, to: window))
  }
}
