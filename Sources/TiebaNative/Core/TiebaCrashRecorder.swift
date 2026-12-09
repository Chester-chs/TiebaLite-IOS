// TiebaCrashRecorder —— 闪退记录 + 操作足迹（设置 → 更多设置 → 闪退与日志）
//
// 为什么要有：侧载安装没有 TestFlight / App Store 的崩溃收集，2.2.0「吧页空列表一拖就崩」
// 只能靠用户去系统设置里翻 .ips 再传到电脑。现在 App 自己记下：
//   · Objective-C 异常（2.2.0 那次就是这种）：异常名、原因、调用栈 —— 在未捕获异常回调里同步写盘；
//   · 信号类闪退（Swift 运行时错误、野指针……）：信号处理器里只用 async-signal-safe 的系统调用
//     （open / write / close / backtrace_symbols_fd）和安装时预先分配好的缓冲区，写下信号与调用栈；
//   · 操作足迹：最近 80 步（打开了哪个页面、切了哪个底栏、哪个请求失败、前后台切换）。
//     闪退记录里附带一份，平时也能在「最近操作」里复制 —— 光看调用栈看不出用户当时在干什么。
// 隐私：只存在本机 Application Support/Diagnostics（排除 iCloud 备份），不会自动上传；
//       不记 Cookie / BDUSS / 请求参数，网络只记路径和状态码。
// 符号化：发版包剥了符号表。记录头写了主二进制 UUID 与加载地址，配合 build-ipa 产出的 dSYM
//       （Artifact「dsym」/ Release 附件）可以把调用栈地址还原成函数名。
import Darwin
import Foundation
import MachO

/// 一条落盘的闪退记录（列表展示用的摘要 + 全文路径）。
struct TiebaCrashRecord: Sendable, Hashable {
  let url: URL
  /// 写盘时间（文件修改时间：信号处理器里拿不到格式化时间，统一用它）。
  let date: Date
  /// 「异常 NSInternalInconsistencyException」「信号 SIGTRAP」「系统诊断 …」。
  let kind: String
  /// 原因（列表副标题）。
  let summary: String
  let version: String
}

enum TiebaCrashRecorder {
  static let maxRecords = 20
  static let maxBreadcrumbs = 80

  /// Application Support/Diagnostics（首次安装时建好并排除 iCloud 备份）。
  static var directory: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("Diagnostics", isDirectory: true)
  }

  private struct State {
    var installed = false
    var breadcrumbs: [String] = []
  }

  private static let state = TiebaMutex(State())
  private static let lastSeenKey = "diagnostics.lastSeenCrashMillis"

  // MARK: - 安装

  /// 启动时调用一次（AppDelegate.didFinishLaunching → TiebaAppBootstrap.installLaunchHandlers）。
  static func install() {
    let isFirst = state.withLock { current -> Bool in
      guard !current.installed else { return false }
      current.installed = true
      return true
    }
    guard isFirst else { return }
    prepareDirectory()
    crashEnvironmentText = makeEnvironmentHeader()
    prepareSignalBuffers()
    previousExceptionHandler = NSGetUncaughtExceptionHandler()
    NSSetUncaughtExceptionHandler(tiebaUncaughtExceptionHandler)
    installSignalHandlers()
    observeLifecycle()
    // 清理旧记录要读目录与文件头：冷启动不在主线程做（本仓对首帧前 I/O 很克制）。
    Task.detached(priority: .utility) { TiebaCrashRecorder.pruneOldRecords() }
    breadcrumb("启动 \(appVersionString())")
  }

  // MARK: - 操作足迹

  /// 记一步操作（线程安全，开销是一次加锁 + 把最近 80 行重新渲染进信号处理器读的缓冲区）。
  static func breadcrumb(_ message: String) {
    let line = "\(clockString(Date())) \(message)"
    state.withLock { current in
      current.breadcrumbs.append(line)
      if current.breadcrumbs.count > maxBreadcrumbs {
        current.breadcrumbs.removeFirst(current.breadcrumbs.count - maxBreadcrumbs)
      }
      renderBreadcrumbsForCrashPath(current.breadcrumbs)
    }
  }

  /// 「最近操作」全文：环境信息 + 本次运行的足迹（可直接复制给开发者）。
  static func currentSessionLog() -> String {
    let lines = state.withLock { $0.breadcrumbs }
    var text = "Tieba 最近操作（本次运行）\n"
    text += (crashEnvironmentText.isEmpty ? makeEnvironmentHeader() : crashEnvironmentText) + "\n"
    text += "导出时间: \(dateString(Date()))\n\n--- 最近操作 ---\n"
    text += lines.isEmpty ? "（还没有记录）" : lines.joined(separator: "\n")
    return text + "\n"
  }

  // MARK: - 读取 / 清理

  /// 全部闪退记录，新的在前。
  static func records() -> [TiebaCrashRecord] {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
    guard
      let urls = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: Array(keys))
    else { return [] }
    return urls.compactMap { url -> TiebaCrashRecord? in
      guard url.lastPathComponent.hasPrefix("crash-"), url.pathExtension == "txt" else { return nil }
      let values = try? url.resourceValues(forKeys: keys)
      guard (values?.fileSize ?? 0) > 0 else { return nil }
      let head = readHead(of: url, maxBytes: 4096)
      var kind = "闪退"
      var summary = ""
      var version = ""
      for line in head.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("类型: ") {
          kind = String(line.dropFirst(4))
        } else if line.hasPrefix("原因: "), summary.isEmpty {
          summary = String(line.dropFirst(4))
        } else if line.hasPrefix("版本: "), version.isEmpty {
          version = String(line.dropFirst(4))
        }
      }
      return TiebaCrashRecord(
        url: url, date: values?.contentModificationDate ?? .distantPast,
        kind: kind, summary: summary, version: version)
    }
    .sorted { $0.date > $1.date }
  }

  /// 一条记录的全文（开头补上记录时间）。
  static func text(of record: TiebaCrashRecord) -> String {
    let body = (try? Data(contentsOf: record.url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return "记录时间: \(dateString(record.date))\n" + body
  }

  static func deleteAll() {
    for record in records() {
      try? FileManager.default.removeItem(at: record.url)
    }
  }

  /// 上次看过之后新增的记录（启动提示用）。
  static func unseenRecords() -> [TiebaCrashRecord] {
    let lastSeen = UserDefaults.standard.double(forKey: lastSeenKey)
    return records().filter { $0.date.timeIntervalSince1970 * 1000 > lastSeen }
  }

  static func markAllSeen() {
    let newest = records().first?.date.timeIntervalSince1970 ?? Date().timeIntervalSince1970
    UserDefaults.standard.set(newest * 1000, forKey: lastSeenKey)
  }

  // MARK: - 写记录

  /// 未捕获的 Objective-C 异常：闪退前同步写一条完整记录（不在信号上下文里，可以正常用 Foundation）。
  static func writeExceptionRecord(_ exception: NSException) {
    var text = recordHeader()
    text += "时间: \(dateString(Date()))\n"
    text += "类型: 异常 \(exception.name.rawValue)\n"
    text += "原因: \(exception.reason ?? "（无）")\n"
    if let info = exception.userInfo, !info.isEmpty {
      // 只列键名：值里可能有大对象或用户数据。
      text += "附加信息键: \(info.keys.map { "\($0)" }.sorted().joined(separator: ", "))\n"
    }
    text += "\n--- 调用栈 ---\n"
    text += exception.callStackSymbols.joined(separator: "\n")
    text += "\n\n--- 最近操作 ---\n"
    text += breadcrumbTextFromCrashBuffer()
    text += "\n"
    writeRecord(text, suffix: "exception")
  }

  /// 系统诊断（MetricKit，下次启动时由系统交付）转存成一条记录。
  static func writeSystemDiagnosticRecord(kind: String, reason: String, version: String, body: String) {
    var text = "Tieba 闪退记录（系统诊断 MetricKit）\n"
    text += "版本: \(version)\n"
    text += "类型: 系统诊断 \(kind)\n"
    text += "原因: \(reason.isEmpty ? "（系统未给出原因）" : reason)\n"
    text += "\n--- 系统诊断原文（JSON）---\n"
    text += body + "\n"
    writeRecord(text, suffix: "metrickit")
  }

  /// 测试入口（「闪退与日志」页）：抛一个未捕获的 Objective-C 异常，走真实的记录路径。
  static func triggerTestCrash() -> Never {
    breadcrumb("手动触发测试闪退")
    NSException(
      name: NSExceptionName("TiebaTestCrash"),
      reason: "在「闪退与日志」里手动触发的测试闪退，用来确认闪退能被记下来。",
      userInfo: nil
    ).raise()
    fatalError("TiebaTestCrash")
  }

  private static func writeRecord(_ text: String, suffix: String) {
    let millis = Int64(Date().timeIntervalSince1970 * 1000)
    let url = directory.appendingPathComponent("crash-\(millis)-\(suffix).txt")
    try? Data(text.utf8).write(to: url, options: .atomic)
    pruneOldRecords()
  }

  // MARK: - 内部

  /// 每条记录开头的环境信息（版本 / 系统 / 机型 / 主二进制 UUID 与加载地址）。
  fileprivate static func recordHeader() -> String {
    "Tieba 闪退记录\n" + crashEnvironmentText + "\n"
  }

  private static func makeEnvironmentHeader() -> String {
    var lines = [
      "版本: \(appVersionString())",
      "系统: \(ProcessInfo.processInfo.operatingSystemVersionString) · \(deviceModel())",
    ]
    if let image = mainImageInfo() {
      lines.append(
        "二进制: \(image.name) UUID \(image.uuid) 加载地址 0x\(String(image.loadAddress, radix: 16))")
    }
    return lines.joined(separator: "\n")
  }

  private static func appVersionString() -> String {
    let info = Bundle.main.infoDictionary ?? [:]
    let version = info["CFBundleShortVersionString"] as? String ?? "?"
    let build = info["CFBundleVersion"] as? String ?? "?"
    return "\(version) (\(build))"
  }

  private static func deviceModel() -> String {
    var info = utsname()
    _ = uname(&info)
    return withUnsafeBytes(of: &info.machine) { raw in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
  }

  /// 主二进制（dyld 第 0 个镜像）的名字、LC_UUID 与加载地址：符号化必需。
  private static func mainImageInfo() -> (name: String, uuid: String, loadAddress: UInt)? {
    guard let header = _dyld_get_image_header(0) else { return nil }
    let path = _dyld_get_image_name(0).map { String(cString: $0) } ?? ""
    let name = path.split(separator: "/").last.map(String.init) ?? "?"
    var uuid = "?"
    // 64 位 Mach-O：mach_header_64 之后紧跟 load commands。
    var cursor = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
    for _ in 0..<header.pointee.ncmds {
      let command = cursor.loadUnaligned(as: load_command.self)
      if command.cmd == UInt32(LC_UUID) {
        let uuidCommand = cursor.loadUnaligned(as: uuid_command.self)
        uuid = UUID(uuid: uuidCommand.uuid).uuidString
        break
      }
      cursor = cursor.advanced(by: Int(command.cmdsize))
    }
    return (name, uuid, UInt(bitPattern: header))
  }

  private static func prepareDirectory() {
    var url = directory
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
  }

  /// 信号处理器要用的东西全部在这里一次分配好（进程级生命周期，不释放）。
  private static func prepareSignalBuffers() {
    let millis = Int64(Date().timeIntervalSince1970 * 1000)
    // 路径按本次启动唯一；文件只在真闪退时才由信号处理器创建，平时不落空文件。
    signalRecordPath = strdup(directory.appendingPathComponent("crash-\(millis)-signal.txt").path)
    let header = Array(recordHeader().utf8)
    let headerBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(header.count, 1))
    headerBuffer.initialize(from: header, count: header.count)
    signalHeaderBytes = headerBuffer
    signalHeaderLength = header.count
    breadcrumbBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: breadcrumbCapacity)
    let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(
      capacity: Int(backtraceCapacity))
    backtraceFrames = frames
    // 预热：backtrace 第一次调用会加载 unwinder（可能分配内存），不能留到信号处理器里第一次调。
    _ = backtrace(frames, 1)
  }

  private static func installSignalHandlers() {
    // 备用信号栈：栈溢出导致的 SIGSEGV 发生时原栈已经用光，没有备用栈处理器根本跑不起来。
    // sigaltstack 只对调用线程（主线程）生效 —— 主线程栈溢出是最常见的那种。
    let stackSize = 64 * 1024
    var alternateStack = stack_t(
      ss_sp: UnsafeMutableRawPointer.allocate(byteCount: stackSize, alignment: 16),
      ss_size: .init(stackSize),
      ss_flags: 0)
    _ = sigaltstack(&alternateStack, nil)
    for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE, SIGSYS] {
      var action = sigaction()
      action.__sigaction_u = __sigaction_u(__sa_handler: tiebaCrashSignalHandler)
      _ = sigemptyset(&action.sa_mask)
      action.sa_flags = SA_ONSTACK
      _ = sigaction(sig, &action, nil)
    }
  }

  private static func observeLifecycle() {
    let events: [(name: String, label: String)] = [
      ("UIApplicationDidEnterBackgroundNotification", "进入后台"),
      ("UIApplicationWillEnterForegroundNotification", "回到前台"),
      ("UIApplicationDidReceiveMemoryWarningNotification", "内存告警"),
    ]
    for event in events {
      let label = event.label
      _ = NotificationCenter.default.addObserver(
        forName: Notification.Name(event.name), object: nil, queue: nil
      ) { _ in
        TiebaCrashRecorder.breadcrumb(label)
      }
    }
  }

  fileprivate static func pruneOldRecords() {
    let all = records()
    guard all.count > maxRecords else { return }
    for record in all.dropFirst(maxRecords) {
      try? FileManager.default.removeItem(at: record.url)
    }
  }

  /// 把足迹渲染进信号处理器读的定长缓冲区（调用方持锁）。先清长度再写内容再设长度：
  /// 万一此刻在别的线程闪退，读到的最坏是一段被截断的足迹，不会越界。
  private static func renderBreadcrumbsForCrashPath(_ lines: [String]) {
    guard let buffer = breadcrumbBytes else { return }
    let bytes = Array(lines.joined(separator: "\n").utf8.suffix(breadcrumbCapacity))
    breadcrumbLength = 0
    bytes.withUnsafeBufferPointer { source in
      if let base = source.baseAddress { buffer.update(from: base, count: source.count) }
    }
    breadcrumbLength = bytes.count
  }

  /// 异常回调里读足迹：直接读渲染好的缓冲区，不碰锁（闪退时锁的持有者状态不可知）。
  private static func breadcrumbTextFromCrashBuffer() -> String {
    guard let buffer = breadcrumbBytes, breadcrumbLength > 0 else { return "（无）" }
    return String(decoding: UnsafeBufferPointer(start: buffer, count: breadcrumbLength), as: UTF8.self)
  }

  private static func readHead(of url: URL, maxBytes: Int) -> String {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
    defer { try? handle.close() }
    let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }

  /// HH:mm:ss.SSS（本地时间）。不用 DateFormatter：它不是 Sendable，放进 static 在 Swift 6 下要绕。
  private static func clockString(_ date: Date) -> String {
    let seconds = date.timeIntervalSince1970
    var raw = time_t(seconds)
    var parts = tm()
    _ = localtime_r(&raw, &parts)
    let millis = Int32((seconds - floor(seconds)) * 1000)
    return String(format: "%02d:%02d:%02d.%03d", parts.tm_hour, parts.tm_min, parts.tm_sec, millis)
  }

  /// yyyy-MM-dd HH:mm:ss（本地时间）。
  static func dateString(_ date: Date) -> String {
    var raw = time_t(date.timeIntervalSince1970)
    var parts = tm()
    _ = localtime_r(&raw, &parts)
    return String(
      format: "%04d-%02d-%02d %02d:%02d:%02d", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
      parts.tm_hour, parts.tm_min, parts.tm_sec)
  }
}

// MARK: - 闪退现场（只能用 async-signal-safe 调用与预分配内存）

/// 记录头里的环境信息（安装时写一次，之后只读；闪退路径不碰锁）。
nonisolated(unsafe) private var crashEnvironmentText = ""
nonisolated(unsafe) private var signalRecordPath: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var signalHeaderBytes: UnsafeMutablePointer<UInt8>?
nonisolated(unsafe) private var signalHeaderLength = 0
nonisolated(unsafe) private var breadcrumbBytes: UnsafeMutablePointer<UInt8>?
nonisolated(unsafe) private var breadcrumbLength = 0
nonisolated(unsafe) private var backtraceFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
/// 异常回调已写过完整记录：随后 abort() 触发的 SIGABRT 不再重复写一条。
nonisolated(unsafe) private var exceptionAlreadyRecorded: Int32 = 0
nonisolated(unsafe) private var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
private let breadcrumbCapacity = 16 * 1024
private let backtraceCapacity: Int32 = 128

private func tiebaUncaughtExceptionHandler(_ exception: NSException) {
  TiebaCrashRecorder.writeExceptionRecord(exception)
  // 写完再置位：万一写记录本身又崩了（SIGSEGV），信号处理器仍会补一条。
  exceptionAlreadyRecorded = 1
  previousExceptionHandler?(exception)
}

private func tiebaCrashSignalHandler(_ sig: Int32) {
  // 看门狗：backtrace 要拿 dyld / unwinder 的锁，万一闪退时正好有人持锁，3 秒后 SIGALRM 的
  // 默认动作照样结束进程，不会卡死在半写的记录上。
  _ = alarm(3)
  if exceptionAlreadyRecorded == 0, let path = signalRecordPath {
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if fd >= 0 {
      if let header = signalHeaderBytes { _ = write(fd, header, signalHeaderLength) }
      writeStatic(fd, "类型: 信号 ")
      writeStatic(fd, signalName(sig))
      writeStatic(fd, "\n原因: ")
      writeStatic(fd, signalExplanation(sig))
      writeStatic(fd, "\n\n--- 调用栈 ---\n")
      if let frames = backtraceFrames {
        let count = backtrace(frames, backtraceCapacity)
        backtrace_symbols_fd(frames, count, fd)
      }
      writeStatic(fd, "\n--- 最近操作 ---\n")
      if let crumbs = breadcrumbBytes, breadcrumbLength > 0 { _ = write(fd, crumbs, breadcrumbLength) }
      writeStatic(fd, "\n\n")
      _ = close(fd)
    }
  }
  // 只恢复默认处理、不再 raise：返回后出错的那条指令会重新执行（SIGSEGV/SIGBUS/SIGILL/
  // SIGFPE/SIGTRAP），按默认动作带着原始现场结束进程；SIGABRT 由 abort() 自己收尾。
  // 再 raise 一次反而会让系统崩溃报告的现场变成本处理器的栈。
  _ = signal(sig, SIG_DFL)
}

/// withUTF8Buffer 同时兼容 StaticString 的两种表示（单个 Unicode 标量的字面量没有指针表示，
/// 直接取 utf8Start 会 trap），且不分配堆内存。
private func writeStatic(_ fd: Int32, _ text: StaticString) {
  text.withUTF8Buffer { buffer in
    _ = write(fd, buffer.baseAddress, buffer.count)
  }
}

private func signalName(_ sig: Int32) -> StaticString {
  switch sig {
  case SIGABRT: return "SIGABRT"
  case SIGSEGV: return "SIGSEGV"
  case SIGBUS: return "SIGBUS"
  case SIGILL: return "SIGILL"
  case SIGTRAP: return "SIGTRAP"
  case SIGFPE: return "SIGFPE"
  case SIGSYS: return "SIGSYS"
  default: return "未知信号"
  }
}

private func signalExplanation(_ sig: Int32) -> StaticString {
  switch sig {
  case SIGTRAP: return "Swift 运行时错误或断言（强制解包空值、数组越界、fatalError 等）"
  case SIGSEGV, SIGBUS: return "非法内存访问"
  case SIGABRT: return "程序主动中止（abort）"
  case SIGILL: return "非法指令"
  case SIGFPE: return "算术错误"
  case SIGSYS: return "非法系统调用"
  default: return "未知"
  }
}
