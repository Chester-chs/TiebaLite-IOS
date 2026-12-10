// TiebaCredentialMirror —— 登录凭据的本地副本（Keychain 读不到时的后备）
//
// 为什么要有：登录状态原来只存在系统 Keychain 里。自签环境下换签名身份、换安装方式
// （比如 LiveContainer 重签后换了 Keychain 分组）时，App 自己的数据目录还在，Keychain 里的
// 条目却读不到了——表现就是「更新完又要重新登录」（用户 2026-12-10：「更新版本不会导致
// 登陆失效」）。这里在 App 自己的 Application Support 里再存一份，Keychain 读不到时用它恢复。
//
// 安全边界：
//   - 文件保护档 = completeUntilFirstUserAuthentication（与 Keychain 条目的
//     AfterFirstUnlockThisDeviceOnly 同档：开机首次解锁前读不出来，之后后台任务可读）；
//   - 排除出 iCloud / 电脑备份（isExcludedFromBackup），不随备份离开这台手机；
//   - 用户可以在「设置 → 设置备份与恢复」里关掉，关掉即删除副本文件；
//   - 退出登录 / 清除全部数据走的是 TiebaKeychain.delete 与快照的 deleteKeychain，
//     两处都会同步删副本，不会留下"已退出却还能恢复"的凭据；
//   - 日志只记错误码：键名里带用户 uid，值是凭据，都不进日志。
//
// 它不是加密保险箱：能读到 App 沙盒文件的环境（越狱、同一个 LiveContainer 里的其他 App）
// 同样能读到它。代价与收益已向用户说明并由用户确认。
//
// 参考：Rone89/cilicili（GPL-3.0）的 KeychainStore 用 UserDefaults 做同样的后备；这里按
// 本仓的存取路径重写，并改用带文件保护档的独立文件（UserDefaults 的 plist 没有这层保护选项）。
import Foundation
import os

enum TiebaCredentialMirror {
  /// 偏好键：是否保留登录副本（默认开）。
  static let preferenceKey = "keepLoginMirror"
  /// 冷启动会话快照（TiebaBackgroundSnapshot）在副本里的键；值 = Keychain payload 的 base64。
  static let snapshotKey = "snapshot.payload"

  private struct Stored: Codable {
    var version = 1
    var entries: [String: String] = [:]
  }

  private struct State {
    var loaded = false
    var entries: [String: String] = [:]
  }

  /// 文件读写都在这把锁里做：操作很少（登录、切号、刷新 tbs），文件只有几 KB。
  private static let state = TiebaMutex(State())
  private static let log = Logger(subsystem: "com.tiebalite.app", category: "credential-mirror")

  static var isEnabled: Bool { TiebaPreferences.bool(preferenceKey, default: true) }

  // MARK: - 读

  static func value(for key: String) -> String? {
    guard isEnabled else { return nil }
    return state.withLock { state -> String? in
      guard ensureLoaded(&state) else { return nil }
      return state.entries[key]
    }
  }

  static func keys(prefix: String) -> [String] {
    state.withLock { state -> [String] in
      guard ensureLoaded(&state) else { return [] }
      return state.entries.keys.filter { $0.hasPrefix(prefix) }
    }
  }

  /// 副本里现在有几项（设置页显示用）。
  static var entryCount: Int {
    state.withLock { state -> Int in ensureLoaded(&state) ? state.entries.count : 0 }
  }

  // MARK: - 写

  /// 写一项；值没变不动盘。返回这一项现在是否已在副本里。
  @discardableResult
  static func set(_ value: String, for key: String) -> Bool {
    guard isEnabled else { return false }
    return state.withLock { state -> Bool in
      guard ensureLoaded(&state) else { return false }
      if state.entries[key] == value { return true }
      var next = state.entries
      next[key] = value
      guard persist(next) else { return false }
      state.entries = next
      return true
    }
  }

  /// 删一项。不看开关：副本关掉以后的删除也必须删干净。
  static func remove(_ key: String) {
    state.withLock { state in
      guard ensureLoaded(&state), state.entries[key] != nil else { return }
      var next = state.entries
      next.removeValue(forKey: key)
      if persist(next) {
        state.entries = next
      } else {
        // 写不回去：宁可整份副本作废，也不留一条用户已经要求删除的凭据。
        discardFile()
        state.entries = [:]
      }
    }
  }

  /// 删除整份副本（用户关掉开关）。
  static func removeAll() {
    state.withLock { state in
      discardFile()
      state.entries = [:]
      state.loaded = true
    }
  }

  // MARK: - 文件

  private static var fileURL: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Session", isDirectory: true)
      .appendingPathComponent("login-mirror.json", isDirectory: false)
  }

  /// 调方持锁。读不出来（开机后还没解锁过、文件受保护）返回 false，下次再试——
  /// 不能当成"空"：当成空的话，下一次写入会把原有副本整个盖掉。
  private static func ensureLoaded(_ state: inout State) -> Bool {
    if state.loaded { return true }
    guard let url = fileURL else { return false }
    guard FileManager.default.fileExists(atPath: url.path) else {
      state.entries = [:]
      state.loaded = true
      return true
    }
    do {
      let data = try Data(contentsOf: url)
      // 解不开 = 文件坏了：按空处理，下一次写入重建。
      let stored = (try? JSONDecoder().decode(Stored.self, from: data)) ?? Stored()
      state.entries = stored.entries
      state.loaded = true
      return true
    } catch {
      log.error("login mirror unreadable: \((error as NSError).code, privacy: .public)")
      return false
    }
  }

  /// 调方持锁。整份重写（原子替换）；空表直接删文件。
  private static func persist(_ entries: [String: String]) -> Bool {
    guard let url = fileURL else { return false }
    if entries.isEmpty {
      discardFile()
      return true
    }
    do {
      var directory = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let data = try JSONEncoder().encode(Stored(entries: entries))
      try data.write(
        to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      // 原子替换出来的是新文件，"不进备份"的标记每次都要重打；目录也打一次。
      var excluded = URLResourceValues()
      excluded.isExcludedFromBackup = true
      var file = url
      try? file.setResourceValues(excluded)
      try? directory.setResourceValues(excluded)
      return true
    } catch {
      log.error("login mirror write failed: \((error as NSError).code, privacy: .public)")
      return false
    }
  }

  /// 调方持锁。
  private static func discardFile() {
    guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else { return }
    do {
      try FileManager.default.removeItem(at: url)
    } catch {
      log.error("login mirror delete failed: \((error as NSError).code, privacy: .public)")
    }
  }
}
