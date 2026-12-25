// 进帖预热（issue #16 第 4 点「提升从列表进帖的速度」）。
//
// 列表滚动停稳后，把最可能被点开的那 1–2 条帖子的**第一页**提前拉进
// `TiebaPageCache`（TiebaThreadAPI.page 的正常请求路径自带落盘缓存），
// 用户点进去时首屏直接从缓存构造，网络等待被提前消化掉了。
//
// 四条纪律（perf.txt: 预热链路）：
//   · 只在滚动停稳 320ms 后发（滚动中发 = 抢带宽、和可见图片竞争）；
//   · 每轮最多 2 条、同一 tid 只预热一次（进程内 Set 记忆，上限 200 后清空）；
//   · 并发拉取、上限 2——串行预热时第二条要等第一条整个往返；但也不能全放，
//     否则和用户真正点开的进帖请求抢连接；
//   · 失败/取消静默且**不记入 warmed**：滑走的预热在下一轮滚动停稳后还能重来，
//     旧实现把取消的 id 也写进 warmed，用户回头看那帖时反而不预热了；
//   · 结果先写 `TiebaPageCache` 的 L1 内存（`TiebaThreadAPI.page` 的成功路径已
//     同步 storeMemory），落盘在后台，用户点进来时内存命中 <1ms。
//
// 并发：UI 事件驱动，调度状态固定在主 actor；真正发请求的 Task 内部 await 网络。

import Foundation

@MainActor
enum TiebaThreadWarmup {
  private static var warmed: Set<String> = []
  private static var inFlight: Set<String> = []
  private static var pending: [String] = []
  private static var debounce: Task<Void, Never>?

  private static let debounceNanoseconds: UInt64 = 320_000_000
  /// 每轮预热条数：Wi-Fi（不计流量、非低数据模式）放宽到 4，蜂窝 / 热点 / 低数据模式保持 2。
  private static var maxPerRound: Int { isUnmeteredNetwork ? 4 : 2 }
  /// 同时在途的预热请求上限（页缓存回源/用户进帖请求不在这里限）：Wi-Fi 3，其余 2。
  private static var maxConcurrent: Int { isUnmeteredNetwork ? 3 : 2 }
  private static let maxRemembered = 200

  /// 不计流量的网络（Wi-Fi / 有线，且没开低数据模式）：可以多预热几条。
  private static var isUnmeteredNetwork: Bool {
    let network = TiebaNetworkMonitor.shared.snapshot()
    guard network.isConnected, !network.isExpensive, !network.isConstrained else { return false }
    return network.interface == .wifi || network.interface == .wiredEthernet
  }

  /// 手指按下（还没松开）就开始拉这条帖子的第一页（cilicili 的「按下预载」）：
  /// 不等 320ms 防抖、不占每轮名额。缓存里已有就直接命中（preferCache），没有才发请求；
  /// 松手进帖时，帖子页的请求要么内存命中，要么与这次在途请求合并（TiebaHttpClient 合并键相同）。
  static func warmNow(_ id: String) {
    guard !id.isEmpty, !warmed.contains(id), !inFlight.contains(id) else { return }
    inFlight.insert(id)
    Task { @MainActor in
      let ok = await warmOne(id, preferCache: true)
      inFlight.remove(id)
      guard ok else { return }
      warmed.insert(id)
      if warmed.count > maxRemembered { warmed.removeAll() }
    }
  }

  /// 这个帖子的缓存被作废了：允许再预热一次，否则本次运行里它不会再被提前拉。
  static func forget(_ id: String) {
    warmed.remove(id)
  }

  /// 滚动停稳后调用：ids 按可见顺序（第一条最可能被点）。
  static func schedule(_ ids: [String]) {
    let wanted = ids.filter { !$0.isEmpty && !warmed.contains($0) && !inFlight.contains($0) }
    guard !wanted.isEmpty else { return }
    pending = Array(wanted.prefix(maxPerRound))
    debounce?.cancel()
    debounce = Task { @MainActor in
      try? await Task.sleep(nanoseconds: debounceNanoseconds)
      guard !Task.isCancelled else { return }
      let batch = pending
      pending = []
      let valid = batch.filter { !Task.isCancelled && !warmed.contains($0) && !inFlight.contains($0) }
      guard !valid.isEmpty else { return }
      for id in valid { inFlight.insert(id) }

      var succeeded: [String] = []
      await withTaskGroup(of: (id: String, ok: Bool).self) { group in
        var iterator = valid.makeIterator()
        var running = 0
        while running < maxConcurrent, let id = iterator.next() {
          group.addTask { (id, await warmOne(id)) }
          running += 1
        }
        while let result = await group.next() {
          if result.ok { succeeded.append(result.id) }
          // 取消后不再补充新任务；已发出的让 withTaskGroup 收尾（子任务继承取消）。
          if !Task.isCancelled, let id = iterator.next() {
            group.addTask { (id, await warmOne(id)) }
          }
        }
      }

      let cancelled = Task.isCancelled
      for id in valid { inFlight.remove(id) }
      // 取消/超时退出不能把 id 记成「已预热」：这个帖子用户可能马上会点开。
      guard !cancelled else { return }
      for id in succeeded { warmed.insert(id) }
      if warmed.count > maxRemembered { warmed.removeAll() }
    }
  }

  /// 单条预热：成功返回 true；失败/取消返回 false 且静默。
  private static func warmOne(_ id: String, preferCache: Bool = false) async -> Bool {
    guard !Task.isCancelled else { return false }
    let sort = defaultSort()
    do {
      let page = try await TiebaThreadAPI.page(
        threadId: id,
        page: TiebaThreadPaging.first(descending: sort == .desc),
        postId: nil,
        seeLz: false,
        sort: sort,
        // 滚动预热传 false = 真发一次网络（true 会命中缓存直接返回，等于不预热）；
        // 按下预载传 true：已有缓存就不必再拉，没有才走网络。
        // 成功路径会同步写 L1 内存、后台落盘（见 TiebaThreadAPI.page）。
        preferCache: preferCache
      )
      guard !Task.isCancelled else { return false }
      return page.thread != nil || page.posts.isEmpty == false
    } catch {
      return false
    }
  }

  /// 预热用的排序 = 用户设置的「帖子排序规则」（与进帖首屏一致才能命中同一缓存 scope）。
  private static func defaultSort() -> TiebaThreadSort {
    let raw = TiebaPreferences.string("defaultPostSort", allowed: ["2", "0", "1"], default: "2")
    return TiebaThreadSort(rawValue: Int(raw) ?? TiebaThreadSort.hot.rawValue) ?? .hot
  }
}
