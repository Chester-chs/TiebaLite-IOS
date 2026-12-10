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
//   - 用户可以在「设置 → 设置备份与恢复」里关掉，关掉即删除副本文件。开关是副本旁边的一个
//     标记文件，不是偏好：「重置所有设置」「清除全部数据」「导入备份」都改不了它，
//     用户关过就一直是关的；
//   - 退出登录 / 移除账号 / 清除全部数据走的是 TiebaKeychain.delete 与快照的 deleteKeychain，
//     两处都会同步删副本，不会留下"已退出却还能恢复"的凭据；
//   - 顺手补写（启动时把 Keychain 里现有的凭据抄进来）带「删除代数」：读 Keychain 和写副本
//     之间如果发生过任何一次删除，这次补写作废——不会把刚删掉的凭据又写回来；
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
  /// 冷启动会话快照（TiebaBackgroundSnapshot）在副本里的键；值 = Keychain payload 的 base64。
  static let snapshotKey = "snapshot.payload"

  private static let currentVersion = 1

  private struct Stored: Codable {
    var version = 1
    var entries: [String: String] = [:]
  }

  private struct State {
    /// 开关（nil = 还没看过标记文件）。
    var enabled: Bool?
    var loaded = false
    var entries: [String: String] = [:]
    /// 文件读不出来期间收到的删除：等读得出来时补删。
    var pendingRemovals: Set<String> = []
    /// 每删一次 +1（见文件头「删除代数」）。
    var deletionGeneration: UInt64 = 0
  }

  /// 文件读写都在这把锁里做：操作很少（登录、切号、刷新 tbs），文件只有几 KB。
  /// 锁不可重入：持锁期间只调下面标了「调方持锁」的私有方法。
  private static let state = TiebaMutex(State())
  private static let log = Logger(subsystem: "com.tiebalite.app", category: "credential-mirror")

  // MARK: - 开关

  static var isEnabled: Bool {
    state.withLock { state -> Bool in resolveEnabled(&state) }
  }

  /// 用户拨开关。关 = 立刻删除副本。
  /// 返回 false：开关没改成；或者关是关了（之后不再读写副本），但副本文件这次没删干净——
  /// 标记已经留下，下次启动会再删一次。实际状态以 isEnabled 为准。
  @discardableResult
  static func setEnabled(_ enabled: Bool) -> Bool {
    state.withLock { state -> Bool in
      guard let marker = disabledMarkerURL else { return false }
      do {
        if enabled {
          if FileManager.default.fileExists(atPath: marker.path) {
            try FileManager.default.removeItem(at: marker)
          }
        } else {
          try FileManager.default.createDirectory(
            at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
          // 标记文件不设保护：开机后还没解锁时也要能看出"已关闭"。
          try Data().write(to: marker, options: [.atomic, .noFileProtection])
        }
      } catch {
        log.error("login mirror switch failed: \((error as NSError).code, privacy: .public)")
        return false
      }
      state.enabled = enabled
      guard !enabled else { return true }
      state.deletionGeneration &+= 1
      let wiped = wipeFile()
      state.entries = [:]
      state.pendingRemovals = []
      state.loaded = true
      return wiped
    }
  }

  // MARK: - 读

  static func value(for key: String) -> String? {
    state.withLock { state -> String? in
      guard resolveEnabled(&state), ensureLoaded(&state) else { return nil }
      return state.entries[key]
    }
  }

  /// 不看开关：删除要按这份名单删干净。
  static func keys(prefix: String) -> [String] {
    state.withLock { state -> [String] in
      guard ensureLoaded(&state) else { return [] }
      return state.entries.keys.filter { $0.hasPrefix(prefix) }
    }
  }

  /// 副本里现在有几项（设置页显示用）。
  static var entryCount: Int {
    state.withLock { state -> Int in
      guard resolveEnabled(&state), ensureLoaded(&state) else { return 0 }
      return state.entries.count
    }
  }

  /// 补写前先取一次，连同值一起交给 set(_:for:ifDeletionGeneration:)。
  static var deletionGeneration: UInt64 {
    state.withLock { state -> UInt64 in state.deletionGeneration }
  }

  // MARK: - 写

  /// 写一项；值没变不动盘。返回这一项现在是否已在副本里。
  ///
  /// expected：补写（把 Keychain 里读到的值抄进来）必须给——读 Keychain 之前取的删除代数。
  /// 期间发生过删除就不写。登录、切号这类权威写入不给。
  @discardableResult
  static func set(
    _ value: String, for key: String, ifDeletionGeneration expected: UInt64? = nil
  ) -> Bool {
    state.withLock { state -> Bool in
      guard resolveEnabled(&state) else { return false }
      if let expected, expected != state.deletionGeneration { return false }
      guard ensureLoaded(&state) else { return false }
      if state.entries[key] == value { return true }
      var next = state.entries
      next[key] = value
      guard persist(next) else { return false }
      state.entries = next
      return true
    }
  }

  /// 批量补写（启动时把 Keychain 里现有的凭据抄进来）：一次落盘。
  /// expected 的含义同上；期间发生过删除，整批作废。
  @discardableResult
  static func setMany(
    _ pairs: [(key: String, value: String)], ifDeletionGeneration expected: UInt64
  ) -> Bool {
    guard !pairs.isEmpty else { return true }
    return state.withLock { state -> Bool in
      guard resolveEnabled(&state), expected == state.deletionGeneration, ensureLoaded(&state)
      else { return false }
      var next = state.entries
      for pair in pairs { next[pair.key] = pair.value }
      if next == state.entries { return true }
      guard persist(next) else { return false }
      state.entries = next
      return true
    }
  }

  /// 删一项。不看开关：副本关掉以后的删除也必须删干净。
  static func remove(_ key: String) {
    state.withLock { state in
      state.deletionGeneration &+= 1
      guard ensureLoaded(&state) else {
        state.pendingRemovals.insert(key)
        return
      }
      guard state.entries[key] != nil else { return }
      var next = state.entries
      next.removeValue(forKey: key)
      if !persist(next) {
        // 写不回去：宁可整份副本作废，也不留一条用户已经要求删除的凭据。
        _ = wipeFile()
        next = [:]
      }
      state.entries = next
    }
  }

  // MARK: - 文件（以下方法：调方持锁）

  private static var directoryURL: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Session", isDirectory: true)
  }

  private static var fileURL: URL? {
    directoryURL?.appendingPathComponent("login-mirror.json", isDirectory: false)
  }

  /// 存在 = 用户关掉了副本。
  private static var disabledMarkerURL: URL? {
    directoryURL?.appendingPathComponent("login-mirror.disabled", isDirectory: false)
  }

  private static func resolveEnabled(_ state: inout State) -> Bool {
    if let enabled = state.enabled { return enabled }
    guard let marker = disabledMarkerURL else { return false }
    let enabled = !FileManager.default.fileExists(atPath: marker.path)
    state.enabled = enabled
    // 关着却还有副本文件（上次关的时候没删掉）：再删一次。
    if !enabled { _ = wipeFile() }
    return enabled
  }

  /// 读不出来（开机后还没解锁过、文件受保护）返回 false，下次再试——
  /// 不能当成"空"：当成空的话，下一次写入会把原有副本整个盖掉。
  private static func ensureLoaded(_ state: inout State) -> Bool {
    if state.loaded { return true }
    guard let url = fileURL else { return false }
    var entries: [String: String] = [:]
    if FileManager.default.fileExists(atPath: url.path) {
      let data: Data
      do {
        data = try Data(contentsOf: url)
      } catch {
        log.error("login mirror unreadable: \((error as NSError).code, privacy: .public)")
        return false
      }
      // 解不开 = 文件坏了：按空处理，下一次写入重建。
      if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
        // 比本版本新的格式不认、也不动它（降级安装时不把新格式的副本盖掉）。
        guard stored.version <= currentVersion else { return false }
        entries = stored.entries
      }
    }
    if !state.pendingRemovals.isEmpty {
      var next = entries
      for key in state.pendingRemovals { next.removeValue(forKey: key) }
      state.pendingRemovals = []
      if next != entries, !persist(next) {
        _ = wipeFile()
        next = [:]
      }
      entries = next
    }
    state.entries = entries
    state.loaded = true
    return true
  }

  /// 整份重写（原子替换）；空表直接删文件。
  private static func persist(_ entries: [String: String]) -> Bool {
    if entries.isEmpty { return wipeFile() }
    guard let url = fileURL, var directory = directoryURL else { return false }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      var excluded = URLResourceValues()
      excluded.isExcludedFromBackup = true
      // 先给目录打"不进备份"，再写文件；原子替换出来的是新文件，文件上的标记每次重打。
      do {
        try directory.setResourceValues(excluded)
      } catch {
        log.error(
          "login mirror backup exclusion (dir) failed: \((error as NSError).code, privacy: .public)")
      }
      let data = try JSONEncoder().encode(Stored(version: currentVersion, entries: entries))
      try data.write(
        to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      var file = url
      do {
        try file.setResourceValues(excluded)
      } catch {
        log.error(
          "login mirror backup exclusion (file) failed: \((error as NSError).code, privacy: .public)")
      }
      return true
    } catch {
      log.error("login mirror write failed: \((error as NSError).code, privacy: .public)")
      return false
    }
  }

  /// 删掉副本文件；删不掉就用空内容盖掉。返回磁盘上是否已经没有凭据。
  private static func wipeFile() -> Bool {
    guard let url = fileURL else { return false }
    guard FileManager.default.fileExists(atPath: url.path) else { return true }
    do {
      try FileManager.default.removeItem(at: url)
      return true
    } catch {
      log.error("login mirror delete failed: \((error as NSError).code, privacy: .public)")
    }
    do {
      let empty = try JSONEncoder().encode(Stored(version: currentVersion, entries: [:]))
      try empty.write(
        to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return true
    } catch {
      log.error("login mirror overwrite failed: \((error as NSError).code, privacy: .public)")
      return false
    }
  }
}
