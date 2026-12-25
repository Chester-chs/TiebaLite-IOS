// 已关注吧列表（旧实现同名模块）：forumGuide web 表单分页
// （有界并发 4）、内存 5min / 磁盘 24h 双层缓存、关注/取关后失效。原生页与
// 后台快照共用同一份列表；缓存键与形状与旧实现一致（过渡期两边可互读）。
import Foundation
import os

struct TiebaForumInfo {
  var forumId = ""
  var forumName = ""
  var avatar = ""
  var memberCount = 0
  var levelId = 0
  var levelName = ""
  var isSign = false

  var displayName: String { forumName.isEmpty ? forumId : forumName }
}

enum TiebaFollowedForums {
  private static let pageSize = 50
  private static let maxPages = 20
  private static let maxTotal = 1000
  private static let concurrency = 4
  private static let pageTimeout: Double = 10
  private static let memoryTTL: TimeInterval = 300
  private static let diskTTL: TimeInterval = 24 * 60 * 60
  private static let diskKey = "followed_forums_cache_v1"
  private static let logger = Logger(subsystem: "com.tiebalite.app", category: "followed-forums")

  private static func log(_ message: String) {
    logger.error("\(message, privacy: .public)")
  }

  private struct CacheEntry {
    var expiresAt: Date
    var forums: [TiebaForumInfo]
    /// 这份数据属于哪个"签到自然日"（见 dayKey）：跨天只作废 isSign 这一位。
    var day: String
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var memory: CacheEntry?
  nonisolated(unsafe) private static var inflight: Task<[TiebaForumInfo], Error>?
  // 即使同一个账号很快切出又切回，失效前发起的请求也不能覆盖新列表。
  nonisolated(unsafe) private static var cacheGeneration: UInt = 0
  static var generation: UInt { lock.withLock { cacheGeneration } }
  /// 在吧页关注或取消了一个吧，名单已经改好。
  static let didEditNotification = Notification.Name("TiebaFollowedForumsDidEdit")
  /// 本会话内已签到的吧：服务端列表 is_sign 滞后时不让勾号回退（旧实现同款合并）。
  /// **按天作用域**：进程跨天活着（后台挂一夜）时，昨天的集合会让今天的服务端列表
  /// 全被标成已签到 —— 一键签到于是回"今天所有关注的吧都已签到过了"（用户 2026-09-15 报）。
  nonisolated(unsafe) private static var sessionSigned: Set<String> = []
  nonisolated(unsafe) private static var sessionSignedDay = ""
  /// 本会话里做成的关注、取消关注，按先后排。在它之前发出的名单请求还是旧样子，回来时要补上。
  nonisolated(unsafe) private static var followEdits: [(forum: TiebaForumInfo, followed: Bool)] = []

  /// 签到状态的自然日（北京时间：服务端按它换日）。列表可以缓存 24h，但**勾号不能
  /// 跨天**——跨天读取时把 isSign 全部清零，靠服务端/重新签到再亮起来。
  static func today() -> String { dayKey() }

  private static let dayFormatter: DateFormatter = TiebaDateFormats.fixed("yyyy-MM-dd", timeZone: TimeZone(identifier: "Asia/Shanghai") ?? .current)

  private static func dayKey(_ date: Date = Date()) -> String {
    dayFormatter.string(from: date)
  }

  /// 跨天读缓存：列表照用，签到位清零。
  private static func withoutSigns(_ forums: [TiebaForumInfo]) -> [TiebaForumInfo] {
    forums.map { forum in
      guard forum.isSign else { return forum }
      var item = forum
      item.isSign = false
      return item
    }
  }

  /// 有界并发拉全量（同一时间只有一个在途请求）；失败向上抛给页面重试入口。
  /// force = 用户主动刷新/签到后：跳过两层缓存直连服务端。
  static func fetchAll(force: Bool = false) async throws -> [TiebaForumInfo] {
    let today = dayKey()
    let (generation, cached) = lock.withLock { (cacheGeneration, memory) }
    if !force, let entry = cached, entry.expiresAt > Date() {
      guard entry.day == today else {
        // 跨天：列表还能用，签到位作废（并就地修正缓存，别每次读都重算）。
        let cleared = withoutSigns(entry.forums)
        return try lock.withLock {
          guard generation == cacheGeneration else { throw CancellationError() }
          if let latest = memory, latest.day == today, latest.expiresAt > Date() {
            return latest.forums
          }
          memory = CacheEntry(expiresAt: entry.expiresAt, forums: cleared, day: today)
          return cleared
        }
      }
      return entry.forums
    }
    // 冷启动秒显：内存 miss 时用 24h 磁盘缓存先出列表（内存 TTL 仍是 5min，
    // 过期后下一次聚焦自然走网络）。
    if !force, let disk = readDiskCache(), disk.expiresAt > Date(), !disk.forums.isEmpty {
      let crossedDay = disk.day != today
      let forums = crossedDay ? withoutSigns(disk.forums) : disk.forums
      return try lock.withLock {
        guard generation == cacheGeneration else { throw CancellationError() }
        // 读盘期间强刷或签到可能已更新内存，不能用较早的磁盘结果覆盖它。
        if let latest = memory, latest.day == today, latest.expiresAt > Date() {
          return latest.forums
        }
        // 列表还没加载时，在吧页单独签到的勾号只记在会话集合里，这里补上。
        let merged = mergeSignedLocked(forums)
        memory = CacheEntry(expiresAt: Date().addingTimeInterval(memoryTTL), forums: merged, day: today)
        if crossedDay { writeDiskCache(merged, day: today, expiresAt: disk.expiresAt) }
        return merged
      }
    }
    // 在同一个临界区里取用或创建任务。所有等待者收到同一份已合并签到标记的结果。
    let task = try lock.withLock { () throws -> Task<[TiebaForumInfo], Error> in
      guard generation == cacheGeneration else { throw CancellationError() }
      if let existing = inflight { return existing }
      let uid = TiebaBackgroundSnapshot.shared.uid
      let task = Task { try await refresh(generation: generation, uid: uid) }
      inflight = task
      return task
    }
    let forums = try await task.value
    guard lock.withLock({ generation == cacheGeneration }) else { throw CancellationError() }
    return forums
  }

  private static func refresh(generation: UInt, uid: String) async throws -> [TiebaForumInfo] {
    defer {
      lock.withLock {
        if generation == cacheGeneration { inflight = nil }
      }
    }
    try Task.checkCancellation()
    let day = dayKey()
    let editsBefore = lock.withLock { followEdits.count }
    let fetched = try await fetchAllPages()
    try Task.checkCancellation()
    // 零点前发出的请求带回的是昨天的勾号。
    let today = dayKey()
    let base = day == today ? fetched : withoutSigns(fetched)
    let merged = try lock.withLock { () throws -> [TiebaForumInfo] in
      guard generation == cacheGeneration else { throw CancellationError() }
      var forums = base
      for edit in followEdits.dropFirst(editsBefore) {
        applyFollow(edit.followed, forum: edit.forum, to: &forums)
      }
      let merged = mergeSignedLocked(forums)
      guard TiebaBackgroundSnapshot.shared.replaceFollowedForums(
        ids: merged.map(\.forumId), names: merged.map(\.forumName), for: uid
      ) else { throw CancellationError() }
      memory = CacheEntry(expiresAt: Date().addingTimeInterval(memoryTTL), forums: merged, day: today)
      writeDiskCache(merged, day: today)
      return merged
    }
    try Task.checkCancellation()
    // 后台自动签到按 uid 的 forumIds 工作，列表刷新即同步（由旧的设置页入口同步）。
    // ⚠️ 必须 persist：后台任务可能由冷进程启动，只改内存 = 拿到旧列表。
    TiebaBackgroundSnapshot.shared.persist()
    return merged
  }

  static func invalidate() {
    let previous = lock.withLock {
      cacheGeneration &+= 1
      let previous = inflight
      inflight = nil
      memory = nil
      sessionSigned.removeAll()
      followEdits.removeAll()
      do {
        try TiebaKvStore.shared.remove(key: diskKey)
      } catch {
        log("followed forums cache invalidate failed: \(error.localizedDescription)")
      }
      return previous
    }
    previous?.cancel()
  }

  static func markSigned(_ forumIds: [String], generation: UInt) {
    let today = dayKey()
    lock.withLock {
      guard generation == cacheGeneration else { return }
      prepareSessionSignedLocked(today)
      for id in forumIds where !id.isEmpty { sessionSigned.insert(id) }
      guard var entry = memory else { return }
      // 内存里可能是昨天的列表：先把旧勾号清掉再打今天这批。
      if entry.day != today {
        entry.forums = withoutSigns(entry.forums)
        entry.day = today
      }
      let signed = sessionSigned
      entry.forums = entry.forums.map {
        guard signed.contains($0.forumId) else { return $0 }
        var item = $0
        item.isSign = true
        return item
      }
      entry.expiresAt = Date().addingTimeInterval(memoryTTL)
      memory = entry
      // 磁盘缓存也跟上：否则同日冷启动后勾号要等网络回来才亮。期限用磁盘自己的 24 小时，
      // 不能写成内存的 5 分钟，否则签完到再冷启动就没有列表可用。
      writeDiskCache(entry.forums, day: entry.day)
    }
  }

  /// 当前内存列表（签到完成后就地刷新用）：没有内存条目 → nil（调用方回落到重拉）。
  /// 存在的意义是**别为了几个勾号把整份列表重拉一遍**（原来 onFinished 会
  /// invalidate + force，一次签到最多打出 20 个 forumGuide 请求）。
  static func currentSnapshot() -> [TiebaForumInfo]? {
    let today = dayKey()
    return lock.withLock {
      guard let entry = memory else { return nil }
      return entry.day == today ? entry.forums : withoutSigns(entry.forums)
    }
  }

  /// 取关（旧实现的取关入口）：写接口，需 tbs。
  static func unfollow(forumId: String, forumName: String) async throws {
    let generation = lock.withLock { cacheGeneration }
    // 缺失会向 /c/s/login 续期（对齐旧的 tbs 校验；原实现只抛错 ⇒ 冷启动后取关必失败）
    let tbs = try await TiebaSession.requireTbs()
    let response = try await TiebaNativeClient.shared.postForm(
      urlString: "https://c.tieba.baidu.com/c/c/forum/unfavolike",
      fields: ["fid": forumId, "kw": forumName, "tbs": tbs],
      includeCommon: true,
      includeSign: true,
      requestId: "native-unfavolike-\(UUID().uuidString)",
      timeout: 15
    )
    if let code = TiebaJSON.int(response, "error_code", "errno"), code != 0 {
      throw TiebaForumAPIError.api(
        code: Int32(clamping: code),
        message: (response["error_msg"] as? String) ?? "取消关注失败"
      )
    }
    var forum = TiebaForumInfo()
    forum.forumId = forumId
    setFollowed(false, forum: forum, generation: generation)
  }

  /// 服务端已经关注或取消了一个吧：名单跟着改，否则关注列表当天都还是旧的。
  /// `generation` 在发请求前取，途中换了账号就不动新账号的名单。
  static func setFollowed(_ followed: Bool, forum: TiebaForumInfo, generation: UInt) {
    guard !forum.forumId.isEmpty else { return }
    lock.withLock {
      guard generation == cacheGeneration else { return }
      // 补到名单里时可能已经过了零点，这里不带勾号；今天签过的由 mergeSignedLocked 补上。
      var unsigned = forum
      unsigned.isSign = false
      followEdits.append((unsigned, followed))
      // 直接进吧时名单还没读进内存，改磁盘里的那份。
      let current: CacheEntry
      if let memory {
        current = memory
      } else if let disk = readDiskCache(), disk.expiresAt > Date() {
        current = CacheEntry(
          expiresAt: Date().addingTimeInterval(memoryTTL), forums: disk.forums, day: disk.day)
      } else {
        return
      }
      // 可能还是昨天的列表，而写盘一律记成今天的：先摘掉旧勾号，否则昨天签过的吧
      // 今天全算已签，一键签到和自动签到都会跳过它们。
      let today = dayKey()
      // 名单还没加载时，在吧页单独签到的勾号只记在会话集合里，也要补上。
      var forums = mergeSignedLocked(
        current.day == today ? current.forums : withoutSigns(current.forums))
      applyFollow(followed, forum: forum, to: &forums)
      memory = CacheEntry(expiresAt: current.expiresAt, forums: forums, day: today)
      writeDiskCache(forums, day: today)
    }
  }

  private static func applyFollow(
    _ followed: Bool, forum: TiebaForumInfo, to forums: inout [TiebaForumInfo]
  ) {
    if !followed {
      forums.removeAll { $0.forumId == forum.forumId }
    } else if !forums.contains(where: { $0.forumId == forum.forumId }) {
      forums.append(forum)
    }
  }

  /// 本会话里最后一次对这个吧做成的是关注还是取消，nil = 没动过。旧缓存里的吧名片靠它改正。
  static func confirmedFollow(forumId: String) -> Bool? {
    lock.withLock { followEdits.last { $0.forum.forumId == forumId }?.followed }
  }

  // MARK: - 网络

  private static func fetchAllPages() async throws -> [TiebaForumInfo] {
    var pageMap: [Int: [TiebaForumInfo]] = [:]
    var seen = Set<String>()
    var total = 0
    var pageNo = 1
    while pageNo <= maxPages {
      let batch = Array(pageNo..<min(pageNo + concurrency, maxPages + 1))
      let results = try await withThrowingTaskGroup(of: (Int, [TiebaForumInfo]).self) { group in
        for page in batch {
          group.addTask { (page, try await fetchPage(page)) }
        }
        var collected: [(Int, [TiebaForumInfo])] = []
        for try await item in group { collected.append(item) }
        return collected
      }
      var batchHasMore = false
      for (page, forums) in results {
        var kept: [TiebaForumInfo] = []
        for item in forums {
          guard !item.forumId.isEmpty, !seen.contains(item.forumId) else { continue }
          seen.insert(item.forumId)
          kept.append(item)
          total += 1
          if total >= maxTotal { break }
        }
        pageMap[page] = kept
        if forums.count >= pageSize { batchHasMore = true }
      }
      if !batchHasMore || total >= maxTotal { break }
      pageNo += concurrency
    }
    var all: [TiebaForumInfo] = []
    for page in 1...maxPages {
      if let forums = pageMap[page] { all.append(contentsOf: forums) }
    }
    return all
  }

  private static func fetchPage(_ pageNo: Int) async throws -> [TiebaForumInfo] {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "tieba.baidu.com"
    components.path = "/c/f/forum/forumGuide"
    let fields: [String: String] = [
      "sort_type": "3",
      "call_from": "3",
      "page_no": String(pageNo),
      "res_num": String(pageSize),
      "tbs": TiebaBackgroundSnapshot.shared.tbs,
    ]
    let body = TiebaRoutePath.formBody(fields)
    guard let url = components.url else { throw TiebaForumAPIError.invalidURL }
    let snapshot = TiebaBackgroundSnapshot.shared
    var cookies: [String] = []
    if !snapshot.bduss.isEmpty { cookies.append("BDUSS=\(snapshot.bduss)") }
    if !snapshot.stoken.isEmpty { cookies.append("STOKEN=\(snapshot.stoken)") }
    let response = try await TiebaHttpClient.shared.send(
      urlString: url.absoluteString,
      method: "POST",
      headers: [
        "User-Agent": "tieba/12.41.7.1",
        "Accept-Language": "zh-CN,zh;q=0.9",
        "Accept": "application/json",
        "Charset": "UTF-8",
        "Content-Type": "application/x-www-form-urlencoded",
        "Subapp-Type": "hybrid",
        "Cookie": cookies.joined(separator: "; "),
      ],
      body: body,
      formParts: [],
      requestId: "native-forum-guide-\(UUID().uuidString)",
      timeoutMs: pageTimeout * 1000
    )
    guard (200..<300).contains(response.status) else { throw TiebaForumAPIError.http(response.status) }
    guard let data = response.body.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw TiebaForumAPIError.invalidResponse }
    if let code = TiebaJSON.int(object, "error_code", "errno"), code != 0 {
      throw TiebaForumAPIError.api(
        code: Int32(clamping: code),
        message: (object["error_msg"] as? String) ?? "加载关注的贴吧失败"
      )
    }
    let container = (object["data"] as? [String: Any]) ?? object
    let list = (container["like_forum"] as? [[String: Any]])
      ?? (container["likeForum"] as? [[String: Any]])
      ?? []
    return list.compactMap(mapForumInfo)
  }

  /// mapForumInfo（旧实现的字段映射）：snake_case / camelCase 双读；实现统一在 TiebaJSON。
  private static func mapForumInfo(_ item: [String: Any]) -> TiebaForumInfo? {
    var forum = TiebaForumInfo()
    forum.forumId = TiebaJSON.string(item, "forum_id", "forumId", "fid") ?? ""
    forum.forumName = TiebaJSON.string(item, "forum_name", "forumName") ?? ""
    forum.avatar = TiebaJSON.string(item, "avatar") ?? ""
    forum.memberCount = TiebaJSON.int(item, "member_count", "memberCount") ?? 0
    forum.levelId = TiebaJSON.int(item, "level_id", "levelId") ?? 0
    forum.levelName = TiebaJSON.string(item, "level_name", "levelName") ?? ""
    forum.isSign = TiebaJSON.bool(item, "is_sign", "isSign") ?? false
    return forum.forumId.isEmpty ? nil : forum
  }

  /// 换日或冷启动后重建今天的已签集合，调用方须持 lock。
  private static func prepareSessionSignedLocked(_ today: String) {
    guard sessionSignedDay != today else { return }
    sessionSignedDay = today
    // 冷启动后今天确认过的勾号只在磁盘里（比如后台自动签完）。服务端的签到位会晚一会儿才更新，
    // 不带上它，强刷一次就把勾号抹掉了。
    let disk = readDiskCache()
    sessionSigned = disk?.day == today
      ? Set(disk?.forums.filter(\.isSign).map(\.forumId) ?? []) : []
  }

  private static func mergeSignedLocked(_ forums: [TiebaForumInfo]) -> [TiebaForumInfo] {
    prepareSessionSignedLocked(dayKey())
    let signed = sessionSigned
    guard !signed.isEmpty else { return forums }
    return forums.map {
      guard signed.contains($0.forumId) else { return $0 }
      var item = $0
      item.isSign = true
      return item
    }
  }

  // MARK: - 磁盘缓存（与旧实现同一键、同一形状）

  private static func readDiskCache() -> (expiresAt: Date, forums: [TiebaForumInfo], day: String)? {
    guard let raw = TiebaKvStore.shared.get(key: diskKey),
      let data = raw.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let list = object["forums"] as? [[String: Any]]
    else { return nil }
    let expiresAt = Date(timeIntervalSince1970: (TiebaJSON.doubleValue(object["expiresAt"]) ?? 0) / 1000)
    // 旧格式（无 day）一律按"跨天"处理：宁可少一个勾号，也不让昨天的签到态活到今天。
    let day = (object["day"] as? String) ?? ""
    return (expiresAt, list.compactMap(mapForumInfo), day)
  }

  /// `day` = 这些勾号是哪天的。不能写盘时现取：过滤完恰好过了零点，昨天的勾号会记成今天的。
  private static func writeDiskCache(
    _ forums: [TiebaForumInfo], day: String, expiresAt: Date? = nil
  ) {
    let payload: [String: Any] = [
      "expiresAt": Int(
        (expiresAt ?? Date().addingTimeInterval(diskTTL)).timeIntervalSince1970 * 1000
      ),
      "day": day,
      "forums": forums.map { forum -> [String: Any] in
        [
          "forumId": forum.forumId,
          "forumName": forum.forumName,
          "name": forum.forumName,
          "avatar": forum.avatar,
          "memberCount": forum.memberCount,
          "levelId": forum.levelId,
          "levelName": forum.levelName,
          "isLike": true,
          "isSign": forum.isSign,
        ]
      },
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
      let text = String(data: data, encoding: .utf8)
    else { return }
    do {
      try TiebaKvStore.shared.set(key: diskKey, value: text)
    } catch {
      // 磁盘缓存写失败不致命（下次刷新重写），但不能无声：留日志。
      TiebaFollowedForums.log("followed forums disk cache write failed: \(error.localizedDescription)")
    }
  }
}
