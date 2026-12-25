import Foundation

/// 接口返回的 HTML 片段转成纯文本：去标签、还原转义符、合并空白。
enum TiebaHTMLText {
  /// 正文没有标签时同样要还原转义符，否则引号会显示成 `&quot;`。
  static func plain(_ html: String) -> String {
    var text = html
    if text.contains("<") {
      for raw in ["script", "style"] {
        text = text.replacingOccurrences(
          of: "<\(raw)[^>]*>[\\s\\S]*?</\(raw)>",
          with: " ",
          options: [.regularExpression, .caseInsensitive]
        )
      }
      text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    }
    return decodeEntities(text)
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 从左到右只还原一遍：`&amp;lt;` 得到 `&lt;`，不会再变成 `<`。认不出的原样保留。
  static func decodeEntities(_ text: String) -> String {
    guard text.contains("&") else { return text }
    var result = ""
    var rest = text[...]
    while let start = rest.firstIndex(of: "&") {
      result += rest[..<start]
      let nameStart = rest.index(after: start)
      if let end = rest[start...].prefix(maxEntityLength).firstIndex(of: ";"),
        let decoded = decodedEntity(rest[nameStart..<end]) {
        result += decoded
        rest = rest[rest.index(after: end)...]
      } else {
        result += "&"
        rest = rest[nameStart...]
      }
    }
    result += rest
    return result
  }

  /// 含开头的 `&` 和结尾的 `;`。
  private static let maxEntityLength = 12

  private static let namedEntities = [
    "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
    "hellip": "…", "mdash": "—", "ldquo": "“", "rdquo": "”", "middot": "·", "copy": "©",
  ]

  private static func decodedEntity(_ name: Substring) -> String? {
    guard name.hasPrefix("#") else { return namedEntities[name.lowercased()] }
    let digits = name.dropFirst()
    let isHex = digits.hasPrefix("x") || digits.hasPrefix("X")
    let code = isHex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
    // 控制字符不还原，换行和制表符除外。
    guard let code, code >= 0x20 || [0x09, 0x0A, 0x0D].contains(code),
      let scalar = Unicode.Scalar(code) else { return nil }
    return String(Character(scalar))
  }
}
