// TiebaSettingsBackup —— 设置备份与恢复（文件格式 + 导出 / 导入）
//
// 用户 2026-12-10：「加上设置备份与恢复功能」。设计参考 Rone89/cilicili（GPL-3.0）的
// SettingsBackupService：带版本号的 JSON 归档、按键名过滤、导入时逐项校验。cilicili 是
// SwiftUI + UserDefaults，这里按本仓的存储（TiebaKvStore）重写，没有复制它的代码。
//
// 备份里有什么：偏好（主题、字号、首页与看帖的各项开关、过滤门槛、屏蔽的吧）、屏蔽词、
// 屏蔽用户、反感吧。没有什么：登录凭据、账号列表、设备标识、浏览 / 搜索记录、缓存。
//
// 进出都过同一道校验（classify）：
//   ① 白名单：只认下面列出的四个键前缀；
//   ② 偏好键再过一道黑名单：键名里出现 bduss / cookie / token … 的一律跳过。登录凭据存在
//      Keychain 和登录副本里，本来就不在这几个前缀下；这道闸防的是以后有人把敏感值写进偏好；
//   ③ 值的类型：偏好必须是 JSON 的布尔 / 数字 / 字符串 / 对象 / 数组，数字要在合理范围内，
//      导入时还要和这台手机上同名键现有的类型一致；屏蔽词、屏蔽用户、反感吧必须能解成各自的
//      结构，且键名和内容里的 id 逐字节对得上；导入的正则屏蔽词要能编译、不能是嵌套量词。
// 导入的文件是外来输入：最多只读 4 MB，不合格的项跳过并计数，不整份拒绝。
import Foundation

struct TiebaSettingsBackupArchive: Codable, Equatable, Sendable {
  static let formatID = "tieba-settings-backup"
  static let currentSchemaVersion = 1

  let format: String
  let schemaVersion: Int
  let exportedAt: Date
  let appVersion: String
  /// KV 键 → KV 值（值是各自的 JSON 文本，原样保存）。
  let entries: [String: String]
}

enum TiebaSettingsBackupError: LocalizedError, Equatable {
  case tooLarge
  case notABackup
  case unsupportedVersion(Int)
  case nothingToExport
  case nothingToImport

  var errorDescription: String? {
    switch self {
    case .tooLarge: return "文件太大，不像是设置备份。"
    case .notABackup: return "这不是 Tieba 的设置备份文件。"
    case .unsupportedVersion(let version):
      return "备份格式版本（v\(version)）比当前 App 新，请先更新 App 再导入。"
    case .nothingToExport: return "现在还没有可以导出的内容（设置都还是默认值）。"
    case .nothingToImport: return "备份文件里没有可以恢复的内容，或者这台手机上都已经有了。"
    }
  }
}

enum TiebaSettingsBackup {
  /// 导出 / 导入内容的分类计数（界面文案用）。
  struct Summary: Equatable, Sendable {
    var preferences = 0
    var blockedWords = 0
    var blockedUsers = 0
    var dislikedForums = 0
    /// 因为键或值不合格、或者屏蔽词重复而跳过的项数。
    var skipped = 0

    var total: Int { preferences + blockedWords + blockedUsers + dislikedForums }

    /// 例：「86 项设置、12 个屏蔽词、3 个屏蔽用户」。全空时返回「没有可备份的内容」。
    var text: String {
      var parts: [String] = []
      if preferences > 0 { parts.append("\(preferences) 项设置") }
      if blockedWords > 0 { parts.append("\(blockedWords) 个屏蔽词") }
      if blockedUsers > 0 { parts.append("\(blockedUsers) 个屏蔽用户") }
      if dislikedForums > 0 { parts.append("\(dislikedForums) 个反感吧") }
      return parts.isEmpty ? "没有可备份的内容" : parts.joined(separator: "、")
    }
  }

  private enum Category {
    case preference, blockedWord, blockedUser, dislikedForum
  }

  private enum ValueKind {
    case bool, number, string, container
  }

  /// 一项过了校验之后的归类；kind 只有偏好有，word 只有屏蔽词有。
  private struct Classified {
    let category: Category
    let kind: ValueKind?
    var word: TiebaBlockedWord? = nil
  }

  private static let preferencePrefix = "tiebalite_preferences:"
  private static let categories: [(prefix: String, category: Category)] = [
    (preferencePrefix, .preference),
    ("@tiebalite:blocked_word:", .blockedWord),
    ("@tiebalite:blocked_user:", .blockedUser),
    ("@tiebalite:dislike_forum:", .dislikedForum),
  ]

  /// 偏好键名（小写）里出现这些词就不进备份、也不从备份写回。
  /// 只查偏好：屏蔽词这几类的键名来自用户内容（id），不能拿词表去卡。
  private static let forbiddenTokens = [
    "bduss", "stoken", "ptoken", "cookie", "token", "password", "passwd", "secret",
    "credential", "session", "cuid", "client_id", "clientid", "baiduid",
  ]

  /// 外来文件的上限：正常的备份只有几十 KB。
  static let maxFileBytes = 4 * 1024 * 1024
  private static let maxEntries = 20_000
  private static let maxKeyBytes = 512
  private static let maxValueBytes = 256 * 1024
  private static let maxKeywordLength = 500

  /// 数字偏好的合理范围。不设界的话，一个 1e30 就能让启动时的 Int(天数)、
  /// Int(MB × 1024 × 1024) 换算溢出崩溃——而且每次启动都崩，用户进不了设置页改回来。
  private static let numberRanges: [String: ClosedRange<Double>] = [
    "cacheMaxSizeMb": 0...100_000,
    "cacheAutoCleanDays": 0...3_650,
    "notificationPollMinutes": 1...1_440,
  ]
  /// 没单独登记的数字键的兜底范围（Int 换算、再乘几个量级都不会溢出）。
  /// 要容得下「上次同步时间」这类以秒计的时间戳。
  private static let defaultNumberRange: ClosedRange<Double> = -1e12...1e12

  // MARK: - 导出

  static func makeArchive(now: Date = Date()) -> TiebaSettingsBackupArchive {
    var entries: [String: String] = [:]
    for item in categories {
      for (key, value) in TiebaKvStore.shared.scan(prefix: item.prefix)
      where classify(key: key, value: value, forImport: false) != nil {
        entries[key] = value
      }
    }
    return TiebaSettingsBackupArchive(
      format: TiebaSettingsBackupArchive.formatID,
      schemaVersion: TiebaSettingsBackupArchive.currentSchemaVersion,
      exportedAt: now,
      appVersion: TiebaReleaseAPI.currentVersion(),
      entries: entries
    )
  }

  static func encode(_ archive: TiebaSettingsBackupArchive) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(archive)
  }

  /// 导出成临时文件，返回文件地址（交给系统分享面板「存储到文件」）。
  static func writeExportFile(now: Date = Date()) throws -> (url: URL, summary: Summary) {
    let archive = makeArchive(now: now)
    let summary = exportSummary(archive)
    guard summary.total > 0 else { throw TiebaSettingsBackupError.nothingToExport }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmm"
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("SettingsBackup", isDirectory: true)
    // 只留最新一份：临时目录里不堆历史备份。
    try? FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(
      "Tieba-settings-\(formatter.string(from: now)).json", isDirectory: false)
    try encode(archive).write(to: url, options: [.atomic])
    return (url, summary)
  }

  // MARK: - 导入

  /// 读外来文件：最多读「上限 + 1」字节，多出来的那一个字节用来判超限（不依赖文件自报的大小）。
  static func readArchive(at url: URL) throws -> TiebaSettingsBackupArchive {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
    return try decode(data)
  }

  static func decode(_ data: Data) throws -> TiebaSettingsBackupArchive {
    guard data.count <= maxFileBytes else { throw TiebaSettingsBackupError.tooLarge }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let archive = try? decoder.decode(TiebaSettingsBackupArchive.self, from: data),
      archive.format == TiebaSettingsBackupArchive.formatID,
      archive.schemaVersion >= 1
    else { throw TiebaSettingsBackupError.notABackup }
    guard archive.schemaVersion <= TiebaSettingsBackupArchive.currentSchemaVersion else {
      throw TiebaSettingsBackupError.unsupportedVersion(archive.schemaVersion)
    }
    return archive
  }

  /// 这份备份里能恢复的内容（导入前给用户确认用；不写任何东西）。
  static func summarize(_ archive: TiebaSettingsBackupArchive) -> Summary {
    accept(archive, forImport: true).summary
  }

  /// 刚导出的这份里有什么（导出页显示用）。
  static func exportSummary(_ archive: TiebaSettingsBackupArchive) -> Summary {
    accept(archive, forImport: false).summary
  }

  /// 写回：同名的键覆盖，备份里没有的键不动（不会删掉现有的屏蔽词）。
  /// 一个事务：要么全进，要么全不进。
  @MainActor
  @discardableResult
  static func apply(_ archive: TiebaSettingsBackupArchive) throws -> Summary {
    let accepted = accept(archive, forImport: true)
    guard accepted.summary.total > 0 else { throw TiebaSettingsBackupError.nothingToImport }
    try TiebaKvStore.shared.batchWrite(accepted.writes)

    // 这里是绕过 TiebaPreferenceSnapshot.store 直写的：各处的内存副本要自己作废
    // （invalidateCache 会顺带重解析字号与列表外观），再按键广播一遍，在屏的页面就地刷新。
    // 主题这类只在启动时读一次的，重开 App 生效。
    TiebaPreferenceSnapshot.invalidateCache()
    TiebaBlockStore.clearMemoryCache()
    for key in accepted.preferenceKeys { TiebaPreferenceChange.post(key) }
    // 触感总开关除了偏好还有引擎状态，和设置页里拨开关做同样的事。
    if accepted.preferenceKeys.contains("hapticFeedback") {
      let enabled = TiebaPreferences.bool("hapticFeedback", default: true)
      TiebaChrome.setHapticChromeHapticsEnabled(enabled)
      if enabled { TiebaHaptics.warmUp() } else { TiebaHaptics.shutdown() }
    }
    return accepted.summary
  }

  // MARK: - 校验

  private struct Accepted {
    var writes: [(key: String, value: String?)] = []
    /// 不带前缀的偏好键（写完后逐个广播）。
    var preferenceKeys: [String] = []
    var summary = Summary()
  }

  /// 逐项过校验。summarize 与 apply 共用，确认框里的数字和实际写入的一定一致。
  private static func accept(_ archive: TiebaSettingsBackupArchive, forImport: Bool) -> Accepted {
    var accepted = Accepted()
    // 词 → 占用它的 id。屏蔽词的键是添加时的时间戳，同一个词在两台手机上键不同：
    // 照键写回会多出一行，删掉一行后仍在屏蔽。所以和手动添加一样按词去重。
    var wordOwners: [String: String] = [:]
    if forImport {
      for word in TiebaBlockStore.words() { wordOwners[word.keyword] = word.id }
    }
    // 按键排序：超出条数上限时丢掉哪些是确定的。
    for key in archive.entries.keys.sorted() {
      guard accepted.writes.count < maxEntries,
        let value = archive.entries[key],
        let item = classify(key: key, value: value, forImport: forImport),
        !forImport || matchesStoredKind(key: key, kind: item.kind)
      else {
        accepted.summary.skipped += 1
        continue
      }
      if forImport, let word = item.word {
        if let owner = wordOwners[word.keyword], owner != word.id {
          accepted.summary.skipped += 1
          continue
        }
        wordOwners[word.keyword] = word.id
      }
      accepted.writes.append((key: key, value: Optional(value)))
      switch item.category {
      case .preference:
        accepted.summary.preferences += 1
        accepted.preferenceKeys.append(String(key.dropFirst(preferencePrefix.count)))
      case .blockedWord: accepted.summary.blockedWords += 1
      case .blockedUser: accepted.summary.blockedUsers += 1
      case .dislikedForum: accepted.summary.dislikedForums += 1
      }
    }
    return accepted
  }

  /// 键和值都合格 → 它属于哪一类（偏好再带上值的 JSON 类型）；否则 nil。
  /// forImport：外来文件多查一道正则屏蔽词（自己手机上已有的照原样导出）。
  private static func classify(key: String, value: String, forImport: Bool) -> Classified? {
    guard key.utf8.count <= maxKeyBytes, value.utf8.count <= maxValueBytes,
      let match = categories.first(where: { key.hasPrefix($0.prefix) })
    else { return nil }
    let name = String(key.dropFirst(match.prefix.count))
    guard !name.isEmpty, let data = value.data(using: .utf8) else { return nil }

    switch match.category {
    case .preference:
      let lowered = name.lowercased()
      guard !forbiddenTokens.contains(where: { lowered.contains($0) }),
        let parsed = preferenceValue(of: data)
      else { return nil }
      if let number = parsed.number {
        let range = numberRanges[name] ?? defaultNumberRange
        guard number.isFinite, range.contains(number) else { return nil }
      }
      return Classified(category: .preference, kind: parsed.kind)
    case .blockedWord:
      // id 与键名按字节比：String 的 == 认 Unicode 等价，键名字节不同的话之后在界面里删不掉。
      guard let word = try? JSONDecoder().decode(TiebaBlockedWord.self, from: data),
        word.id.utf8.elementsEqual(name.utf8),
        !word.keyword.isEmpty, word.keyword.count <= maxKeywordLength
      else { return nil }
      if forImport, word.isRegex == true, !isSafeRegex(word.keyword) { return nil }
      return Classified(category: .blockedWord, kind: nil, word: word)
    case .blockedUser:
      guard let user = try? JSONDecoder().decode(TiebaBlockedUser.self, from: data),
        user.uid.utf8.elementsEqual(name.utf8)
      else { return nil }
      return Classified(category: .blockedUser, kind: nil)
    case .dislikedForum:
      guard let forum = try? JSONDecoder().decode(TiebaLocalDislikeForum.self, from: data),
        forum.forumId.utf8.elementsEqual(name.utf8)
      else { return nil }
      return Classified(category: .dislikedForum, kind: nil)
    }
  }

  /// 导入的正则屏蔽词：要能编译（界面里手动添加时也查这一条），并且不能是 (a+)+ 这类
  /// 嵌套量词——它在长文本上会回溯到卡死，而屏蔽词是每一行帖子都要过一遍的。
  private static func isSafeRegex(_ pattern: String) -> Bool {
    guard (try? NSRegularExpression(pattern: pattern)) != nil else { return false }
    let nestedQuantifier = #"\([^()]*[+*][^()]*\)[+*{]"#
    return pattern.range(of: nestedQuantifier, options: .regularExpression) == nil
  }

  private struct ParsedPreference {
    let kind: ValueKind
    /// 只有数字才有。
    var number: Double? = nil
  }

  /// 偏好值的 JSON 类型（数字顺带给出数值）；不是合法 JSON（或是 null）→ nil。
  private static func preferenceValue(of data: Data) -> ParsedPreference? {
    guard
      let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    else { return nil }
    if let number = object as? NSNumber {
      if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() {
        return ParsedPreference(kind: .bool)
      }
      return ParsedPreference(kind: .number, number: number.doubleValue)
    }
    if object is NSString { return ParsedPreference(kind: .string) }
    if object is [String: Any] || object is [Any] { return ParsedPreference(kind: .container) }
    return nil
  }

  /// 导入的偏好值要和这台手机上同名键现有值的类型一致（开关不能被写成字符串）。
  /// 手机上还没有这个键、或现有值本身解不出类型 → 放行。
  private static func matchesStoredKind(key: String, kind: ValueKind?) -> Bool {
    guard let kind else { return true }
    guard let stored = TiebaKvStore.shared.get(key: key),
      let storedValue = preferenceValue(of: Data(stored.utf8))
    else { return true }
    return storedValue.kind == kind
  }
}
