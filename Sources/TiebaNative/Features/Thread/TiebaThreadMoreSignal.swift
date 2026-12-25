import UIKit

/// 帖子「更多」sheet → 帖子页的动作通道（旧实现的事件通道 'thread-more-action'
/// 的原生替身）。普通 Swift 类型，无跨平台运行时依赖：sheet 发布、帖子页按 threadId 观察。
///
/// 观察方必须在主线程调度动作（sheet 收起动画期间不能 present 新窗口），本类型
/// 只负责同步投递。
@MainActor
final class TiebaThreadMoreSignal {
  enum Action {
    /// 切到「只看楼主」还是「全部回复」：按菜单打开时显示的那一档算好，帖子页不再自己翻。
    case seeLz(Bool)
    /// 排序档位选择（热门/正序/倒序直接选一档，不再循环）。
    case selectSort(TiebaThreadSort)
    case jump
    case share
  }

  static let shared = TiebaThreadMoreSignal()

  private var observers: [UUID: (String, Action) -> Void] = [:]

  private init() {}

  func observe(_ handler: @escaping (String, Action) -> Void) -> UUID {
    let token = UUID()
    observers[token] = handler
    return token
  }

  func remove(_ token: UUID) {
    observers.removeValue(forKey: token)
  }

  func post(threadId: String, action: Action) {
    for handler in observers.values {
      handler(threadId, action)
    }
  }
}

/// 点赞、收藏账本。帖子页、楼中楼和各个帖子列表（经 TiebaThreadLikeSubmitter）共用。三条规则：
/// 1. 一条 = 账号 + 帖子 + 对象，同时只有一个请求在途。连点只改「最后要的状态」，
///    请求回来再看要不要补发。
/// 2. 没提交成功就退回服务端最后确认过的状态。两页各记各的旧值，一页的失败会把
///    另一页已经成功的赞退掉。
/// 3. 页面数据要在这一条最后一次变动之后才发出请求，才能盖过账本；请求在途时以账本为准。
@MainActor
final class TiebaThreadLedger {
  enum Item: Hashable {
    /// 整帖的赞。首楼的赞也是它，服务端没有另一份。
    case threadLike
    case postLike(String)
    case collect
  }

  struct Key: Hashable {
    let uid: String
    let threadId: String
    let item: Item
  }

  private struct Record {
    /// 屏上该显示的状态。
    var shown: Bool
    /// 服务端最后确认过的状态。
    var confirmed: Bool
    /// confirmed 只是从界面反推的：点的那个列表，接口不说自己赞没赞过。
    var isGuess: Bool
    /// 最后一次点击或提交成功时的 revision。
    var changedAt: Int
  }

  /// 最后一次点击；有值 = 这一条正有请求在途。
  private struct Request {
    let version: Int
    let send: @MainActor (Bool) async throws -> Void
    let alreadyDone: (@MainActor () -> Void)?
    let finish: @MainActor (_ confirmed: Bool, _ failure: (any Error)?) -> Void
  }

  static let shared = TiebaThreadLedger()

  /// 本机改动的序号。页面自己记的投票、点踩也从这里取号，才能和账本比先后。
  private(set) var revision = 0
  private var records: [Key: Record] = [:]
  private var requests: [Key: Request] = [:]
  private let pages = NSHashTable<TiebaPostListPageController>.weakObjects()
  private let lists = NSHashTable<TiebaThreadLikeSubmitter>.weakObjects()
  private var accountUid = TiebaSession.activeUid
  /// 换一次账号加一：换走又换回来，uid 虽然相同，之前在途的请求也不再算数。
  private var accountEpoch = 0
  private var sessionObservation: TiebaPreferenceObservation?

  private init() {
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.accountMayHaveChanged() }
    }
    sessionObservation = TiebaPreferenceObservation(observer: token)
  }

  /// 在途的几条没有结果了，去掉；已经确认过的留着，换回来时还能补正旧缓存。
  private func accountMayHaveChanged() {
    guard accountUid != TiebaSession.activeUid else { return }
    accountUid = TiebaSession.activeUid
    accountEpoch += 1
    for key in requests.keys { records[key] = nil }
    requests = [:]
  }

  /// 页面打开时登记一次，之后它这个帖子的变动都会送到 showLedgerValue。
  func register(_ page: TiebaPostListPageController) {
    pages.add(page)
  }

  /// 帖子列表登记一次，之后任何一处改了整帖的赞都会送到 onLikeChange。
  func register(_ list: TiebaThreadLikeSubmitter) {
    lists.add(list)
  }

  func advance() -> Int {
    revision += 1
    return revision
  }

  func isSubmitting(_ key: Key) -> Bool {
    requests[key] != nil
  }

  /// 以本机为准时该显示的状态。mark = 发出页面请求那一刻的 revision；nil = 以服务端为准。
  func value(for key: Key, since mark: Int) -> Bool? {
    guard let record = records[key], !record.isGuess,
          isSubmitting(key) || record.changedAt > mark
    else { return nil }
    return record.shown
  }

  /// 本次运行里点过的这一条，反推来的也算：给接口不说自己赞没赞过的列表用。
  func known(_ key: Key) -> (shown: Bool, confirmed: Bool)? {
    records[key].map { ($0.shown, $0.confirmed) }
  }

  /// 用户点了一下，把状态翻成 `shown`：先改显示，再提交。
  /// `knowsPrior` = 点之前显示的状态是服务端给的。搜索、用户主页的接口不说自己赞没赞过，一律
  /// 按没赞显示，不能当真：有结果之前只通知同类的列表，没提交成功也只退回它们。
  /// `alreadyDone` 在服务端说「已经点过赞」时回调。
  /// `finish` 只在最后一次点击有了结果时回调一次；途中换了账号，或者失败的那次已经被后一次
  /// 点击取代，都不回调。
  func set(
    _ shown: Bool,
    for key: Key,
    knowsPrior: Bool = true,
    send: @escaping @MainActor (Bool) async throws -> Void,
    alreadyDone: (@MainActor () -> Void)? = nil,
    finish: @escaping @MainActor (_ confirmed: Bool, _ failure: (any Error)?) -> Void
  ) {
    let isRunning = isSubmitting(key)
    let version = advance()
    var record = Record(
      shown: shown, confirmed: !shown, isGuess: !knowsPrior, changedAt: version)
    // 没有请求在途时，服务端给的翻转前状态就是最新的；否则沿用账本里的那个。反推来的也要沿用：
    // 连点两下，第二下之前显示的是第一下改的，拿它当原状，两次都失败会停在已赞。
    if let previous = records[key], !knowsPrior || (isRunning && !previous.isGuess) {
      record.confirmed = previous.confirmed
      record.isGuess = previous.isGuess
    }
    records[key] = record
    requests[key] = Request(version: version, send: send, alreadyDone: alreadyDone, finish: finish)
    notify(key, value: shown, isGuess: record.isGuess)
    guard !isRunning else { return }
    let epoch = accountEpoch
    Task { await submit(key, epoch: epoch) }
  }

  /// 提交整帖的赞。服务端只认首楼 id：`knownFirstPostId` 不可信就现查一次，查不到算失败，
  /// 不能拿帖子 id 或别的楼层顶替。
  func sendThreadLike(_ wanted: Bool, for key: Key, knownFirstPostId: String) async throws {
    let epoch = accountEpoch
    guard let postId = await TiebaThreadActionAPI.resolveThreadFirstPostId(
      threadId: key.threadId, known: knownFirstPostId)
    else { throw NoFirstPostError() }
    // 查首楼期间又点了一次，已经不要这个状态了：不发，由 submit 按最后一次点击决定。
    // 换过账号也不发：换回来之后账本里的这一条是新点的，它有自己的请求。
    guard epoch == accountEpoch, records[key]?.shown == wanted else { throw CancellationError() }
    try await TiebaThreadActionAPI.setAgree(
      threadId: key.threadId, postId: postId, agree: wanted, uid: key.uid)
  }

  private struct NoFirstPostError: Error {}

  /// 点赞没成的提示。超时、连接中断时服务端可能已经收到，不能说死是失败。
  static func likeFailureText(_ error: any Error) -> String {
    TiebaThreadActionAPI.isOutcomeUnknown(error)
      ? "网络中断，点赞结果未确认，刷新后可查看"
      : "点赞失败，请稍后重试"
  }

  private func submit(_ key: Key, epoch: Int) async {
    while epoch == accountEpoch, let request = requests[key], let wanted = records[key]?.shown {
      var failure: (any Error)?
      var isAlreadyDone = false
      do {
        try await request.send(wanted)
      } catch {
        // 服务端说「已经点过赞」：要的状态早就达成了，算成功。
        isAlreadyDone = wanted && key.item != .collect
          && TiebaThreadActionAPI.isAlreadyAgreed(error)
        failure = isAlreadyDone ? nil : error
      }
      // 途中换过账号（见 accountMayHaveChanged）：账本里要是还有这一条，也是换回来之后新点的。
      guard epoch == accountEpoch else { return }
      guard TiebaSession.activeUid == key.uid, var record = records[key],
            let latest = requests[key]
      else {
        records[key] = nil
        requests[key] = nil
        return
      }
      if failure == nil {
        record.confirmed = wanted
        record.isGuess = false
        record.changedAt = advance()
        records[key] = record
      }
      if isAlreadyDone {
        request.alreadyDone?()
        if key.item == .threadLike {
          for list in lists.allObjects { list.onAlreadyLiked?(key.threadId) }
        }
      }
      let isSuperseded = latest.version != request.version
      // 等结果时又点过：和服务端对不上就补发。原来赞没赞过不清楚，或者上一次可能已经生效时，
      // 也要再发一遍才算数。
      if isSuperseded,
         record.isGuess || record.shown != record.confirmed
           || failure.map(TiebaThreadActionAPI.isOutcomeUnknown) == true
      {
        continue
      }
      requests[key] = nil
      // 点亮又取消，取消没成功：屏上本来就是没赞的样子，不用报失败。
      let isBackToStart = record.isGuess && record.shown == record.confirmed
      record.shown = record.confirmed
      if record.isGuess {
        records[key] = nil
        for list in lists.allObjects where !list.knowsLikes { list.onLikeUnknown?(key.threadId) }
      } else {
        records[key] = record
        notify(key, value: record.shown, isGuess: false)
      }
      if failure == nil || !(isSuperseded || isBackToStart) {
        latest.finish(record.confirmed, failure)
      }
      return
    }
  }

  /// 反推来的状态只告诉同样不知道的列表：别处显示的是服务端给的，不能被它改掉。
  private func notify(_ key: Key, value: Bool, isGuess: Bool) {
    if !isGuess {
      for page in pages.allObjects
      where page.accountUid == key.uid && page.ledgerThreadId == key.threadId {
        page.showLedgerValue(value, for: key.item)
      }
    }
    guard key.item == .threadLike, key.uid == TiebaSession.activeUid else { return }
    for list in lists.allObjects where !isGuess || !list.knowsLikes {
      list.onLikeChange?(key.threadId, value)
    }
  }
}
