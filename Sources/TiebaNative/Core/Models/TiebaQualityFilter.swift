// TiebaQualityFilter —— 「只看好帖」的质量门槛与屏蔽吧（纯值语义）
//
// 只依赖 Foundation：Tests/BUILD.bazel 直接把本文件编进 core_logic_tests 做回归，
// 所以这里不能 import UIKit，也不能引用 TiebaTypedFeedItem / TiebaPreferenceSnapshot。
// 读偏好、从信息流条目抽指标的胶水代码在 TiebaQualityFilter+Store.swift。
import Foundation

/// 判断一条帖子时用到的指标（从信息流条目抽出来的纯值）。
struct TiebaQualityFacts: Sendable, Equatable {
  var replyCount: Double = 0
  var agreeCount: Double = 0
  /// 浏览量。0 当作「接口没给」，不参与门槛判断（否则缺字段的卡片会被整批误杀）。
  var viewCount: Double = 0
  /// 作者在该吧的等级。没有作者信息的卡片会映射成 0，所以 0 也当作未知、不参与门槛判断。
  var authorLevel: Double = 0
  var forumName: String = ""
  /// 置顶帖（吧规、公告）不按热度门槛过滤。
  var isTop = false
}

/// 质量门槛 + 屏蔽的吧。门槛为 0 表示不过滤；默认值什么都不过滤。
struct TiebaQualityFilter: Sendable, Equatable {
  var minReplies = 0
  var minAgrees = 0
  var minViews = 0
  var minAuthorLevel = 0
  /// 屏蔽的吧，存规范化后的吧名（见 normalizedForumName）。
  var blockedForums: Set<String> = []

  /// 至少设了一个门槛。
  var hasThresholds: Bool {
    minReplies > 0 || minAgrees > 0 || minViews > 0 || minAuthorLevel > 0
  }

  /// 没有任何规则 ⇒ 调用方可以早退，省掉逐条判定。
  var isEmpty: Bool { !hasThresholds && blockedForums.isEmpty }

  /// 帖子所在的吧是否被屏蔽（大小写、首尾空白、有没有「吧」字都视为同一个吧）。
  func isForumBlocked(_ forumName: String) -> Bool {
    guard !blockedForums.isEmpty else { return false }
    let key = Self.normalizedForumName(forumName)
    return !key.isEmpty && blockedForums.contains(key)
  }

  /// 是否达到全部门槛。置顶帖一律放行；浏览量、作者等级为 0 视为未知，跳过这两项。
  func meetsThresholds(_ facts: TiebaQualityFacts) -> Bool {
    guard hasThresholds, !facts.isTop else { return true }
    if minReplies > 0, facts.replyCount < Double(minReplies) { return false }
    if minAgrees > 0, facts.agreeCount < Double(minAgrees) { return false }
    if minViews > 0, facts.viewCount > 0, facts.viewCount < Double(minViews) { return false }
    if minAuthorLevel > 0, facts.authorLevel > 0, facts.authorLevel < Double(minAuthorLevel) {
      return false
    }
    return true
  }

  /// 信息流（推荐、关注动态、热榜）的判定：先看吧有没有被屏蔽，再看门槛。
  /// `applyThresholds` 为 false 时只按屏蔽的吧过滤（例如热榜没有打开「应用到热榜」）。
  func allowsInFeed(_ facts: TiebaQualityFacts, applyThresholds: Bool = true) -> Bool {
    if isForumBlocked(facts.forumName) { return false }
    return !applyThresholds || meetsThresholds(facts)
  }

  /// 吧名长度上限（设置页输入框用同一个上限）。
  static let maxForumNameLength = 40

  /// 屏蔽的吧列表整理：去首尾空白、去空、丢掉超长吧名、按规范化吧名去重、保持原顺序。
  /// 读写都过一遍：旧数据或手改过的重复项不会进到界面（重复的行 id 会让列表出错）。
  static func cleanedForumNames(_ names: [String]) -> [String] {
    var seen = Set<String>()
    var kept: [String] = []
    for name in names {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.count <= maxForumNameLength else { continue }
      let key = normalizedForumName(trimmed)
      guard !key.isEmpty, seen.insert(key).inserted else { continue }
      kept.append(trimmed)
    }
    return kept
  }

  /// 吧名规范化：去首尾空白，去掉结尾的「吧」，英文转小写。
  static func normalizedForumName(_ name: String) -> String {
    var result = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if result.count > 1, result.hasSuffix("吧") { result.removeLast() }
    return result.lowercased()
  }

  // MARK: - 设置页选择器的档位（第一档固定是 0，即「不过滤」）

  static let replyThresholdOptions = [0, 3, 10, 30, 100]
  static let agreeThresholdOptions = [0, 3, 10, 30, 100]
  static let viewThresholdOptions = [0, 100, 500, 1_000, 5_000]
  static let authorLevelOptions = [0, 3, 5, 7, 10]
}
