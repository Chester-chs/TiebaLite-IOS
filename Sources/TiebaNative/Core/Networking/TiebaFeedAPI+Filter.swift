// TiebaFeedAPI 的信息流过滤（纯强类型 TiebaTypedFeedItem，零 [String: Any]）
import Foundation

/// 信息流过滤：广告/直播开关 + 屏蔽词/屏蔽用户 + 质量门槛/屏蔽的吧（TiebaQualityFilter）。
enum TiebaFeedFilter {
  /// `applyQualityThresholds`：是否按质量门槛过滤（屏蔽的吧始终生效）。推荐流用默认的 true；
  /// 关注动态是自己关注的人发的，传 false。
  static func visible(
    _ items: [TiebaTypedFeedItem],
    filterAds: Bool,
    applyQualityThresholds: Bool = true
  ) -> [TiebaTypedFeedItem] {
    let filter = TiebaPostBlockFilter.load()
    let quality = TiebaQualityFilter.load()
    let filterDeleted = TiebaPreferenceSnapshot.bool("filterDeletedThreads", default: true)
    let filterReply = TiebaPreferenceSnapshot.bool("filterReplyFeedCards", default: true)
    return items.filter { item in
      isVisible(
        item, filterAds: filterAds, filterDeleted: filterDeleted, filterReply: filterReply,
        filter: filter, quality: quality, applyQualityThresholds: applyQualityThresholds)
    }
  }

  static func isVisible(
    _ item: TiebaTypedFeedItem,
    filterAds: Bool,
    filterDeleted: Bool = TiebaPreferenceSnapshot.bool("filterDeletedThreads", default: true),
    filterReply: Bool = TiebaPreferenceSnapshot.bool("filterReplyFeedCards", default: true),
    filter: TiebaPostBlockFilter = TiebaPostBlockFilter.load(),
    quality: TiebaQualityFilter = TiebaQualityFilter.load(),
    applyQualityThresholds: Bool = true
  ) -> Bool {
    if filterAds, item.isAd { return false }
    if filterDeleted, (item.isDeleted || item.originThread?.isDeleted == true) { return false }
    if filterReply, (item.title.hasPrefix("回复：") || item.title.hasPrefix("回复:")) { return false }
    if !quality.isEmpty,
      !quality.allowsInFeed(TiebaQualityFacts(item), applyThresholds: applyQualityThresholds)
    {
      return false
    }
    if !filter.isEmpty {
      let text = "\(item.title) \(item.abstractText)"
      if filter.isContentBlocked(text) { return false }
    }
    if !filter.users.isEmpty {
      if filter.isUserBlocked(uid: item.authorId, name: item.authorName) { return false }
    }
    return true
  }
}
