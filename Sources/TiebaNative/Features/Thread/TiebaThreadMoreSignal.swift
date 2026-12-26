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

extension TiebaInteractionAccount {
  @MainActor static var current: Self { TiebaThreadLedger.shared.account }
  @MainActor var isCurrent: Bool { matches(Self.current, activeUid: TiebaSession.activeUid) }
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

  private typealias Record = TiebaInteractionRecord
  private var saved: TiebaConfirmedInteractions?
  private static let savedKeyPrefix = "@tiebalite:thread_actions_v1_"
  private var savedKey: String { Self.savedKeyPrefix + account.uid }

  private func cachedKey(_ key: Key) -> String? {
    guard !key.uid.isEmpty, key.uid == account.uid, !key.threadId.isEmpty else { return nil }
    switch key.item {
    case .threadLike: return "like:" + key.threadId
    case .collect: return "store:" + key.threadId
    case .postLike: return nil
    }
  }

  private func loadSaved() {
    guard saved == nil else { return }
    if let text = TiebaKvStore.shared.get(key: savedKey) {
      saved = try? JSONDecoder().decode(TiebaConfirmedInteractions.self, from: Data(text.utf8))
    }
    if saved == nil { saved = TiebaConfirmedInteractions() }
  }

  private func saveConfirmed(_ value: Bool, for key: Key) {
    guard let name = cachedKey(key) else { return }
    loadSaved()
    saved?.save(value, for: name, now: TiebaPageCache.nowMilliseconds())
    // 小型、有上限的确认记录在主线程按确认顺序写完。快照异步落地不会覆盖它。
    if let saved, let data = try? JSONEncoder().encode(saved) {
      try? TiebaKvStore.shared.set(key: savedKey, value: String(decoding: data, as: UTF8.self))
    }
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
  private(set) var revision = 1  // 0 专供离线快照
  private var records: [Key: Record] = [:]
  private var requests: [Key: Request] = [:]
  private struct FavoriteWaiter {
    let wanted: Bool
    let mark: Int
    let continuation: CheckedContinuation<Void, any Error>
  }
  private var favoriteWaiters: [Key: [FavoriteWaiter]] = [:]
  private let pages = NSHashTable<TiebaPostListPageController>.weakObjects()
  private let lists = NSHashTable<TiebaThreadLikeSubmitter>.weakObjects()
  private(set) var account = TiebaInteractionAccount(uid: TiebaSession.activeUid)
  private var accountEpoch: Int { account.epoch }
  private var sessionObservation: TiebaPreferenceObservation?
  /// 上次会话变动时还在本机的账号。之后少了哪个，就把它名下的确认记录删掉。
  private var knownOwners: Set<String> = []

  private init() {
    let token = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.accountMayHaveChanged() }
    }
    sessionObservation = TiebaPreferenceObservation(observer: token)
    knownOwners = Self.currentOwners()
  }

  private static func currentOwners() -> Set<String> {
    var owners = Set(TiebaSession.accounts().map(\.uid))
    owners.insert(TiebaSession.activeUid)
    return owners
  }

  /// 换回同一个账号也只能恢复确认记录，不能接着旧请求写。
  private func accountMayHaveChanged() {
    forgetRemovedAccounts()
    guard account.update(uid: TiebaSession.activeUid) else { return }
    clearState()
  }

  /// 账号从本机移除后，它赞过、收藏过哪些帖子的确认记录不该再留着。
  /// 只删这一次变动里消失的账号，不扫全表；没删掉的留到下次变动再试。
  private func forgetRemovedAccounts() {
    let owners = Self.currentOwners()
    var retry: Set<String> = []
    for uid in knownOwners.subtracting(owners) where !uid.isEmpty {
      do {
        try TiebaKvStore.shared.remove(key: Self.savedKeyPrefix + uid)
      } catch {
        retry.insert(uid)
      }
    }
    knownOwners = owners.union(retry)
  }

  /// 全清可能没有会话通知，即使随后仍是同一 UID 也要强制换代。
  func resetAfterDataClear() {
    account.reset(uid: TiebaSession.activeUid)
    clearState()
  }

  private func clearState() {
    for pending in favoriteWaiters.values {
      for waiter in pending { waiter.continuation.resume(throwing: TiebaAccountChangedError()) }
    }
    favoriteWaiters = [:]
    saved = nil
    records = [:]
    requests = [:]
    TiebaSearchAPI.clearThreadPageCache()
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
  func value(for key: Key, since mark: Int, fetchedAt: Int64? = nil) -> Bool? {
    // 有读取时间的首屏快照只比较持久化确认时间，不能让更早的内存记录覆盖新快照。
    let start = mark == 0 && fetchedAt != nil ? revision : mark
    if let record = records[key], !record.isGuess,
       record.overrides(start, running: isSubmitting(key)) {
      return record.shown
    }
    guard (mark == 0 || fetchedAt != nil), let name = cachedKey(key) else { return nil }
    loadSaved()
    return saved?.value(name, fetchedAt: fetchedAt ?? 0, now: TiebaPageCache.nowMilliseconds())
  }

  /// 新详情能纠正断线回滚或其他设备上的变化。旧缓存和在途期间的读取不参与。
  func observeLike(_ value: Bool, for key: Key, since mark: Int, fetchedAt: Int64) {
    guard key.uid == account.uid, key.uid == TiebaSession.activeUid, let record = records[key],
          record.uncertain || record.confirmed != value,
          record.canRefresh(since: mark, fetchedAt: fetchedAt, running: isSubmitting(key))
    else { return }
    confirmedElsewhere(value, for: key, since: mark)
  }

  /// 在途键必须保留，已经收尾的按最近一次操作排序。留出余量，避免每次操作都排序。
  private func trimRecords() {
    guard records.count > 512 + requests.count else { return }
    let settled = records.filter { requests[$0.key] == nil }
    for entry in settled.sorted(by: { $0.value.changedAt > $1.value.changedAt }).dropFirst(480) {
      records[entry.key] = nil
    }
  }

  /// 搜索不返回自己的赞态。读写重叠时取点击当时的基数，避免对已含这次赞的 11 再加一。
  func overlappingLike(_ key: Key, since mark: Int) -> TiebaInteractionRecord? {
    guard let record = records[key], record.overlapsCount(since: mark, running: isSubmitting(key))
    else { return nil }
    return record
  }

  /// 收藏页的取消和撤销也进入详情星标的同一队列。连点替换 finish 时不能遗失等待者。
  func setFromFavorites(
    _ wanted: Bool, threadId: String, firstPostId: String, owner: TiebaInteractionAccount
  ) async throws {
    guard owner.isCurrent, !owner.uid.isEmpty else { throw TiebaAccountChangedError() }
    let key = Key(uid: owner.uid, threadId: threadId, item: .collect)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      favoriteWaiters[key, default: []].append(FavoriteWaiter(wanted: wanted, mark: revision, continuation: continuation))
      set(
        wanted, for: key,
        send: { store in
          if store {
            try await TiebaThreadActionAPI.setStore(
              threadId: threadId, firstPostId: firstPostId, store: true, owner: owner)
          } else {
            try await TiebaProfileAPI.removeFavorite(tid: threadId, owner: owner)
          }
        },
        finish: { _, _ in }
      )
    }
  }

  private func settleFavorites(_ key: Key, confirmed: Bool?, failure: (any Error)?) {
    guard let pending = favoriteWaiters.removeValue(forKey: key) else { return }
    for waiter in pending {
      if confirmed == waiter.wanted, records[key]?.reached(waiter.wanted, since: waiter.mark) == true {
        waiter.continuation.resume()
      } else if let failure {
        waiter.continuation.resume(throwing: failure)
      } else {
        waiter.continuation.resume(throwing: CancellationError())
      }
    }
  }

  /// 首楼点踩也会改变整帖赞。只接收本轮已确认的写操作。
  func confirmedElsewhere(_ value: Bool, for key: Key, since mark: Int) {
    guard key.uid == account.uid, !isSubmitting(key),
          (records[key]?.changedAt ?? 0) <= mark else { return }
    let version = advance()
    records[key] = Record(confirmed: value, version: version)
    records[key]?.settledAt = TiebaPageCache.nowMilliseconds()
    saveConfirmed(value, for: key)
    notify(key, value: value, isGuess: false)
    trimRecords()
  }

  /// 搜索和主页没有本人赞态，优先读本次操作，其次用同账号近期确认记录。
  func known(_ key: Key) -> (shown: Bool, confirmed: Bool)? {
    if let record = records[key] {
      if record.uncertain && !isSubmitting(key) { return nil }
      return (record.shown, record.confirmed)
    }
    guard let value = value(for: key, since: 0) else { return nil }
    return (value, value)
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
    total: Double? = nil,
    send: @escaping @MainActor (Bool) async throws -> Void,
    alreadyDone: (@MainActor () -> Void)? = nil,
    finish: @escaping @MainActor (_ confirmed: Bool, _ failure: (any Error)?) -> Void
  ) {
    guard key.uid == account.uid, key.uid == TiebaSession.activeUid else {
      settleFavorites(key, confirmed: nil, failure: TiebaAccountChangedError())
      return
    }
    let isRunning = isSubmitting(key)
    let version = advance()
    // 搜索只有总数。若上一份确认来自上次运行，失败时也要回到那一档。
    var prior = records[key]
    if prior == nil, !knowsPrior, let savedValue = value(for: key, since: 0) {
      prior = Record(confirmed: savedValue, version: 0)
    }
    let record = Record(
      shown: shown, knowsPrior: knowsPrior, total: total, version: version,
      previous: prior, running: isRunning)
    if prior?.isGuess == true && knowsPrior && !shown && key.item == .threadLike {
      // 搜索先猜未赞，详情实际已赞而点了取消。原总数已含本人，不能退回空心原数。
      for list in lists.allObjects { list.onAlreadyLiked?(key.threadId) }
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
      threadId: key.threadId, postId: postId, agree: wanted, owner: account)
  }

  private struct NoFirstPostError: Error {}

  /// 点赞没成的提示。超时、连接中断时服务端可能已经收到，不能说死是失败。
  static func likeFailureText(_ error: any Error) -> String {
    TiebaThreadActionAPI.isOutcomeUnknown(error)
      ? "网络中断，点赞结果未确认，刷新后可查看"
      : "点赞失败，请稍后重试"
  }

  private func abandon(_ key: Key) {
    records[key] = nil
    requests[key] = nil
    settleFavorites(key, confirmed: nil, failure: TiebaAccountChangedError())
  }

  private func submit(_ key: Key, epoch: Int) async {
    while epoch == accountEpoch,
          let request = requests[key], let wanted = records[key]?.shown {
      guard key.uid == TiebaSession.activeUid else {
        abandon(key)
        return
      }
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
        abandon(key)
        return
      }
      let correctGuess = isAlreadyDone && record.isGuess && !record.uncertain
      if let failure {
        record.failed(unknown: TiebaThreadActionAPI.isOutcomeUnknown(failure), version: advance())
      } else {
        record.confirm(wanted, already: isAlreadyDone, version: advance())
        saveConfirmed(wanted, for: key)
      }
      records[key] = record
      if isAlreadyDone {
        if wanted == record.shown { latest.alreadyDone?() }
        if correctGuess && key.item == .threadLike {
          for list in lists.allObjects { list.onAlreadyLiked?(key.threadId) }
        }
      }
      let isSuperseded = latest.version != request.version
      if record.needsSend(superseded: isSuperseded) { continue }
      requests[key] = nil
      // 上一次断线后最后一次被拒也不能断言服务端状态已知。
      if record.uncertain { failure = TiebaForumAPIError.invalidResponse }
      record.shown = record.confirmed
      record.settledAt = TiebaPageCache.nowMilliseconds()
      if record.isGuess {
        records[key] = nil
        for list in lists.allObjects where !list.knowsLikes { list.onLikeUnknown?(key.threadId) }
      } else {
        records[key] = record
        notify(key, value: record.shown, isGuess: false)
      }
      settleFavorites(key, confirmed: record.confirmed, failure: failure)
      if failure == nil || !isSuperseded { latest.finish(record.confirmed, failure) }
      trimRecords()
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
