// 帖子卡片点赞的提交器（推荐流 / 话题 / 搜索 / 用户主页 / 吧页共用）。
//
// 页面点下去先改屏上的状态，再把"想要的状态"交给这里。排队、补发和失败退回都由
// TiebaThreadLedger 统一做：帖子页和各个列表用的是同一份，在哪一处点的赞，别处的卡片
// 也跟着变。
import UIKit

@MainActor
final class TiebaThreadLikeSubmitter {
  enum Outcome {
    /// 服务端已是 liked 这个状态。
    case done(liked: Bool)
    /// 服务端回「已经点过赞」：同样以 liked 为准，只是不必再报一次成功。
    case alreadyDone(liked: Bool)
    /// 最后一次点击没提交成功：页面退回 restore 这个状态并提示 message。
    case failed(restore: Bool, message: String)

    /// 页面该显示的点赞态。
    var liked: Bool {
      switch self {
      case .done(let liked), .alreadyDone(let liked): return liked
      case .failed(let restore, _): return restore
      }
    }
  }

  /// UID 变化后由页面丢弃旧数据并重新拉取。
  var onAccountChange: (@MainActor () -> Void)?
  /// 同一帖的赞变了，包括在帖子页或别的列表里点的。页面按帖子 id 找到卡片改过来，
  /// 本来就是这个状态的不要动，否则计数会重复加减。
  var onLikeChange: (@MainActor (_ threadId: String, _ liked: Bool) -> Void)?
  /// 服务端说这一帖早就赞过了：接口给的赞数里已经有自己这一个。
  var onAlreadyLiked: (@MainActor (_ threadId: String) -> Void)?
  /// 没提交成功，又回到不知道自己赞没赞过。只有 knowsLikes 为 false 的列表会收到。
  var onLikeUnknown: (@MainActor (_ threadId: String) -> Void)?
  /// 列表的接口给不给自己赞没赞过。搜索、用户主页不给，传 false。
  let knowsLikes: Bool
  private var accountUid = TiebaSession.activeUid
  private var sessionObservation: TiebaPreferenceObservation?

  init(knowsLikes: Bool = true) {
    self.knowsLikes = knowsLikes
    TiebaThreadLedger.shared.register(self)
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.accountMayHaveChanged() }
    }
    sessionObservation = TiebaPreferenceObservation(observer: token)
  }

  /// 登录会连发几次会话通知，资料回填也发同一条，uid 没变就不动。
  /// 游客登录同样换代，原来的列表没有本人赞态。
  private func accountMayHaveChanged() {
    let previous = accountUid
    accountUid = TiebaSession.activeUid
    if previous != accountUid { onAccountChange?() }
  }

  // MARK: - 拉列表

  /// 发列表请求之前记下它，结果回来交给 `reconcile`。
  var mark: Int { TiebaThreadLedger.shared.revision }

  /// 请求发出之后才点的赞，回来的数据里还没有：补上，免得刚点亮的红心又灭了。
  /// `mark` 传 0 表示这份数据是旧缓存，本次运行里点过的都要补；只有一部分来自旧缓存时，
  /// 在 `cachedAtById` 中分别保留每一条的来源时间。
  func reconcile(
    _ items: inout [TiebaTypedFeedItem], since mark: Int, cachedAtById: [String: Int64] = [:],
    fetchedAt: Int64? = nil
  ) {
    for index in items.indices {
      let key = Self.key(items[index].resolvedThreadTarget().threadId)
      let cached = cachedAtById[items[index].id]
      if let liked = TiebaThreadLedger.shared.value(
        for: key, since: cached == nil ? mark : 0, fetchedAt: cached ?? fetchedAt
      ) {
        items[index].setLiked(liked)
      }
    }
  }

  /// 本机是否知道赞态，nil = 不知道。搜索、用户主页的接口不说自己赞没赞过，
  /// 靠它点亮红心。`confirmed` 是服务端确认过的那一档，和 `shown` 不同就是还在等结果。
  func knownLike(threadId: String) -> (shown: Bool, confirmed: Bool)? {
    TiebaThreadLedger.shared.known(Self.key(threadId))
  }

  func overlappingLike(threadId: String, since mark: Int) -> TiebaInteractionRecord? {
    TiebaThreadLedger.shared.overlappingLike(Self.key(threadId), since: mark)
  }

  private static func key(_ threadId: String) -> TiebaThreadLedger.Key {
    TiebaThreadLedger.Key(uid: TiebaSession.activeUid, threadId: threadId, item: .threadLike)
  }

  // MARK: - 提交

  /// 一次点击的答复，提交时记下、收尾时用。
  @MainActor
  private final class Answer {
    var wasAlreadyLiked = false
  }

  /// - Parameters:
  ///   - knownFirstPostId: 列表接口给的首楼 id；不可信时传空串，这里会按需拉一次帖子首页。
  ///   - finish: 只在"用户没有再改主意、账号也没换"时回调一次；连点抵消掉的不回调。
  func submit(
    threadId: String,
    knownFirstPostId: String,
    liked: Bool,
    total: Double? = nil,
    finish: @escaping @MainActor (Outcome) -> Void
  ) {
    let key = Self.key(threadId)
    let answer = Answer()
    TiebaThreadLedger.shared.set(
      liked, for: key, knowsPrior: knowsLikes, total: total,
      send: { wanted in
        try await TiebaThreadLedger.shared.sendThreadLike(
          wanted, for: key, knownFirstPostId: knownFirstPostId)
      },
      alreadyDone: { answer.wasAlreadyLiked = true },
      finish: { confirmed, failure in
        if let failure {
          finish(.failed(
            restore: confirmed, message: TiebaThreadLedger.likeFailureText(failure)))
        } else {
          finish(answer.wasAlreadyLiked ? .alreadyDone(liked: confirmed) : .done(liked: confirmed))
        }
      }
    )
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
    case .failed(_, let message):
      TiebaSceneHaptics.fire("action-fail")
      TiebaStatusPill.shared.show(message: message, style: .error, in: host)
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
