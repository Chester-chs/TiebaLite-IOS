// TiebaLite — 行页发布驱动（TiebaRowPageDriver）
//
// 通用列表页共用的「造行 → 后台整页测量 → 回主线程换页」流程：publish 在主线程
// 取强类型行，Task.detached 跑 TiebaKindRowPages.measureTypedFeed / measureTypedRows，
// 回主后确认页键、序号、宽度都还是这一次的，才装入共享的页（install）并 setPage——
// 旧测量后到不得覆盖新页（唯一竞态修复点）。
//
// 行的身份 = **内容指纹**（TiebaRowDiff）：判"纯追加"从"逐行 NSDictionary 递归深比较"
// 换成整数比较（旧行身份由各强类型通道自己缓存，不重算）；变了的时候把**内容身份**
// （TiebaRowDiff.Entry.identity）交给列表（setPage(pageKey:identities:)）：
// （原 vendored 上游 tiebaMergeListsStableWithUpdates 已随 Core/TiebaMergeLists.swift 在
//  2026-12 死代码清理中删除——增删由 diffable 自己算，不再需要该合并函数。）
// 列表比对前后两版内容身份，只重配变了的行，因此同页重推不再需要"可见行全量重配"。

import Foundation

@MainActor
public final class TiebaRowPageDriver {
  private let list: TiebaKindListContentView
  private let keyPrefix: String
  private var pageSeq = 0
  private var lastWidth: CGFloat = 0
  /// 上次的强类型造行闭包：宽度变化（旋转/分屏）时用它以同页键重推。
  /// 调用方必须传 `[weak self]` 闭包，否则 page → driver → 闭包 → page 成环。
  private var lastMakeTypedInputs: (() -> [TiebaTypedFeedRowInput])?
  private var lastMakeTypedKindRows: (() -> [TiebaTypedKindRow])?
  private var lastTypedIdentities: [TiebaRowDiff.Entry.Identity] = []
  /// 上次发布带的"落地钩子"（搜索页的 reveal 用它）。与发布路径同生命周期：
  /// 宽度未就位而被推迟的那次发布，补发落地时也要补跑它 —— 否则首屏会停在隐藏状态。
  private var lastOnLanded: (@MainActor () -> Void)?
  /// 有一次整页更换还没分到页键。强类型通道的内容身份在后台算，这期间来一次原地更新
  /// （换主题、点赞）会顶掉它，换页这件事要由后来的那次接着做完。
  private var owesNewPage = false
  /// 上一次「宿主自建模型」发布的重推入口：宽度变化 / 缺页自愈时用它以同页键重推。
  /// 两条发布路径互斥 —— 同一屏只走一条发布路径，谁发布谁就把另一条清空。
  private var replayPrepared: (@MainActor () -> Void)?

  /// 发布序号（单调递增）。**回主守卫必须同时比它**：纯追加（loadMore）与 fresh:false
  /// （乐观点赞）都不换页键，只比 pageKey 时两次在途测量的完成闭包会互相覆盖 ——
  /// 晚到的旧快照把新状态拨回去（N9：刚加载出的行消失 / 红心被翻回去）。
  private var publishSeq = 0
  /// 已落地的最大序号：只有更新的发布才允许覆盖状态。
  private var landedSeq = 0

  #if DEBUG
  /// 复用统计是否已打印（每实例一次；见 TiebaRowLayoutReuseStats）。
  private var didLogReuseStats = false
  #endif

  // [收敛] 原 `lastRowDiff: TiebaRowDiff.Change?` 已删除（2026-10-05）：每次 publish 在主线程白算整页差量却无消费方；
  // 增量更新现由列表承担（setPage 比对内容身份 + diffable 算增删）。`TiebaRowDiff.make` / `tailAppend` 作库 API 保留（有 selfCheck 覆盖，插入/删除动画需要 previousIndex 时可直接调用）。

  /// 当前页键（fresh 发布时 = "\(keyPrefix)-\(pageSeq)"；未发布 = ""）。
  public private(set) var pageKey = ""

  /// 上次发布用的量化宽度。宿主拿它记"上一份模型是按多宽测的"（宽度变化即全量重造）。
  public var publishedWidth: CGFloat { lastWidth }

  /// 进程内实例域：页键命名空间原先只由宿主的 keyPrefix 决定，而多个宿主用的是
  /// **常量前缀**（forum-search / history / …）—— 两个存活实例（吧 A 搜索 → 点帖 →
  /// 帖内跳吧 B → 吧 B 搜索）pageSeq 追平即同键：后发布者覆写共享页记录与度量页索引，
  /// 两屏还会互相 pin/unpin（一屏 pop 摘掉另一屏在显页的 pin → 整页 LRU 挤掉在显页 =
  /// "点进帖子退回来只剩那张卡、上下全白"的静默留白重演）。
  /// 在 driver 里追加实例域：**一处修复覆盖全部调用方**，宿主给的 keyPrefix 语义不变。
  /// 用自增序号而不是对象地址：地址会被复用，进程级页记录里可能留着上一实例的同键条目。
  private static let instanceDomain = TiebaMutex<Int>(0)

  public init(list: TiebaKindListContentView, keyPrefix: String) {
    self.list = list
    self.keyPrefix = keyPrefix + "-" + String(Self.instanceDomain.withLock { domain in
      domain += 1
      return domain
    })
    // 缺页自愈：列表发现**行内容确实没有测**（全局度量失效 / 换了宽度还没测完 /
    // 页面发布晚到）时回调这里重推（列表侧已按 0.5s 自适应节流）。
    // [精简] 触发面已收窄：页记录不再靠共享存储（列表自持 currentPage），行内容是
    // 内容键 + 跨页复用，所以"被别的屏挤掉就静默留白"那条链不再成立；留下的都是
    // 内容真不在的情况 —— 那类只有重推能救，且重推现在是内容全命中的廉价操作。
    list.onPageDataMissing = { [weak self] in
      self?.republishCurrentPage()
    }
  }

  #if DEBUG
  /// 第一个拿到非空复用统计的成功落地打印一次（每实例一次；统计随即清零）。
  ///
  /// 首次落地时列表还没跑过一轮布局，统计是空的——所以这里不满足就先不打印、
  /// 留给下一次落地（通常是翻页后），保证打出来的表一定含"首屏整表重建"记录。
  /// 只读：不参与任何发布/落地决策。
  private func logReuseStatsIfNeeded() {
    guard !didLogReuseStats else { return }
    guard let summary = TiebaRowLayoutReuseStats.takeSummary() else { return }
    didLogReuseStats = true
    print("[TiebaRowLayoutReuse] \(summary)")
  }
  #endif

  /// 用同一页键重推当前页：数据仍在宿主手里（上次发布登记的造行闭包读的就是宿主数据源），
  /// 代价只有一次后台整页测量。
  ///
  /// [精简] 删掉本类里的第二道 TiebaAdaptiveThrottle（机制本身没删，见列表侧
  /// TiebaKindListContentView.pageMissingThrottle）：本方法的唯一调用方是列表的
  /// onPageDataMissing，而列表侧 notifyPageDataMissing 已经用**同一个类、同样的输入**
  /// （now / isOffScreen）做过 0.5s 起步的自适应节流 —— 同一条路上串两个同参数节流器，
  /// 只会把间隔变成两者之积，防不住任何它单独防不住的场景。
  /// 而且重推现在**很便宜**：行级度量缓存键 = 内容身份，重推是"内容全命中 + 重建页索引"，
  /// 不再是整页 TextKit 重测 —— 这正是这道重复保险可以撤掉的直接原因。
  public func republishCurrentPage() {
    if let replay = replayPrepared {
      replay()
      return
    }
    if !pageKey.isEmpty, let makeTyped = lastMakeTypedInputs {
      publishTypedFeed(fresh: false, onLanded: lastOnLanded, makeInputs: makeTyped)
      return
    }
    if !pageKey.isEmpty, let makeTypedRows = lastMakeTypedKindRows {
      publishTypedRows(fresh: false, onLanded: lastOnLanded, makeRows: makeTypedRows)
      return
    }
  }

  /// 宿主 viewDidLayoutSubviews 调用。宽度量化后与上次不同才重推（同页键）：
  /// 首次拿到宽度时把 publish 早期暂存的请求补发。
  public func updateWidth(_ width: CGFloat) {
    let quantized = TiebaLayout.quantize(width)
    guard quantized != lastWidth else { return }
    lastWidth = quantized
    guard !pageKey.isEmpty else { return }
    if let replay = replayPrepared {
      replay()
      return
    }
    if let makeTyped = lastMakeTypedInputs {
      publishTypedFeed(fresh: false, onLanded: lastOnLanded, makeInputs: makeTyped)
      return
    }
    if let makeTypedRows = lastMakeTypedKindRows {
      publishTypedRows(fresh: false, onLanded: lastOnLanded, makeRows: makeTypedRows)
      return
    }
  }

  /// 「宿主自建模型」的发布：帖子页 / 楼中楼的行模型带页级上下文（工具栏、偏好、色板、
  /// 主贴标题、Hero 配对），**字典还原不出等价模型**，所以造模型与整页测量留在宿主。
  /// 驱动仍然独占四件事：页键（含 fresh 换键）、宽度闸门、发布序号、回主双守卫。
  ///
  /// 与强类型 feed / simple 通道的分工：那条路由驱动自己调
  /// `TiebaKindRowPages.measureTypedFeed` / `measureTypedRows` 测量；
  /// 这条路宿主自己测（`TiebaPostRowMetrics.prepare`），驱动只保证"哪一次的结果算数"。
  ///
  /// - Parameter appendOnly: 本次是否「旧行逐行未变、只是尾部追加」。fresh 且**非**追加才换
  ///   页键 —— 换键 = 整页 reload，而"滚到底加载下一页"正好发生在这个时刻。
  /// - Parameter prepare: 后台执行（驱动已放到 detached），参数是**本次页键与量化宽度**
  ///   （模型构造要用它们，所以由驱动传进来，宿主不要自己再算）。宿主在这里造模型 + 测量，
  ///   把结果**返回**出来；**不要**在这里碰列表/UIKit，也不要写任何共享状态 ——
  ///   换宽度重推会让同一个闭包同时跑两份。
  /// - Parameter land: 守卫（页键 + 序号 + 宽度）通过后回主调用，参数是本次页键与这一次
  ///   测量自己的结果。宿主在这里 `setPage` / reveal / 滚动恢复 —— 不需要自己再比 pageKey。
  /// - Parameter replay: 换宽度 / 缺页自愈时的重推动作；不传就把这次的闭包原样再跑一遍。
  ///   发布后还会改数据的宿主（楼层点赞）要自己传，否则重推会把改动前的内容放回来。
  public func publishPrepared<Prepared: Sendable>(
    fresh: Bool,
    appendOnly: Bool,
    prepare: @escaping @Sendable (_ pageKey: String, _ width: CGFloat) -> Prepared,
    land: @escaping @MainActor (_ pageKey: String, _ prepared: Prepared) -> Void,
    replay: (@MainActor () -> Void)? = nil
  ) {
    publishSeq += 1
    let seq = publishSeq
    if fresh, !appendOnly {
      pageSeq += 1
      pageKey = "\(keyPrefix)-\(pageSeq)"
    }
    guard !pageKey.isEmpty else { return }
    // 两条发布路径互斥：谁发布谁就把另一条的重推闭包清掉，避免宽度变化时回放到旧路径。
    lastMakeTypedInputs = nil
    lastMakeTypedKindRows = nil
    lastOnLanded = nil
    armReplay(replay, prepare: prepare, land: land)
    // 宽度未就位：直接返回，由 updateWidth 用 replayPrepared 以同页键补发（与强类型 feed 通道同款）。
    guard lastWidth > 0 else { return }
    runPrepared(seq: seq, key: pageKey, prepare: prepare, land: land)
  }

  /// 同页增量入口：**页键不变**，只把这一次的后台测量/落地交给驱动。首屏"先发一截、
  /// 其余后台补齐"这一类**同页尾部追加**用它。
  ///
  /// 与 `publishPrepared(fresh:appendOnly:)` 的区别只有一件事：不做 fresh / appendOnly
  /// 判定、绝不换页键（那条路要为主线程 O(行数) 的追加判据负责，这条路的追加语义由
  /// 宿主的调用时机直接表达）。页键、宽度闸门、发布序号、回主双守卫四件事仍归驱动。
  ///
  /// 重推入口照常登记：宽度变化 / 缺页自愈时仍以**同页键**重推。宿主的闭包约定
  /// 与 `publishPrepared` 相同（按当前数据源造整页、落地幂等），因此重推不会把行数改少。
  public func appendPrepared<Prepared: Sendable>(
    prepare: @escaping @Sendable (_ pageKey: String, _ width: CGFloat) -> Prepared,
    land: @escaping @MainActor (_ pageKey: String, _ prepared: Prepared) -> Void,
    replay: (@MainActor () -> Void)? = nil
  ) {
    guard !pageKey.isEmpty else { return }
    publishSeq += 1
    let seq = publishSeq
    // 两条发布路径互斥：同页增量也占住"最近一次发布"，避免宽度变化时回放到旧路径。
    lastMakeTypedInputs = nil
    lastMakeTypedKindRows = nil
    lastOnLanded = nil
    armReplay(replay, prepare: prepare, land: land)
    guard lastWidth > 0 else { return }
    runPrepared(seq: seq, key: pageKey, prepare: prepare, land: land)
  }

  /// 登记重推入口：宿主给了就用宿主的，没给就把这次的两个闭包原样再跑一遍。
  private func armReplay<Prepared: Sendable>(
    _ replay: (@MainActor () -> Void)?,
    prepare: @escaping @Sendable (String, CGFloat) -> Prepared,
    land: @escaping @MainActor (String, Prepared) -> Void
  ) {
    if let replay {
      replayPrepared = replay
    } else {
      replayPrepared = { [weak self] in
        self?.publishPrepared(fresh: false, appendOnly: true, prepare: prepare, land: land)
      }
    }
  }

  private func runPrepared<Prepared: Sendable>(
    seq: Int,
    key: String,
    prepare: @escaping @Sendable (String, CGFloat) -> Prepared,
    land: @escaping @MainActor (String, Prepared) -> Void
  ) {
    let offscreen = list.isOffScreen
    // 宽度在进 Task 前取好：Task 里 self 是 weak，读属性要解包。
    let width = lastWidth
    Task { @MainActor [weak self] in
      let prepared = await Task.detached(priority: offscreen ? .utility : .userInitiated) {
        prepare(key, width)
      }.value
      // 与强类型发布通道同一套双守卫：晚到的旧页测量不得覆盖新页。
      guard let self, self.pageKey == key, seq > self.landedSeq else { return }
      // 测量期间宽度变了，updateWidth 已按新宽度重推；按旧宽度算出的行高不能上屏。
      guard self.lastWidth == width else { return }
      self.landedSeq = seq
      #if DEBUG
      self.logReuseStatsIfNeeded()
      #endif
      land(key, prepared)
    }
  }

  /// 强类型两条通道共用的开场：排号、记下换页意图，返回这一次要用的落地钩子。
  ///
  /// 上一次还没落地就被顶掉时，它的钩子（比如「首屏好了，露出列表」）不会再执行。这次没带
  /// 钩子就接手它的，否则列表会一直藏着。
  private func beginTypedPublish(
    fresh: Bool, onLanded: (@MainActor () -> Void)?
  ) -> (@MainActor () -> Void)? {
    let previousUnlanded = landedSeq < publishSeq
    publishSeq += 1
    if fresh { owesNewPage = true }
    let landing = onLanded ?? (previousUnlanded ? lastOnLanded : nil)
    lastOnLanded = landing
    return landing
  }

  /// 欠着的整页更换在这里分页键；旧行逐行没变、只是尾部追加时沿用原来的键。
  private func assignTypedPageKey(
    from previous: [TiebaRowDiff.Entry.Identity], to identities: [TiebaRowDiff.Entry.Identity]
  ) {
    guard owesNewPage else { return }
    owesNewPage = false
    if !previous.isEmpty, TiebaTypedFeedRowInput.isPrefix(left: previous, right: identities) { return }
    pageSeq += 1
    pageKey = "\(keyPrefix)-\(pageSeq)"
  }

  /// 纯强类型信息流发布通道：零 [String: Any]、零 @unchecked Sendable 包装、零字典递归哈希。
  public func publishTypedFeed(
    fresh: Bool,
    onLanded: (@MainActor () -> Void)? = nil,
    makeInputs: @escaping () -> [TiebaTypedFeedRowInput]
  ) {
    let onLanded = beginTypedPublish(fresh: fresh, onLanded: onLanded)
    let seq = publishSeq
    let inputs = makeInputs()
    lastMakeTypedInputs = makeInputs
    lastMakeTypedKindRows = nil
    replayPrepared = nil
    guard lastWidth > 0 else {
      let identities = TiebaTypedFeedRowInput.identities(for: inputs)
      assignTypedPageKey(from: lastTypedIdentities, to: identities)
      guard !pageKey.isEmpty else { return }
      lastTypedIdentities = identities
      return
    }
    let previous = lastTypedIdentities
    let offscreen = list.isOffScreen
    Task { @MainActor [weak self] in
      let identities = await Task.detached(priority: offscreen ? .utility : .userInitiated) {
        TiebaTypedFeedRowInput.identities(for: inputs)
      }.value
      guard let self, seq == self.publishSeq else { return }
      self.assignTypedPageKey(from: previous, to: identities)
      guard !self.pageKey.isEmpty else { return }
      let key = self.pageKey
      let width = self.lastWidth
      guard width > 0 else {
        self.lastTypedIdentities = identities
        return
      }
      let measured = await Task.detached(priority: offscreen ? .utility : .userInitiated) {
        TiebaKindRowPages.shared.measureTypedFeed(
          pageKey: key,
          inputs: inputs,
          containerWidth: width,
          identities: identities
        )
      }.value
      guard self.pageKey == key, seq > self.landedSeq else { return }
      // 测量期间宽度变了，updateWidth 已按新宽度重推，由那一次落地（与 runPrepared 同款）。
      guard self.lastWidth == width else { return }
      self.landedSeq = seq
      #if DEBUG
      self.logReuseStatsIfNeeded()
      #endif
      self.lastTypedIdentities = identities
      TiebaKindRowPages.shared.install(measured)
      self.list.setPage(pageKey: key, identities: identities)
      onLanded?()
    }
  }

  /// 纯强类型混合行族（.feed + .simple）发布通道：零 [String: Any]、零 @unchecked Sendable 装箱。
  public func publishTypedRows(
    fresh: Bool,
    onLanded: (@MainActor () -> Void)? = nil,
    makeRows: @escaping () -> [TiebaTypedKindRow]
  ) {
    let onLanded = beginTypedPublish(fresh: fresh, onLanded: onLanded)
    let seq = publishSeq
    let rows = makeRows()
    lastMakeTypedKindRows = makeRows
    lastMakeTypedInputs = nil
    replayPrepared = nil
    guard lastWidth > 0 else {
      let identities = TiebaTypedKindRow.identities(for: rows)
      assignTypedPageKey(from: lastTypedIdentities, to: identities)
      guard !pageKey.isEmpty else { return }
      lastTypedIdentities = identities
      return
    }
    let previous = lastTypedIdentities
    let offscreen = list.isOffScreen
    Task { @MainActor [weak self] in
      let identities = await Task.detached(priority: offscreen ? .utility : .userInitiated) {
        TiebaTypedKindRow.identities(for: rows)
      }.value
      guard let self, seq == self.publishSeq else { return }
      self.assignTypedPageKey(from: previous, to: identities)
      guard !self.pageKey.isEmpty else { return }
      let key = self.pageKey
      let width = self.lastWidth
      guard width > 0 else {
        self.lastTypedIdentities = identities
        return
      }
      let measured = await Task.detached(priority: offscreen ? .utility : .userInitiated) {
        TiebaKindRowPages.shared.measureTypedRows(
          pageKey: key,
          rows: rows,
          containerWidth: width,
          identities: identities
        )
      }.value
      guard self.pageKey == key, seq > self.landedSeq else { return }
      // 测量期间宽度变了，updateWidth 已按新宽度重推，由那一次落地（与 runPrepared 同款）。
      guard self.lastWidth == width else { return }
      self.landedSeq = seq
      #if DEBUG
      self.logReuseStatsIfNeeded()
      #endif
      self.lastTypedIdentities = identities
      TiebaKindRowPages.shared.install(measured)
      self.list.setPage(pageKey: key, identities: identities)
      onLanded?()
    }
  }
}
