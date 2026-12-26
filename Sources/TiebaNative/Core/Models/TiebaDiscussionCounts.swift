/// 吧和楼中楼的计数说法。几个接口给的数口径不同，标题跟着实测的口径走，不替服务端圆数。
enum TiebaDiscussionCounts {
  /// 吧页名片用的是 frs 的 thread_num：主题帖条数。
  static let topics = "主题"
  /// 吧信息页用的是 getforumdetail 的 thread_count：实测是含回帖的总帖数
  /// （iphone 吧 2591 万，同一时刻 frs 的 thread_num 是 114 万）。
  static let posts = "帖子"

  /// 楼中楼计数条。帖子页和楼中楼页各给一个总数（同一层楼 86 和 99），逐页实际下发的还更少，
  /// 所以只报已经落到屏幕上的条数：没翻完说「已加载」，翻完才说「共」。
  static func replySection(displayed: Int, hasMore: Bool) -> String {
    guard displayed > 0 else { return "全部回复" }
    return hasMore ? "全部回复 · 已加载 \(displayed) 条" : "全部回复 · 共 \(displayed) 条"
  }
}
