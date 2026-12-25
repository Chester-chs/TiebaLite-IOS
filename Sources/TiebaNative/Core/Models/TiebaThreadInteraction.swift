import Foundation

/// 同一账号切走再切回来也是新的一轮。资料回填不换代。
struct TiebaInteractionAccount: Equatable, Sendable {
  private(set) var uid: String
  private(set) var epoch = 0

  init(uid: String) { self.uid = uid }

  func matches(_ current: Self, activeUid: String) -> Bool {
    self == current && uid == activeUid
  }

  mutating func reset(uid next: String) {
    uid = next
    epoch += 1
  }

  @discardableResult
  mutating func update(uid next: String) -> Bool {
    guard uid != next else { return false }
    reset(uid: next)
    return true
  }
}

/// 把“这份总数里有没有我”固定在读取时。显示值不能再当成下一次加减的基数。
struct TiebaLikeReading: Sendable {
  let total: Double
  var includesMe: Bool?

  mutating func firstChange(to liked: Bool) {
    if includesMe == nil { includesMe = !liked }
  }

  func count(showing liked: Bool) -> Double {
    guard let includesMe, includesMe != liked else { return total }
    return max(0, total + (liked ? 1 : -1))
  }
}

/// 预取页只原位修改同一帖，保留服务端当时给的顺序和其他行。
enum TiebaPrefetchedThreads {
  static func update<Row>(
    _ rows: inout [Row], id: String, key: KeyPath<Row, String>,
    change: (inout Row) -> Void
  ) {
    for index in rows.indices where rows[index][keyPath: key] == id {
      change(&rows[index])
    }
  }
}

/// 一个账号、帖子和动作的串行提交状态。版本由全局账本分配，供各页比较。
struct TiebaInteractionRecord: Sendable {
  var shown: Bool
  var confirmed: Bool
  var isGuess: Bool
  var changedAt: Int
  var reading: TiebaLikeReading?
  private(set) var uncertain = false
  private(set) var needsCountCheck = false
  private(set) var lastConfirmedAt = 0
  var settledAt: Int64 = 0

  init(
    shown: Bool, knowsPrior: Bool, total: Double?, version: Int,
    previous: Self?, running: Bool
  ) {
    self.shown = shown
    changedAt = version
    // 真实列表没收到猜测广播，第一次从那里点时可以给未知的原态纠偏。
    let prior = previous.flatMap { !knowsPrior || (running && !$0.isGuess) ? $0 : nil }
    confirmed = prior?.confirmed ?? !shown
    isGuess = prior?.isGuess ?? !knowsPrior
    lastConfirmedAt = previous?.lastConfirmedAt ?? 0
    if running {
      uncertain = previous?.uncertain ?? false
      needsCountCheck = prior?.needsCountCheck ?? false
    }
    if running, let prior {
      reading = prior.reading
    } else if let total {
      reading = TiebaLikeReading(total: total, includesMe: confirmed)
    }
  }

  init(confirmed: Bool, version: Int) {
    self.shown = confirmed
    self.confirmed = confirmed
    isGuess = false
    changedAt = version
    lastConfirmedAt = version
  }

  /// 中间成功也要记。下一笔失败时退到这里，不能退到连点之前。
  mutating func confirm(_ wanted: Bool, already: Bool, version: Int) {
    // 不知道原态就直接取消成功，无法判断原数含不含我；在已知未赞时收到“已赞”也要核对。
    if (isGuess && !wanted) || (already && (!isGuess || uncertain)) {
      needsCountCheck = true
      reading = nil
    } else if already && isGuess {
      reading?.includesMe = true
    }
    lastConfirmedAt = version
    confirmed = wanted
    isGuess = false
    uncertain = false
    changedAt = version
  }

  mutating func failed(unknown: Bool, version: Int) {
    uncertain = uncertain || unknown
    changedAt = version
  }

  func needsSend(superseded: Bool) -> Bool {
    superseded && (isGuess || uncertain || shown != confirmed)
  }

  /// 明确拒绝只结束乐观显示，不抹掉并行读取到的其他人的新赞数。
  func overlapsCount(since mark: Int, running: Bool) -> Bool {
    running || (!uncertain && lastConfirmedAt > mark)
  }

  func canRefresh(since mark: Int, fetchedAt: Int64, running: Bool) -> Bool {
    !running && changedAt <= mark && fetchedAt > settledAt && settledAt > 0
  }

  /// 同帖两处提交，只有等待期间真正到达目标且最终仍成立才算成功。
  func reached(_ wanted: Bool, since mark: Int) -> Bool {
    !isGuess && !uncertain && lastConfirmedAt > mark && confirmed == wanted
  }

  func overrides(_ mark: Int, running: Bool) -> Bool {
    running || changedAt > mark
  }
}

/// 首屏快照和吧缓存最长留一天。仅写已确认的布尔值，赞数仍取各行自己的基数。
struct TiebaConfirmedInteractions: Codable, Sendable {
  private struct Entry: Codable, Sendable {
    let value: Bool
    let time: Int64
  }

  init() {}

  private var entries: [String: Entry] = [:]
  private static let ttl: Int64 = 24 * 60 * 60 * 1000
  private static let limit = 512

  func value(_ key: String, fetchedAt: Int64, now: Int64) -> Bool? {
    guard let entry = entries[key], entry.time >= fetchedAt,
          entry.time <= now, entry.time > now - Self.ttl else { return nil }
    return entry.value
  }

  mutating func save(_ value: Bool, for key: String, now: Int64) {
    entries = entries.filter { $0.value.time > now - Self.ttl && $0.value.time <= now }
    if entries.count >= Self.limit, entries[key] == nil,
       let oldest = entries.min(by: { $0.value.time < $1.value.time }) {
      entries[oldest.key] = nil
    }
    entries[key] = Entry(value: value, time: now)
  }
}

/// 与 signedPost 既有的业务码语义一致。空对象、缺失状态码、相互矛盾的结果都不确认。
enum TiebaInteractionResponse {
  static func confirmed(_ result: [String: Any]) -> Bool {
    let error = result["error"] as? [String: Any] ?? [:]
    var found = false
    for (object, keys) in [(error, ["error_code", "errorCode"]),
                           (result, ["error_code", "errno", "err_code", "code", "no"])] {
      for key in keys where object[key] != nil {
        if let number = object[key] as? NSNumber, String(cString: number.objCType) == "c" {
          return false
        }
        guard let raw = TiebaJSON.string(object, key), let code = Int(raw),
              code == 0 || (key == "code" && code == 1) else { return false }
        found = true
      }
    }
    return found
  }
}
