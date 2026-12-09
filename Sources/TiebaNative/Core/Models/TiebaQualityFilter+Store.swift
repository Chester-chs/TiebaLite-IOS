// TiebaQualityFilter+Store —— 质量门槛的偏好读写，以及信息流条目 → 判定指标
//
// 和 TiebaQualityFilter.swift 分开放：那边只依赖 Foundation（单元测试直接编译），
// 这边要碰偏好存储（TiebaPreferenceSnapshot / TiebaPreferences）和信息流模型。
import Foundation

extension TiebaQualityFilter {
  /// 偏好落盘键。改名会丢用户已有的设置。
  enum Key {
    static let minReplies = "qualityMinReplies"
    static let minAgrees = "qualityMinAgrees"
    static let minViews = "qualityMinViews"
    static let minAuthorLevel = "qualityMinAuthorLevel"
    static let blockedForums = "qualityBlockedForums"
    static let applyToHotList = "qualityApplyToHotList"
    static let applyToForum = "qualityApplyToForum"
    static let forumOpensGood = "qualityForumOpensGood"
  }

  /// 进吧时默认打开精品板块（吧里有精品板块时）。默认关。
  static var opensGoodBoardByDefault: Bool {
    TiebaPreferenceSnapshot.bool(Key.forumOpensGood, default: false)
  }

  /// 按当前偏好组装过滤器。偏好读走进程内缓存，可以在列表构造路径上调用。
  static func load() -> TiebaQualityFilter {
    var filter = TiebaQualityFilter()
    filter.minReplies = threshold(Key.minReplies)
    filter.minAgrees = threshold(Key.minAgrees)
    filter.minViews = threshold(Key.minViews)
    filter.minAuthorLevel = threshold(Key.minAuthorLevel)
    filter.blockedForums = Set(
      blockedForumNames().map(normalizedForumName).filter { !$0.isEmpty }
    )
    return filter
  }

  /// 热榜是否也按门槛过滤（屏蔽的吧始终生效）。默认关：热榜本身已经是挑过的。
  static var appliesToHotList: Bool {
    TiebaPreferenceSnapshot.bool(Key.applyToHotList, default: false)
  }

  /// 吧内帖子列表是否也按门槛过滤。默认关：进吧通常就是想看全部。
  static var appliesToForum: Bool {
    TiebaPreferenceSnapshot.bool(Key.applyToForum, default: false)
  }

  /// 当前设置的指纹。吧页行缓存把它拼进版本号，改完设置立即重算。
  static func revision() -> String {
    let filter = load()
    let forums = filter.blockedForums.sorted().joined(separator: ",")
    return [
      String(filter.minReplies), String(filter.minAgrees), String(filter.minViews),
      String(filter.minAuthorLevel), String(appliesToForum), forums,
    ].joined(separator: "|")
  }

  /// 门槛偏好：缺失、坏值、负数都按 0（不过滤）处理。
  private static func threshold(_ key: String) -> Int {
    guard let value = TiebaPreferenceSnapshot.number(key), value.isFinite, value > 0 else {
      return 0
    }
    return Int(min(value, 1_000_000))
  }

  // MARK: - 屏蔽的吧（JSON 字符串数组；按用户看到的吧名原样保存，设置页直接展示）

  static func blockedForumNames() -> [String] {
    guard let raw = TiebaPreferenceSnapshot.string(Key.blockedForums),
      let data = raw.data(using: .utf8),
      let names = try? JSONDecoder().decode([String].self, from: data)
    else { return [] }
    return names
  }

  /// 整体覆盖屏蔽的吧：去空、按规范化吧名去重、保持原顺序。返回是否落盘成功。
  @discardableResult
  static func setBlockedForumNames(_ names: [String]) -> Bool {
    var seen = Set<String>()
    var kept: [String] = []
    for name in names {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = normalizedForumName(trimmed)
      guard !key.isEmpty, seen.insert(key).inserted else { continue }
      kept.append(trimmed)
    }
    guard let data = try? JSONEncoder().encode(kept),
      let json = String(data: data, encoding: .utf8)
    else { return false }
    return TiebaPreferences.set(Key.blockedForums, string: json)
  }

  @discardableResult
  static func blockForum(_ name: String) -> Bool {
    setBlockedForumNames(blockedForumNames() + [name])
  }

  @discardableResult
  static func unblockForum(_ name: String) -> Bool {
    let key = normalizedForumName(name)
    return setBlockedForumNames(blockedForumNames().filter { normalizedForumName($0) != key })
  }
}

extension TiebaQualityFacts {
  /// 从信息流条目取判定指标（推荐、关注动态、热榜、吧内列表共用同一个模型）。
  init(_ item: TiebaTypedFeedItem) {
    self.init(
      replyCount: item.replyNum,
      agreeCount: item.zanNum,
      viewCount: item.viewNum,
      authorLevel: item.authorLevelId,
      forumName: item.forumName,
      isTop: item.isTop
    )
  }
}
