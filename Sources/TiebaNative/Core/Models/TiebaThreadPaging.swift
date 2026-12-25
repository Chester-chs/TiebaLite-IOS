/// 自有深链只把合法的回复编号传给帖子页，不拼接外部传来的整段查询参数。
enum TiebaThreadLink {
  static func path(threadId: String, postId: String?) -> String {
    let path = "thread/\(threadId)"
    guard let postId, (1...19).contains(postId.utf8.count),
          postId.utf8.allSatisfy({ (48...57).contains($0) }),
          let pid = Int64(postId), pid > 0 else { return path }
    return "\(path)?postId=\(pid)"
  }
}

/// 帖子页的页码换算，不持有页面和网络请求。
///
/// 服务端的页码始终按正序数：倒序只是把每一页内部反过来，第 1 页还是最早的那些楼层。
/// 所以倒序要从最后一页开始，一页页往前翻。
enum TiebaThreadPaging {
  /// 页码填 0 时由服务端定位置：带楼层锚点就从那一楼开始，倒序就给最新的楼层。
  /// 带锚点时填 1，回来的内容里没有锚点那一楼。
  static let serverPositioned = 0

  /// 打开帖子、刷新、换档时要的那一页。
  static func first(descending: Bool) -> Int {
    descending ? serverPositioned : 1
  }

  static func next(after current: Int, descending: Bool) -> Int {
    descending ? current - 1 : current + 1
  }

  /// 删除回复后总页数可能变小，服务端仍会把请求的越界页码原样返回。
  static func matches(requested: Int, current: Int, total: Int) -> Bool {
    current == requested && (total <= 0 || current <= total)
  }

  /// 锚点首包可能把下一页也给全了。没有新楼层就接着找，避免在原地等下一次触底。
  static func overlapsEntirePage(_ ids: [String], known: Set<String>, hasMore: Bool) -> Bool {
    hasMore && !ids.isEmpty && ids.allSatisfy { known.contains($0) }
  }

  /// 拿到的内容算第几页。倒序由服务端定位置时它报的是 1，实际覆盖了整个最后一页。
  static func landed(requested: Int, reported: Int, total: Int, descending: Bool) -> Int {
    if descending, requested == serverPositioned { return max(total, 1) }
    return reported > 0 ? reported : max(requested, 1)
  }

  /// `serverHasMore` 只在服务端没给总页数时用。
  static func hasMore(current: Int, total: Int, serverHasMore: Bool, descending: Bool) -> Bool {
    if descending { return current > 1 }
    return total > 0 ? current < total : serverHasMore
  }
}
