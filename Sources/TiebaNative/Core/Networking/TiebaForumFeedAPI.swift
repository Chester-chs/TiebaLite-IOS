// 吧页数据（吧信息 / 帖子列表 / 关注 / 签到）。frsPage 走 v12 proto，解码后
// 逐条构造成行字典（TiebaViewModelMapper.mapProtoThread，与信息流卡片同一契约）；
// 关注/签到走签名 JSON 表单通道（TiebaNativeClient.postForm）。
import Foundation

/// 吧名片数据（forum 字典 → 类型化）。
struct TiebaForumCard: Sendable {
  var forumId = ""
  var name = ""
  var avatar = ""
  var intro = ""
  var memberCount = 0
  var threadCount = 0
  var isLike = false
  var levelId = 0
  var levelName = ""
  var curScore = 0
  var levelupScore = 0
  var isSignIn = false
  var contSignNum = 0
  /// 上面这些关注、签到状态是哪天取的（北京时间）：过了那天，isSignIn 就不算数了。
  /// 空串 = 只有公开资料，还不知道当前账号的状态。
  var signDay = ""
  /// anti.tbs（关注/签到的写接口凭据）。
  var tbs = ""

  /// 换号后只留公开资料，页头不至于变空；关注、等级、签到和凭据等新账号的结果。
  func withoutAccountState() -> TiebaForumCard {
    var copy = TiebaForumCard()
    copy.forumId = forumId
    copy.name = name
    copy.avatar = avatar
    copy.intro = intro
    copy.memberCount = memberCount
    copy.threadCount = threadCount
    return copy
  }

  /// 公开资料和凭据用这一份，关注、等级、签到沿用 `current`：请求发出之后用户又点过关注或签到，
  /// 这一份带回来的还是点之前的状态。会员数也一样，关注成功时服务端给过更新的数。
  func keepingAccountState(of current: TiebaForumCard) -> TiebaForumCard {
    var copy = self
    copy.isLike = current.isLike
    copy.memberCount = current.memberCount
    copy.levelId = current.levelId
    copy.levelName = current.levelName
    copy.curScore = current.curScore
    copy.levelupScore = current.levelupScore
    copy.isSignIn = current.isSignIn
    copy.contSignNum = current.contSignNum
    copy.signDay = current.signDay
    return copy
  }
}

struct TiebaForumClassify: Sendable {
  var id = ""
  var name = ""
}

struct TiebaForumFeedPage: Sendable {
  /// 纯强类型帖子列表（含置顶帖；广告帖已由直解剔除；零 [String: Any]）。
  var threads: [TiebaTypedFeedItem] = []
  var hasMore = false
  /// 仅 page == 1 且有 forum 时非空。
  var card: TiebaForumCard?
  var classifies: [TiebaForumClassify] = []
  /// 来自本地旧缓存（冷启动首屏，或断网回退），不是刚从服务端拿到的。
  var isFromCache = false
  var cachedAt: Int64?
  /// 冷启动先给的缓存已经过期：调用方落地后应再请求一次（`refresh: true`）换成新内容。
  var needsRefresh = false
}

struct TiebaForumLikeResult {
  var memberSum: Int?
  var levelId: Int?
  var levelName: String?
  var curScore: Int?
  var levelupScore: Int?
}

enum TiebaForumFeedAPI {
  /// 吧帖子列表。sortType：-1 = 吧默认列表（热门/精品），0 = 按回复，1 = 按发帖（最新）。
  ///
  /// 持久缓存 + SWR：同一进程内每个首屏第一次调用先给缓存（最多 24 小时），
  /// 过期则在后台 revalidate；同进程后续刷新/重进直接走网络，避免下拉刷新被
  /// 缓存挡住。网络成功写原始 protobuf Data，失败回退最近缓存。
  /// 缓存只管第 1 页，断网时也一样：旧的第 2 页接在新的第 1 页后面会重复，还会让页码往前走、
  /// 恢复网络后漏掉真正的第 2 页。第 2 页起失败就报错，由页脚重试同一页。
  /// `refresh` = 跳过「先给缓存」，用于下拉刷新和旧首屏的补拉。
  static func page(
    forumName: String,
    page: Int,
    sortType: Int,
    isGood: Bool,
    classifyId: String?,
    refresh: Bool = false
  ) async throws -> TiebaForumFeedPage {
    let scope = cacheScope(
      forumName: forumName,
      page: page,
      sortType: sortType,
      isGood: isGood,
      classifyId: classifyId
    )
    if page == 1, !refresh,
       TiebaPageCache.shared.takeInitialSeed(scope: scope),
       let entry = await TiebaPageCache.shared.load(
         scope: scope,
         maxStale: TiebaPageCacheKind.forum.maxStale
       ),
       TiebaPageCache.isScopeCurrent(scope),
       var cached = try? await decodePageData(
         entry.payload, page: page, forumName: forumName, cachedAt: entry.fetchedAt
       ) {
      cached.isFromCache = true
      cached.cachedAt = entry.fetchedAt
      if entry.isFresh() == false {
        cached.needsRefresh = true
        scheduleRevalidate(
          scope: scope,
          forumName: forumName,
          page: page,
          sortType: sortType,
          isGood: isGood,
          classifyId: classifyId
        )
      }
      return cached
    }

    // 签到状态按发请求那天算：零点前发出、零点后才回来的，带的是昨天的勾号。
    let day = TiebaFollowedForums.today()
    do {
      let requestedAt = TiebaPageCache.nowMilliseconds()
      let data = try await fetchRawPageData(
        forumName: forumName,
        page: page,
        sortType: sortType,
        isGood: isGood,
        classifyId: classifyId
      )
      var result = try await decodePageData(data, page: page, forumName: forumName)
      result.card?.signDay = day
      if page == 1, TiebaPageCache.isScopeCurrent(scope) {
        TiebaPageCache.shared.store(
          scope: scope,
          payload: data,
          ttl: TiebaPageCacheKind.forum.freshTTL, requestedAt: requestedAt
        )
      }
      return result
    } catch {
      if page == 1,
         TiebaPageCache.isScopeCurrent(scope),
         TiebaPageCache.shouldFallbackToCache(error),
         let entry = await TiebaPageCache.shared.load(
           scope: scope,
           maxStale: TiebaPageCacheKind.forum.maxStale
         ),
         var cached = try? await decodePageData(
           entry.payload, page: page, forumName: forumName, cachedAt: entry.fetchedAt
         ) {
        cached.isFromCache = true
        cached.cachedAt = entry.fetchedAt
        return cached
      }
      throw error
    }
  }

  private static func cacheScope(
    forumName: String,
    page: Int,
    sortType: Int,
    isGood: Bool,
    classifyId: String?
  ) -> TiebaPageCacheScope {
    let pageKey = [
      forumName,
      String(page),
      String(sortType),
      isGood ? "good" : "all",
      classifyId ?? "",
    ].joined(separator: "\u{1F}")
    return TiebaPageCache.scope(kind: .forum, pageKey: pageKey)
  }

  private static func scheduleRevalidate(
    scope: TiebaPageCacheScope,
    forumName: String,
    page: Int,
    sortType: Int,
    isGood: Bool,
    classifyId: String?
  ) {
    guard TiebaPageCache.shared.beginRevalidation(scope: scope) else { return }
    Task.detached(priority: .utility) {
      defer { TiebaPageCache.shared.endRevalidation(scope: scope) }
      guard TiebaPageCache.isScopeCurrent(scope) else { return }
      // SWR 二次发布：先记住旧 payload（touch:false 不扰动 LRU），回源成功后比较字节。
      // 只有内容真的变了才广播 —— 否则在屏吧页会被计数抖动反复刷新（闪跳）。
      let previousPayload = await TiebaPageCache.shared.load(
        scope: scope,
        maxStale: TiebaPageCacheKind.forum.maxStale,
        touch: false
      )?.payload
      let requestedAt = TiebaPageCache.nowMilliseconds()
      guard let data = try? await fetchRawPageData(
        forumName: forumName,
        page: page,
        sortType: sortType,
        isGood: isGood,
        classifyId: classifyId
      ) else { return }
      guard TiebaPageCache.isScopeCurrent(scope),
            (try? await decodePageData(data, page: page, forumName: forumName)) != nil else { return }
      TiebaPageCache.shared.store(
        scope: scope,
        payload: data,
        ttl: TiebaPageCacheKind.forum.freshTTL, requestedAt: requestedAt
      )
      // 过期旧值已经先返回给调用方；内容确有变化才广播（消费方在同 generation 内
      // 局部更新，不重建列表、不重出骨架；不订阅也不影响旧值可用）。
      if let previousPayload, previousPayload != data {
        TiebaPageCache.postDidRevalidate(scope: scope)
      }
    }
  }

  private static func fetchRawPageData(
    forumName: String,
    page: Int,
    sortType: Int,
    isGood: Bool,
    classifyId: String?
  ) async throws -> Data {
    let encodedKw = urlEncoded(forumName)
    // 业务语义合并键：首屏/翻页/SWR 回源/预热拉同一吧同一页时合并在途，
    // 不受 commonRequest 毫秒时间戳影响（否则 body 哈希必不同、合并率 0）。
    // 带上缓存代际：点赞后重新拉的这一页，不能并到点赞前就在途的请求上，拿回旧状态。
    let coalescingKey = "forumpage|\(encodedKw)|\(page)|\(sortType)|\(isGood ? "good" : "all")|\(classifyId ?? "")"
      + "|\(TiebaPageCache.shared.invalidationMark)"
    return try await TiebaForumAPI.protoPost(
      path: "/c/f/frs/page",
      cmd: "301001&format=protobuf",
      extraHeaders: ["forum_name": encodedKw],
      // ⚠️ 必须用旧版本号：声明 ≥ 20.0 时服务端对部分吧（deepseek/steam 等）返回的
      // 响应**不含 thread_list**，列表整屏空白（2026-09-18 逐版本实探，见
      // TiebaForumAPI.forumListClientVersion 的注释）。
      clientVersion: TiebaForumAPI.forumListClientVersion,
      coalescingKey: coalescingKey
    ) { common in
      var request = Tieba_FrsPage_FrsPageRequestData()
      request.common = common
      request.kw = encodedKw
      request.pn = Int32(page)
      // rn = 服务端**最多**返回多少楼；rnNeed = 至少需要多少（官方客户端 90/30，
      // 沿用同一组取值）。首屏只需要铺满一屏（~6 条）+ 一段滚动缓冲，90 对首屏
      // 是纯浪费（多传输 + 多解码，弱网下直接反映在"进吧要等"）——所以第 1 页
      // 砍到 45，翻页仍是 90（深度滚动不多发请求）。
      // rnNeed 不动：响应缺 page 字段时 hasMore 的兜底判据是 threads.count >= 20，
      // 把它降到 20 会让"刚好 20 条"的边界误判成没有更多。
      request.rn = page == 1 ? 45 : 90
      request.rnNeed = 30
      request.qType = 2
      request.sortType = Int32(sortType)
      request.stType = "recom_flist"
      request.withGroup = 1
      request.loadType = page == 1 ? 1 : 2
      request.isGood = isGood ? 1 : 0
      request.cid = Int32(classifyId ?? "") ?? 0
      request.scrW = 1170
      request.scrH = 2532
      request.scrDip = 3
      request.callFrom = 0
      var wrapper = Tieba_FrsPage_FrsPageRequest()
      wrapper.data = request
      return wrapper
    }
  }

  /// `cachedAt`：数据来自缓存时传写入时间（毫秒）。
  private static func decodePageData(
    _ data: Data,
    page: Int,
    forumName: String,
    cachedAt: Int64? = nil
  ) async throws -> TiebaForumFeedPage {
    let started = DispatchTime.now().uptimeNanoseconds
    let result = try await Task.detached(priority: .userInitiated) { () throws -> TiebaForumFeedPage in
      var decoded = try TiebaForumAPI.decodeFrsPageTyped(
        data: data,
        page: page,
        forumName: forumName
      )
      if var card = decoded.page.card {
        // 隔天的缓存里签到位是昨天的，会挡住今天的签到。先清掉，当天签过的再由下面补上。
        if let cachedAt, !isSignDayCurrent(cachedAt) { card.isSignIn = false }
        card.signDay = TiebaFollowedForums.today()
        applyFollowedCacheFallback(
          to: &card,
          rawUserLevel: decoded.rawUserLevel
        )
        decoded.page.card = card
      }
      return decoded.page
    }.value
    TiebaPageCache.debugDidDecode(kind: .forum, pageKey: forumName, started: started)
    return result
  }

  // MARK: - 关注 / 取消关注

  static func like(forumId: String, forumName: String, tbs: String) async throws -> TiebaForumLikeResult {
    guard !tbs.isEmpty else {
      throw TiebaForumAPIError.api(code: 400, message: "缺少 tbs，无法关注贴吧")
    }
    let body = try await postForm(
      path: "/c/c/forum/like",
      fields: ["fid": forumId, "kw": forumName, "tbs": tbs],
      requestId: "native-forum-like"
    )
    try TiebaViewModelMapper.assertProtoSuccess(body)
    guard let info = body["info"] as? [String: Any] else { return TiebaForumLikeResult() }
    func int(_ keys: String...) -> Int? {
      for key in keys {
        if let value = TiebaSimpleRowParser.double(info[key]) { return Int(value) }
      }
      return nil
    }
    return TiebaForumLikeResult(
      memberSum: int("member_sum", "memberSum"),
      levelId: int("level_id", "levelId"),
      levelName: TiebaSimpleRowParser.nonEmpty(info["level_name"] ?? info["levelName"]),
      curScore: int("cur_score", "curScore"),
      levelupScore: int("levelup_score", "levelUpScore")
    )
  }

  static func unlike(forumId: String, forumName: String, tbs: String) async throws {
    guard !tbs.isEmpty else {
      throw TiebaForumAPIError.api(code: 400, message: "缺少 tbs，无法取消关注贴吧")
    }
    let body = try await postForm(
      path: "/c/c/forum/unfavolike",
      fields: ["fid": forumId, "kw": forumName, "tbs": tbs],
      requestId: "native-forum-unlike"
    )
    try TiebaViewModelMapper.assertProtoSuccess(body)
  }

  // MARK: - 签到

  static func sign(forumName: String, tbs: String, forumId: String) async throws -> TiebaSignSummary.Outcome {
    guard !tbs.isEmpty else {
      throw TiebaForumAPIError.api(code: 400, message: "缺少 tbs，无法签到")
    }
    var fields = ["kw": forumName, "tbs": tbs]
    if !forumId.isEmpty { fields["fid"] = forumId }
    let body = try await postForm(
      path: "/c/c/forum/sign",
      fields: fields,
      requestId: "native-forum-sign"
    )
    for object in [body, body["data"] as? [String: Any] ?? [:]] {
      // 错误码不是数字时是 NaN，只能用 exactly 转换。「已签过」留给下面统一判断。
      if let error = TiebaViewModelMapper.getTiebaError(object),
        !TiebaSignSummary.isAlreadySigned(Int(exactly: error.code))
      {
        throw error
      }
    }
    return try TiebaSignSummary.singleOutcome(body)
  }

  // MARK: - 已关注吧缓存兜底

  /// 签到按北京时间换日，与 `TiebaFollowedForums.today()` 同一口径。
  private static func isSignDayCurrent(_ milliseconds: Int64) -> Bool {
    let formatter = TiebaDateFormats.fixed(
      "yyyy-MM-dd", timeZone: TimeZone(identifier: "Asia/Shanghai") ?? .current)
    let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    return formatter.string(from: date) == TiebaFollowedForums.today()
  }

  /// 关注列表写进同一 KV 表（followed_forums_cache_v1，TTL 24h）。
  /// 只补服务端没下发的等级，签到态取并集。关注态不补：is_like 没有「缺失」这一档，0 就是没关注，
  /// 拿缓存补会把刚取消的关注又显示回来。
  private static func applyFollowedCacheFallback(
    to card: inout TiebaForumCard,
    rawUserLevel: Int?
  ) {
    guard !card.forumId.isEmpty,
      let raw = TiebaKvStore.shared.get(key: "followed_forums_cache_v1"),
      let data = raw.data(using: .utf8),
      let cache = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let forums = cache["forums"] as? [[String: Any]]
    else { return }
    let expiresAt = TiebaSimpleRowParser.double(cache["expiresAt"]) ?? 0
    guard expiresAt > Date().timeIntervalSince1970 * 1000 else { return }
    // 签到态只信当天：缓存里的 isSign 属于被缓存的那一天，跨天兜底会把吧页头钉在
    // 「今天已经签到过了」并拦掉签到按钮（用户 2026-09-15 报）。等级兜底照旧。
    let signFallbackTrusted =
      (TiebaSimpleRowParser.string(cache["day"]) ?? "") == TiebaFollowedForums.today()
    guard let entry = forums.first(where: {
      TiebaSimpleRowParser.string($0["forumId"]) == card.forumId
    }) else { return }

    let levelKnown = rawUserLevel != nil
    let entryLevel = Int(TiebaSimpleRowParser.double(entry["levelId"]) ?? 0)
    if !levelKnown, card.levelId == 0, entryLevel > 0 {
      card.levelId = entryLevel
      if card.levelName.isEmpty {
        card.levelName = TiebaSimpleRowParser.string(entry["levelName"]) ?? ""
      }
    }
    if signFallbackTrusted, !card.isSignIn, TiebaSimpleRowParser.bool(entry["isSign"]) == true {
      card.isSignIn = true
      card.contSignNum = Int(TiebaSimpleRowParser.double(entry["signCount"]) ?? 0)
    }
  }

  // MARK: - 传输

  /// 签名 JSON 表单（common params + sign）。
  private static func postForm(
    path: String,
    fields: [String: String],
    requestId: String
  ) async throws -> [String: Any] {
    try await TiebaNativeClient.shared.postForm(
      urlString: "https://c.tieba.baidu.com\(path)",
      fields: fields,
      includeCommon: true,
      includeSign: true,
      requestId: "\(requestId)-\(UUID().uuidString)",
      timeout: 15
    )
  }

  /// URL 编码等价集合（unreserved + 不转义的 `!*'()`）。
  private static func urlEncoded(_ value: String) -> String {
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
    )
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }
}
