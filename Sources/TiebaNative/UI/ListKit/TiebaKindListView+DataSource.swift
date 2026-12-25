// TiebaLite — TiebaKindListContentView 分片：数据源（页记录 / diff 应用 / 行模型 / 复用）
//
// 由 TiebaKindListView.swift 按职责拆分；成员逐字搬运，行为不变。

import os
import UIKit
import Nuke

extension TiebaKindListContentView {

  public func setPage(pageKey: String, identities: [TiebaRowDiff.Entry.Identity] = []) {
    defer {
      // 同页点赞等重推仍有原行，不能提前撤位移。
      if let collapse = pendingCollapse,
         pageKey != collapse.item.pageKey || !rowIdentities.contains(collapse.item.identity) {
        collectionView.layoutIfNeeded()
        clearCollapse()
      }
    }
    let previousItemCount = itemCount
    let previousIdentities = currentIdentities
    self.currentIdentities = identities
    let previousKey = self.pageKey
    let isSamePage = (previousKey == pageKey)
    self.pageKey = pageKey
    // 上一版有行没取到内容（空白格、系统字号刚变）：这次重推的身份可能一字不变，diffable 看不出
    // 要重画，得显式把在屏行重配一遍。
    let refillsRows = isSamePage && needsRowRefill
    needsRowRefill = false
    // [精简] 自持当前页记录：种类/顺序/行数不再取决于共享存储有没有被别的屏挤掉。
    // 共享存储里没有（发布晚到 / 已被整页 LRU 挤掉）时**同页保留已自持的那份** —— 否则
    // 一次同页重推（setPage 的常见调用形态）就会把自持的页记录又抹掉，等于没自持。
    if let record = TiebaKindRowPages.shared.page(pageKey: pageKey) {
      currentPage = record
    } else if previousKey != pageKey {
      currentPage = nil
    }
    if !isSamePage {
      // 在显页保活：换页即换绑，旧页立刻交还给 LRU。
      TiebaRowPagePins.shared.unpin(previousKey)
      syncPagePin()
      // 记住的行高是"上一页的行"的：换页必须清，否则新页的第 i 行会顶着旧页第 i 行的高度。
      rememberedHeights.removeAll(keepingCapacity: true)
    }
    reachEndGateDirty = true
    if !isSamePage {
      // 换页后可见区间即便与旧页数值相同（都 0…7）也必须重发，否则懒回填
      //（History/Subposts 依赖 visibleRangeChange）被去重吞掉。
      lastVisibleRange = nil
    }
    endRefreshing()
    // 行数取自页记录（[精简] 优先本列表自持的 currentPage）：度量被 LRU 淘汰时仍要画出
    // 等量占位行（行高走兜底），不能靠度量缓存的行数。
    let count = currentPage?.count ?? 0
    // 纯追加时保留旧帧高前缀：滚动到底加载下一页不再重查前 N 行。
    let canReuseFrameHeightPrefix =
      isSamePage
      && count > previousItemCount
      && identities.count == count
      && previousIdentities.count == previousItemCount
      && Array(identities.prefix(previousItemCount)) == previousIdentities
    // 传了内容身份就知道哪几行变了，只动那几行；没传（或长度对不上）按位置认行，整页重配。
    let useContentIdentity = identities.count == count && count > 0
    let newRows: [TiebaRowDiff.Entry.Identity]
    if useContentIdentity {
      let own = currentPage?.rowIdentities ?? []
      newRows = own.count == count ? own : identities
    } else {
      newRows = (0..<count).map { TiebaRowDiff.Entry.Identity(fingerprint: UInt64($0), ordinal: 0) }
    }
    let previousRows = rowIdentities
    rowIdentities = newRows
    let changedRows = isSamePage && useContentIdentity
      ? Self.changedRows(
        newRows, contents: identities, previousRows: previousRows, previousContents: previousIdentities)
      : []
    // 前面的行增减或变高变矮时，正在看的那一行要留在原处。纯追加动不到它，不用记。
    let anchor = isSamePage && !canReuseFrameHeightPrefix ? readingAnchor() : nil
    // [P0-5] 同页同行的内容重推（点赞回填 / 单行重发）：只有"变了"的行会重配，
    // 几何也只该重算那几行 —— 这是行级失效通道的真实调用点。三个约束：
    //   · 只认「逐位可对齐的内容身份」（identities 与上一版同行数），才能把"变了"定位到行号；
    //   · 变更行数设上限 maxPreciseInvalidationRows：主线程同步补测 N 行的代价一旦超过整表
    //     重建就不划算，且超过上限说明是批量内容更新，整表更稳；
    //   · 帧高缓存先在 setPage 里同步补测变更行、再入队失效：即使同 runloop 里被合并成
    //     整表强失效，缓存里也已是新高度，不会有一行顶着旧高度直到下次滚动才被修正。
    var preciseChangedRows: [IndexPath] = []
    if isSamePage, count == itemCount, useContentIdentity,
      previousIdentities.count == identities.count
    {
      var rows: [IndexPath] = []
      for index in identities.indices where identities[index] != previousIdentities[index] {
        rows.append(IndexPath(item: index, section: 0))
      }
      if rows.count <= Self.maxPreciseInvalidationRows { preciseChangedRows = rows }
    }
    if !canReuseFrameHeightPrefix, preciseChangedRows.isEmpty {
      frameHeightCache = nil
    }
    if isSamePage, count == itemCount {
      if newRows != previousRows {
        dataSource.apply(pageSnapshot(newRows), animatingDifferences: false)
      }
      if !useContentIdentity || refillsRows {
        reconfigureSamePageItems()
      } else {
        reconfigureItems(at: changedRows)
      }
      if preciseChangedRows.isEmpty {
        if newRows != previousRows || !changedRows.isEmpty { relayout(keeping: anchor) }
        refreshGeometry()
      } else if remeasureRowsForPreciseInvalidation(at: preciseChangedRows) {
        // 内容已经换了，行框不能等到滚动停稳才跟上。
        relayout(keeping: anchor)
        geometryInvalidations.invalidateAndRebuild(itemsAt: preciseChangedRows)
      } else {
        // 精确路径的前提（同页/同宽/同行数的帧高缓存）不成立：退回整表强失效；
        // 缓存已不可信，清掉让它按新内容重测。
        frameHeightCache = nil
        relayout(keeping: anchor)
        refreshGeometry()
      }
      flushPendingReveal()
      // 本次发布已按当前宽度产出内容：记下这一版宽度，避免紧随其后的布局趟再重配一次。
      lastReconfiguredWidth = itemWidth
      return
    }
    reachEndArmed = true
    itemCount = count
    if !entrancePlayed, count > 0 {
      entrancePlayed = true
      if entranceAnimationEnabled {
        entrancePending = true
      }
    }
    if isSamePage {
      // 先增删、再重配，分两次：合成一次的话，刚插进来的行会和要重配的行混在同一份差量里。
      dataSource.apply(pageSnapshot(newRows), animatingDifferences: false)
      if !useContentIdentity || refillsRows {
        reconfigureSamePageItems()
      } else {
        reconfigureItems(at: changedRows)
      }
      if !canReuseFrameHeightPrefix { relayout(keeping: anchor) }
      refreshGeometry()
    } else {
      dataSource.applySnapshotUsingReloadData(pageSnapshot(newRows))
      // 换页键 = 整页更换：apply 完只需失效，不再整只换布局对象。
      refreshGeometry()
    }
    setNeedsLayout()
    flushPendingReveal()
    // 同上：整页/同页重建都按当前宽度产出，记下这一版宽度。
    lastReconfiguredWidth = itemWidth
  }

  // MARK: 页记录（自持优先）

  /// 页内行种类（[精简] 自持页记录优先）：页记录还在本列表手里就直接查它 —— 共享存储
  /// 的整页 LRU 挤不掉正在显示的这一页。`item.pageKey` 可能属于上一页（diffable 换页的
  /// 中间态），那就退回共享存储，与旧行为一致。
  func kind(at index: Int, pageKey key: String) -> TiebaKindRowKind? {
    if key == pageKey, let currentPage { return currentPage.kind(at: index) }
    return TiebaKindRowPages.shared.kind(pageKey: key, index: index)
  }

  /// 页内行在它自己度量族页里的下标（自持页记录优先；见 kind(at:pageKey:)）。
  func subIndex(at index: Int) -> Int? {
    if let currentPage { return currentPage.subIndex(at: index) }
    return TiebaKindRowPages.shared.subIndex(pageKey: pageKey, index: index)
  }

  /// 当前页行数（自持页记录优先；0 = 记录还没发布）。
  private var pageRowCount: Int { currentPage?.count ?? 0 }

  /// 当前页第 index 行的**内容身份**（列表本来就缓存了整页身份；缺省/长度不符 → nil，
  /// 此时只走位置查询）。行级度量缓存是内容键，所以它比位置查询稳：页索引被整页淘汰
  /// 也照样命中同一份测量。
  private func contentIdentity(at index: Int) -> TiebaRowDiff.Entry.Identity? {
    guard currentIdentities.count == itemCount, currentIdentities.indices.contains(index) else {
      return nil
    }
    return currentIdentities[index]
  }

  // MARK: 缺页自愈

  /// 发现**行内容确实没有测**（全局度量失效 / 换了宽度还没测完 / 页面发布晚到）：请宿主
  /// 用同一页键重推。重推是后台整页测量，不能被逐行通知打成风暴——按自适应间隔合并。
  ///
  /// [精简] 用途收窄：过去它还负责「页记录/整页度量被整页 LRU 挤掉」的自愈，现在
  ///   ①页记录由本列表自持（currentPage），②行内容是内容键 + 跨页复用，整页淘汰不再
  ///   必然致空白 —— 剩下的触发点都落在「内容真的不在」这一类上（那类只有重推能救）。
  func notifyPageDataMissing() {
    needsRowRefill = true
    guard onPageDataMissing != nil else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard pageMissingThrottle.shouldPass(now: now, inactive: isOffScreen) else { return }
    onPageDataMissing?()
  }

  /// 简单行 cell（TiebaSimpleRowView；命中区域 = 行视图自己判定）。
  /// 三个 cell registration 的统一复用复位。只清 cell 根层/contentView 的临时
  /// presentation 状态与在途 CAAnimation；行视图内部的 mask/contents 仍由各行的
  /// prepareForReuse 负责，避免这里误伤业务绘制。
  static func prepareCellForReuse(_ cell: UICollectionViewCell) {
    resetTransientLayerState(cell.layer)
    resetTransientLayerState(cell.contentView.layer)
  }

  private static func resetTransientLayerState(_ layer: CALayer) {
    let hasAnimations = (layer.animationKeys()?.isEmpty ?? true) == false
    guard hasAnimations
      || layer.opacity != 1
      || CATransform3DIsIdentity(layer.transform) == false
      || layer.mask != nil
      || layer.contents != nil
    else { return }
    layer.removeAllAnimations()
    layer.opacity = 1
    layer.transform = CATransform3DIdentity
    layer.mask = nil
    layer.contents = nil
  }

  /// 行宽变化后按新宽度复查页内行数；与当前 itemCount 不一致即重建快照。
  /// 行数取自页记录（宽度无关），两族度量的宽度失配由 cell/高度查询各自兜底。
  func reapplyPageIfNeeded() {
    guard !pageKey.isEmpty else { return }
    // [精简] 页记录发布晚到时补取一次（自持优先；共享存储后把它挤掉也不影响已拿到的这份）。
    if currentPage == nil { currentPage = TiebaKindRowPages.shared.page(pageKey: pageKey) }
    // [N2] 宽度代次：行字典不含容器宽度 ⇒ 旋转/分屏后整行指纹逐行不变，同页重推会被
    // diffable 判成"零变化"，可见 cell 继续画旧宽度的 plan（新宽度行框里文字列宽/图片帧/
    // 卡片边距全错位），而全仓没有 viewWillTransition 兜底 —— 之前唯一的自愈是"滚出再滚回"。
    // 这里按**行宽**（TiebaLayout 量化值，与推页时的 containerWidth 同一式）比对：变了就重配一次。
    // reconfigureItems 只重跑 cell 提供者（模型按当前宽度现取）、不销毁 cell、不换页键，
    // 所以不是"整页重绑"；调用点在 layoutSubviews，同一布局趟最多一次，量化宽度相同的
    // 重复调用直接命中相等判断（分屏连续拖动按帧合并，不会每个 0.5pt 都重配）。
    let width = itemWidth
    if width != lastReconfiguredWidth {
      lastReconfiguredWidth = width
      if itemCount > 0 { reconfigureSamePageItems() }
    }
    let count = pageRowCount
    guard count != itemCount else { return }
    // [精简] 原「行数变 0 且快照非空 → notifyPageDataMissing()」分支已删除：页记录自持后该状态不可达
    //（发布晚到时 itemCount 也是 0，直接走下面的 setPage 重取）。行数确实变了（重推换了数据）仍照旧重建快照 —— 不清空。
    // [采用] 复用缓存的当前页身份（不能省略 —— 省略即退回位置身份，见 currentIdentities 注释）。
    setPage(pageKey: pageKey, identities: currentIdentities)
  }

  /// simple 行模型（当前列宽；预热用，cell 配置走 displaySimpleModel）。
  func simpleModel(at index: Int) -> TiebaSimpleRowModel? {
    simpleModel(at: index, width: itemWidth)
  }

  /// simple 行模型：有内容身份的行只按身份取。
  /// [精简] 行级度量缓存的键 =（内容身份, 宽度），所以本页的度量页索引被整页 LRU 挤掉
  /// 之后，同一行内容仍能命中（可能是别的页/别的屏测出来的那一份；值身份相同 ⇒ 渲染相同）。
  /// 身份没命中时不能退回位置：同一页键下旧宽度的索引还在，那个位置上可能是已经删掉的行。
  /// 位置查询只留给没传内容身份的路径（帖子页、旧调用方）。
  func simpleModel(at index: Int, width: CGFloat) -> TiebaSimpleRowModel? {
    guard !pageKey.isEmpty else { return nil }
    if let identity = contentIdentity(at: index) {
      return TiebaSimpleRowMetrics.shared.row(identity: identity, containerWidth: width)
    }
    guard let sub = subIndex(at: index) else { return nil }
    return TiebaSimpleRowMetrics.shared.row(pageKey: pageKey, containerWidth: width, index: sub)
  }

  /// 信息流行模型（预热用，cell 配置和事件走 displayFeedModel；宽度 = 当前列宽）。
  func feedModel(at index: Int) -> TiebaFeedRowModel? {
    feedModel(at: index, width: itemWidth)
  }

  /// 信息流行模型：有内容身份的行只按身份取（同 simpleModel）。
  /// 位置分支是与 TiebaFeedRowView 完全相同的查询（行视图只拿得到 pageKey/下标）。
  func feedModel(at index: Int, width: CGFloat) -> TiebaFeedRowModel? {
    guard !pageKey.isEmpty else { return nil }
    if let identity = contentIdentity(at: index) {
      return TiebaRowMetrics.shared.feedRow(identity: identity, containerWidth: width)
    }
    guard let sub = subIndex(at: index) else { return nil }
    return TiebaRowMetrics.shared.feedRow(pageKey: pageKey, index: sub)
  }

  /// 画一行、点一行用的信息流模型：缓存里没有（长列表滑回开头，早先测好的已被行预算挤掉），
  /// 或只有旧宽度的，就用页记录里的行源当场补测，不留空白卡。
  /// 真缺了仍请宿主重推一次：后台把其余被挤掉的行一并补上，不用滑到哪测到哪。
  func displayFeedModel(at index: Int) -> TiebaFeedRowModel? {
    let width = itemWidth
    let cached = feedModel(at: index, width: width)
    if let cached, cached.containerWidth == width { return cached }
    if cached == nil { notifyPageDataMissing() }
    return remeasuredFeedModel(at: index, width: width) ?? cached
  }

  /// 画一行用的通用行模型（同 displayFeedModel；本族模型按宽度取，取到的一定是当前宽度）。
  func displaySimpleModel(at index: Int) -> TiebaSimpleRowModel? {
    let width = itemWidth
    if let cached = simpleModel(at: index, width: width) { return cached }
    if !pageKey.isEmpty { notifyPageDataMissing() }
    return remeasuredSimpleModel(at: index, width: width)
  }

  /// 用页记录里的行源在 width 下测这一行并写回行缓存；没有行源 → nil。
  func remeasuredFeedModel(at index: Int, width: CGFloat) -> TiebaFeedRowModel? {
    guard let input = currentPage?.feedInput(at: index), let identity = contentIdentity(at: index)
    else { return nil }
    return TiebaRowMetrics.shared.ensureFeedRow(
      input, identity: identity, pageKey: pageKey, index: index, containerWidth: width)
  }

  /// 同 remeasuredFeedModel（通用行）。
  func remeasuredSimpleModel(at index: Int, width: CGFloat) -> TiebaSimpleRowModel? {
    guard let input = currentPage?.simpleInput(at: index), let identity = contentIdentity(at: index)
    else { return nil }
    return TiebaSimpleRowMetrics.shared.ensureRow(
      input, identity: identity, pageKey: pageKey, index: index, containerWidth: width)
  }

  /// 帖子行模型（族内下标 = 自持页记录给的 post 族下标）。
  func postModel(at index: Int) -> TiebaPostRowModel? {
    guard !pageKey.isEmpty, let sub = subIndex(at: index) else { return nil }
    return TiebaPostRowMetrics.shared.row(pageKey: pageKey, index: sub)
  }


  // MARK: 快照辅助

  private func pageSnapshot(
    _ rows: [TiebaRowDiff.Entry.Identity]
  ) -> NSDiffableDataSourceSnapshot<Int, TiebaKindItem> {
    var snapshot = NSDiffableDataSourceSnapshot<Int, TiebaKindItem>()
    guard !rows.isEmpty else { return snapshot }
    snapshot.appendSections([0])
    snapshot.appendItems(rows.indices.map { index in
      TiebaKindItem(pageKey: pageKey, identity: rows[index], index: index)
    }, toSection: 0)
    return snapshot
  }

  /// 上一版就在、这一版内容不同的行（行身份没变，diffable 看不出来，要点名重配）。
  private static func changedRows(
    _ rows: [TiebaRowDiff.Entry.Identity],
    contents: [TiebaRowDiff.Entry.Identity],
    previousRows: [TiebaRowDiff.Entry.Identity],
    previousContents: [TiebaRowDiff.Entry.Identity]
  ) -> [Int] {
    // 行身份就是内容身份的页（帖子页、消息页）没有这种行。
    guard rows != contents, rows.count == contents.count,
          previousRows.count == previousContents.count else { return [] }
    // 翻页、点赞时旧行都在原位，逐位比就够；前面增删过行才按身份去找。
    if rows.starts(with: previousRows) {
      return previousRows.indices.filter { contents[$0] != previousContents[$0] }
    }
    let previous = Dictionary(
      zip(previousRows, previousContents), uniquingKeysWith: { first, _ in first })
    return rows.indices.filter { index in
      guard let content = previous[rows[index]] else { return false }
      return content != contents[index]
    }
  }

  /// 只重配点名的行：格子不换，横滑图片带的位置和在途图片都留着。
  private func reconfigureItems(at rows: [Int]) {
    guard !rows.isEmpty else { return }
    var snapshot = dataSource.snapshot()
    let items = snapshot.itemIdentifiers
    snapshot.reconfigureItems(rows.filter { items.indices.contains($0) }.map { items[$0] })
    dataSource.apply(snapshot, animatingDifferences: false)
  }

  /// 整页重配：没有内容身份的页（标识只是位置，内容换了也看不出来）、换了行宽、
  /// 上一版有行没取到内容时用。
  private func reconfigureSamePageItems() {
    var snapshot = dataSource.snapshot()
    let items = snapshot.itemIdentifiers
    guard !items.isEmpty else { return }
    snapshot.reconfigureItems(items)
    dataSource.apply(snapshot, animatingDifferences: false)
  }

  func rowFamilyPostModel(at index: Int) -> TiebaPostRowModel? {
    postModel(at: index)
  }

  func rowFamilyFeedModel(at index: Int, width: CGFloat) -> TiebaFeedRowModel? {
    feedModel(at: index, width: width)
  }

  func rowFamilySimpleModel(at index: Int, width: CGFloat) -> TiebaSimpleRowModel? {
    simpleModel(at: index, width: width)
  }

  func rowFamilySubIndex(at index: Int) -> Int? {
    subIndex(at: index)
  }

  var rowFamilyPageRowCount: Int { pageRowCount }
}
