import CoreFoundation
import Foundation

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

struct TiebaForumListCache {
  let expiresAt: Date
  var forums: [TiebaForumInfo]
  var day: String

  // 勾号只属于当天，补签也不能延长名单本身的有效期。
  @discardableResult
  mutating func mergeSigns(_ signed: Set<String>, on today: String) -> Bool {
    let sameDay = day == today
    var changed = !sameDay
    for index in forums.indices {
      let isSign = (sameDay && forums[index].isSign) || signed.contains(forums[index].forumId)
      if forums[index].isSign != isSign {
        forums[index].isSign = isSign
        changed = true
      }
    }
    day = today
    return changed
  }
}

/// 一轮签到只属于发起它的账号和当天。切出再切回同一账号时，代次也会变化。
struct TiebaSignRun: Sendable {
  let uid: String
  let generation: UInt
  let day: String
  let background: Bool

  func matches(uid: String, generation: UInt, day: String) -> Bool {
    self.uid == uid && self.generation == generation && self.day == day
  }

  enum TokenSource: Equatable {
    case existing, renew, unavailable
  }

  func tokenSource(hasToken: Bool) -> TokenSource {
    if hasToken { return .existing }
    return background ? .unavailable : .renew
  }
}

/// 关注列表中的已签数和本轮实际提交数使用不同的分母。已签过的吧只补齐今日勾号。
struct TiebaSignSummary {
  enum Outcome: Equatable {
    case signed(exp: Int)
    case alreadySigned
    case failed

    init(code: Int?, exp: Int) {
      if code == 0 {
        self = .signed(exp: max(0, exp))
      } else {
        self = TiebaSignSummary.isAlreadySigned(code) ? .alreadySigned : .failed
      }
    }
  }

  /// 批量接口顶层报错。和「返回里漏了几个吧」不同，不能当成空结果。
  struct BatchError: LocalizedError, Equatable {
    let code: Int?
    let message: String
    var errorDescription: String? { message.isEmpty ? "官方批量签到没有返回结果" : message }
  }

  enum RequestFailure: Equatable {
    case retryIndividually
    case interrupted
    case other

    static func classify(_ error: Error) -> Self {
      if error is CancellationError { return .interrupted }
      // JSONSerialization 遇到非 JSON 正文会直接抛 CocoaError，走不到字典类型检查。
      if error is BatchError || (error as? CocoaError)?.code == .propertyListReadCorrupt {
        return .retryIndividually
      }
      if let error = error as? URLError {
        switch error.code {
        // 慢速签到间隔长，服务器常会先断开空闲连接。手机还有网时这只算一次失败，真断网由调用方先判断。
        case .timedOut, .networkConnectionLost, .cannotConnectToHost:
          return .retryIndividually
        case .cancelled, .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed,
          .internationalRoamingOff, .callIsActive:
          return .interrupted
        default:
          break
        }
      }
      return .other
    }
  }

  /// 服务端用两个码表示「今天已经签过」：单吧签到返回 160002，旧接口返回 1101。
  static func isAlreadySigned(_ code: Int?) -> Bool {
    code == 1101 || code == 160002
  }

  let total: Int
  let targetCount: Int
  private(set) var pendingIDs: Set<String>
  private(set) var signedIDs: [String] = []
  private(set) var newlySigned = 0
  private(set) var exp = 0

  init(total: Int, targets: [String]) {
    self.total = total
    pendingIDs = Set(targets)
    targetCount = pendingIDs.count
  }

  var done: Int { targetCount - pendingIDs.count }
  var failed: Int { done - signedIDs.count }
  var signedToday: Int { total - targetCount + signedIDs.count }
  var allSigned: Bool { total > 0 && signedToday == total }

  // JSON 布尔值桥接到 NSNumber 后会变成 0 或 1，不能当作状态码或吧 ID。
  private static func scalar(_ value: Any?) -> String? {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
    return TiebaJSON.stringValue(value)
  }

  /// null 和空串都等于没带错误码。
  private static func present(_ value: Any?) -> Any? {
    if value is NSNull || (value as? String)?.isEmpty == true { return nil }
    return value
  }

  /// 同一份返回可能在几个字段里各带一个错误码，全部收齐再判断。没有报错时返回 nil。
  /// 「已签过」和别的错误同时出现时以别的错误为准，不能当成签上了。
  private static func reportedError(in objects: [[String: Any]]) -> BatchError? {
    var errors: [BatchError] = []
    for object in objects {
      let nested = object["error"] as? [String: Any]
      let message = scalar(object["error_msg"]) ?? ""
      let nestedMessage = scalar(nested?["usermsg"]) ?? scalar(nested?["errmsg"]) ?? ""
      let codes: [(value: Any?, message: String)] = [
        (object["error_code"], message), (object["errorCode"], message),
        (object["errno"], message), (object["err_code"], message),
        (nested?["errno"], nestedMessage), (nested?["err_no"], nestedMessage),
        (nested?["error_code"], nestedMessage), (nested?["errorCode"], nestedMessage),
      ]
      for item in codes {
        guard let raw = present(item.value) else { continue }
        let code = scalar(raw).flatMap { Int($0) }
        if code != 0 { errors.append(BatchError(code: code, message: item.message)) }
      }
      // code 字段和别处口径一致，0 和 1 都是成功。
      if let raw = present(object["code"]) {
        let code = scalar(raw).flatMap { Int($0) }
        if code != 0, code != 1 { errors.append(BatchError(code: code, message: message)) }
      }
    }
    return errors.first { !isAlreadySigned($0.code) } ?? errors.first
  }

  /// 批量签到的结果列表在 info，旧返回在 sign_list。顶层报错或两者都没有时抛错。
  static func batchRows(_ response: [String: Any]) throws -> [[String: Any]] {
    if let error = reportedError(in: [response]) { throw error }
    guard let rows = (response["info"] ?? response["sign_list"]) as? [[String: Any]] else {
      throw BatchError(code: nil, message: "")
    }
    return rows
  }

  /// 单吧签到的返回。没报错不等于签上了：要有成功码或已签标记，空返回按失败抛错。
  /// 签到资料在顶层 user_info，旧返回包在 data 里。
  static func singleOutcome(_ response: [String: Any]) throws -> Outcome {
    let bodies = [response, response["data"] as? [String: Any] ?? [:]]
    if let error = reportedError(in: bodies) {
      guard isAlreadySigned(error.code) else { throw error }
      return .alreadySigned
    }
    let users = bodies.compactMap { ($0["user_info"] ?? $0["userInfo"]) as? [String: Any] }
    // 字段在但不是明确的 1（包括布尔值）按没签上算，只有没带这个字段才看成功码。
    let flags = users.compactMap { present($0["is_sign_in"] ?? $0["isSignIn"]) }.map { scalar($0) }
    let hasSuccessCode = bodies.contains { scalar($0["error_code"]).flatMap { Int($0) } == 0 }
    guard flags.allSatisfy({ $0 == "1" }), !flags.isEmpty || hasSuccessCode else {
      throw BatchError(code: nil, message: "服务器没有确认签到结果")
    }
    let earned = bodies.compactMap { points($0["exp"]) }
      + users.compactMap { points($0["sign_bonus_point"] ?? $0["signBonusPoint"]) }
    return .signed(exp: earned.first { $0 > 0 } ?? 0)
  }

  private static func points(_ value: Any?) -> Int? {
    scalar(value).flatMap { Double($0) }.flatMap { Int(exactly: $0.rounded()) }
  }

  /// 仅接受本批请求中的吧。遗漏的 ID 走原有单吧补签，缺失或非法状态码不能按 0 处理。
  /// info 的行用 signed 表示成功，不带本次经验。没签上的不在这里判失败，补签会给出准确原因。
  static func batchResults(_ rows: [[String: Any]], requested: [String]) -> [String: Outcome] {
    let expected = Set(requested)
    var results: [String: Outcome] = [:]
    for row in rows {
      guard let id = scalar(row["forum_id"]) ?? scalar(row["forumId"]),
        expected.contains(id), results[id] == nil
      else { continue }
      let error = reportedError(in: [row])
      if let signed = row["signed"] {
        // 标记和错误码互相矛盾时不算签上，留给单吧补签确认。
        if let error {
          if isAlreadySigned(error.code) { results[id] = .alreadySigned }
        } else if scalar(signed) == "1" {
          results[id] = .signed(exp: 0)
        }
        continue
      }
      let code = scalar(row["error_code"] ?? row["errorCode"]).flatMap { Int($0) }
      // 同上，几个错误码对不上时也留给单吧补签。
      if let error, error.code != code { continue }
      results[id] = Outcome(code: code, exp: TiebaJSON.int(row, "exp") ?? 0)
    }
    return results
  }

  mutating func record(_ outcome: Outcome, for id: String) {
    guard pendingIDs.remove(id) != nil else { return }
    switch outcome {
    case .signed(let points):
      signedIDs.append(id)
      newlySigned += 1
      if points > 0, points <= Int.max - exp { exp += points }
    case .alreadySigned:
      signedIDs.append(id)
    case .failed:
      break
    }
  }

  var title: String {
    if total == 0 { return "暂无签到数据" }
    if !pendingIDs.isEmpty { return "签到未完成" }
    if failed > 0 { return signedIDs.isEmpty ? "签到失败" : "部分签到失败" }
    return newlySigned > 0 ? "签到完成" : "今日已全部签到"
  }

  var todayText: String {
    total > 0 ? "今日已签 \(signedToday)/\(total) 个吧" : "未获取到关注的吧"
  }

  var resultText: String {
    var text = todayText
    if newlySigned > 0 { text += "，本次新签 \(newlySigned) 个" }
    if failed > 0 { text += "，失败 \(failed) 个" }
    if !pendingIDs.isEmpty { text += "，未处理 \(pendingIDs.count) 个" }
    if exp > 0 { text += "，+\(exp) 经验" }
    return text
  }
}
