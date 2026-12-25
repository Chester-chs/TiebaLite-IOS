// TiebaFollowedFeed —— 首页「关注」信息流：大部分是关注的吧里的帖子（2.2.4）
//
// 用户反馈（2026-12-09）：「推荐」是百度的全站个性化推荐，加上一刀切的好帖门槛把关注的小吧
// 帖子滤光了，首页几乎全是陌生帖子 —— 要「大部分都是关注的吧里的帖子」。
//
// · 来源：已关注吧列表（TiebaFollowedForums，内存 5 分钟 / 磁盘 24 小时缓存），按我在该吧的
//   等级从高到低排；每一页轮流取 8 个吧，每个吧拉一页帖子（TiebaForumFeedAPI，按回复时间排，
//   自带页缓存：第二次打开基本秒出），同时最多 4 个请求。
// · 好帖在吧内比较：去掉置顶，屏蔽词 / 屏蔽用户 / 广告照旧过滤（不套全站门槛），再按
//   「回复 + 2×点赞」取该吧前 3 条 —— 小吧的好帖也留得下。
// · 排列：各吧穿插（先每个吧的第 1 条，再第 2 条……），一个吧不会刷屏。
// · 夹推荐：「关注的吧为主」档每 3 条后夹 1 条系统推荐（推荐照样过质量门槛）；「只看关注的吧」不夹。
// · 翻页：所有吧轮完一遍后，下一轮取每个吧的第 2 页，最多 3 轮。
import Foundation

enum TiebaFollowedFeed {
  static let forumsPerPage = 8
  static let threadsPerForum = 3
  static let maxForumPages = 3
  /// 每这么多条关注的吧帖子后夹 1 条系统推荐（约 3/4 是关注的吧）。
  static let recommendationEvery = 3
  private static let maxConcurrentForums = 4

  // MARK: - 首页内容档（设置 → 首页与导航 → 首页内容）

  static let modeKey = "homeFeedMode"
  static let modeOptions: [(value: String, label: String)] = [
    ("mixed", "关注的吧为主"),
    ("followedOnly", "只看关注的吧"),
    ("recommend", "系统推荐"),
  ]

  static var mode: String {
    TiebaPreferences.string(modeKey, allowed: modeOptions.map(\.value), default: "recommend")
  }

  /// 用户明确选择过关注内容时，继续沿用原有来源。首页始终先显示「推荐」。
  static var prefersRecommendFirst: Bool { mode == "recommend" }

  // MARK: - 取数

  /// 第 page 页（从 1 开始）。拿不到关注列表时抛错，由页面显示错误态与重试。
  static func page(_ page: Int, filterAds: Bool, mixRecommendations: Bool) async throws
    -> TiebaFeedAPI.FeedPage
  {
    let forums = try await orderedForums()
    try Task.checkCancellation()
    guard !forums.isEmpty else { return TiebaFeedAPI.FeedPage(items: [], hasMore: false) }
    let batches = (forums.count + forumsPerPage - 1) / forumsPerPage
    let pageIndex = max(page, 1) - 1
    let round = pageIndex / batches
    guard round < maxForumPages else { return TiebaFeedAPI.FeedPage(items: [], hasMore: false) }
    let start = (pageIndex % batches) * forumsPerPage
    let batch = Array(forums[start..<min(start + forumsPerPage, forums.count)])

    // 推荐与各吧并发：夹推荐不额外多一个往返。
    async let recommended = recommendationItems(
      page: page, filterAds: filterAds, enabled: mixRecommendations)
    // 这一批吧一个都没拉下来（多半是断网）：报错让页面给「重试」，而不是谎称「没有新帖」。
    guard let perForum = await bestThreads(of: batch, forumPage: round + 1, filterAds: filterAds)
    else { throw TiebaFollowedFeedError.batchUnavailable }
    let items = unique(mix(interleave(perForum.map(\.items)), with: await recommended))
    var cachedAtById: [String: Int64] = [:]
    for group in perForum {
      guard let time = group.cachedAt else { continue }
      for item in group.items where cachedAtById[item.id] == nil {
        cachedAtById[item.id] = time
      }
    }
    return TiebaFeedAPI.FeedPage(
      items: items, hasMore: pageIndex + 1 < batches * maxForumPages,
      cachedAtById: cachedAtById)
  }

  /// 一个吧里挑出来的几条。首次进吧和断网时，吧页接口给的是旧缓存。
  private struct ForumThreads: Sendable {
    var items: [TiebaTypedFeedItem] = []
    var cachedAt: Int64?
  }

  /// 关注的吧，按我在该吧的等级从高到低（常逛、等级高的吧先出）。
  private static func orderedForums() async throws -> [TiebaForumInfo] {
    try await TiebaFollowedForums.fetchAll()
      .filter { !$0.forumName.isEmpty }
      .sorted { $0.levelId > $1.levelId }
  }

  /// 一批吧并发取帖（同时最多 4 个），结果按吧的顺序排好；全部失败时返回 nil。
  private static func bestThreads(of forums: [TiebaForumInfo], forumPage: Int, filterAds: Bool) async
    -> [ForumThreads]?
  {
    await withTaskGroup(
      of: (Int, ForumThreads?).self, returning: [ForumThreads]?.self
    ) { group in
      var groups = Array(repeating: ForumThreads(), count: forums.count)
      var succeeded = 0
      var nextIndex = 0
      while nextIndex < min(maxConcurrentForums, forums.count) {
        let index = nextIndex
        let forum = forums[index]
        group.addTask { (index, await bestThreads(in: forum, page: forumPage, filterAds: filterAds)) }
        nextIndex += 1
      }
      while let result = await group.next() {
        if Task.isCancelled {
          group.cancelAll()
          return nil
        }
        if let threads = result.1 {
          groups[result.0] = threads
          succeeded += 1
        }
        if nextIndex < forums.count {
          let index = nextIndex
          let forum = forums[index]
          group.addTask { (index, await bestThreads(in: forum, page: forumPage, filterAds: filterAds)) }
          nextIndex += 1
        }
      }
      return succeeded > 0 || forums.isEmpty ? groups : nil
    }
  }

  /// 一个吧里的好帖：去置顶、照常过滤（不套全站门槛），按「回复 + 2×点赞」取前几条。
  /// 这个吧拉取失败返回 nil（与「拉到了但没有可看的帖子」= 空数组区分开）。
  private static func bestThreads(in forum: TiebaForumInfo, page: Int, filterAds: Bool) async
    -> ForumThreads?
  {
    guard
      let feed = try? await TiebaForumFeedAPI.page(
        forumName: forum.forumName, page: page, sortType: 0, isGood: false, classifyId: nil)
    else { return nil }
    let candidates = TiebaFeedFilter.visible(
      feed.threads.filter { !$0.isTop }, filterAds: filterAds, applyQualityThresholds: false)
    let items = candidates
      .sorted { score($0) > score($1) }
      .prefix(threadsPerForum)
      .map { item in
        // 混排在首页里要看得出来自哪个吧：吧内列表的条目可能没带吧名 / 头像。
        var item = item
        if item.forumName.isEmpty { item.forumName = forum.forumName }
        if item.forumId.isEmpty { item.forumId = forum.forumId }
        if item.forumAvatar.isEmpty { item.forumAvatar = forum.avatar }
        return item
      }
    return ForumThreads(items: items, cachedAt: feed.cachedAt)
  }

  private static func score(_ item: TiebaTypedFeedItem) -> Double {
    item.replyNum + 2 * item.zanNum
  }

  private static func recommendationItems(page: Int, filterAds: Bool, enabled: Bool) async
    -> [TiebaTypedFeedItem]
  {
    guard enabled,
      let feed = try? await TiebaFeedAPI.personalized(loadType: page == 1 ? 1 : 2, page: page)
    else { return [] }
    return TiebaFeedFilter.visible(feed.items, filterAds: filterAds)
  }

  // MARK: - 排列

  /// 各吧穿插：先每个吧的第 1 条，再每个吧的第 2 条……
  private static func interleave(_ groups: [[TiebaTypedFeedItem]]) -> [TiebaTypedFeedItem] {
    let longest = groups.map(\.count).max() ?? 0
    var result: [TiebaTypedFeedItem] = []
    for round in 0..<longest {
      for group in groups where round < group.count {
        result.append(group[round])
      }
    }
    return result
  }

  /// 每 recommendationEvery 条关注的吧帖子后夹 1 条推荐。
  private static func mix(_ followed: [TiebaTypedFeedItem], with recommended: [TiebaTypedFeedItem])
    -> [TiebaTypedFeedItem]
  {
    guard !recommended.isEmpty else { return followed }
    var result: [TiebaTypedFeedItem] = []
    var pending = recommended.makeIterator()
    for (index, item) in followed.enumerated() {
      result.append(item)
      if (index + 1) % recommendationEvery == 0, let extra = pending.next() {
        result.append(extra)
      }
    }
    return result
  }

  private static func unique(_ items: [TiebaTypedFeedItem]) -> [TiebaTypedFeedItem] {
    var seen = Set<String>()
    return items.filter { $0.id.isEmpty || seen.insert($0.id).inserted }
  }
}

enum TiebaFollowedFeedError: LocalizedError {
  /// 这一批关注的吧一个都没加载出来。
  case batchUnavailable

  var errorDescription: String? {
    switch self {
    case .batchUnavailable: return "关注的吧这一批都没加载出来，检查网络后重试"
    }
  }
}
