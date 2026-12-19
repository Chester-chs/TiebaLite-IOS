/// 信息流的两种区间都可能在异步请求期间失效。这里只做边界计算，不持有页面和网络请求。
enum TiebaFeedPaging {
  /// ListKit 上报首尾两行（含末行）。回调到达时列表可能已清空或变短。
  static func visibleRows(start: Int, end: Int, count: Int) -> Range<Int> {
    guard start >= 0, start < count, end >= start else { return 0..<0 }
    return start..<(min(end, count - 1) + 1)
  }

  /// 按页码而非到达顺序接收并行补页。失败处保留缺口，最后一页之后的结果不再接入。
  static func consecutivePages<Page>(_ pages: [Page?], hasMore: (Page) -> Bool) -> [Page] {
    var accepted: [Page] = []
    for candidate in pages {
      guard let page = candidate else { break }
      accepted.append(page)
      if !hasMore(page) { break }
    }
    return accepted
  }
}
