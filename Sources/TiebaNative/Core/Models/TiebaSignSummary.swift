import CoreFoundation
import Foundation

/// 关注列表中的已签数和本轮实际提交数使用不同的分母。1101 只补齐今日勾号。
struct TiebaSignSummary {
  enum Outcome: Equatable {
    case signed(exp: Int)
    case alreadySigned
    case failed

    init(code: Int?, exp: Int) {
      switch code {
      case 0: self = .signed(exp: max(0, exp))
      case 1101: self = .alreadySigned
      default: self = .failed
      }
    }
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

  /// 仅接受本批请求中的吧。遗漏的 ID 走原有单吧补签，缺失或非法状态码不能按 0 处理。
  static func batchResults(_ rows: [[String: Any]], requested: [String]) -> [String: Outcome] {
    let expected = Set(requested)
    var results: [String: Outcome] = [:]
    for row in rows {
      guard let id = scalar(row["forum_id"]) ?? scalar(row["forumId"]),
        expected.contains(id), results[id] == nil
      else { continue }
      let code = scalar(row["error_code"] ?? row["errorCode"]).flatMap { Int($0) }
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
