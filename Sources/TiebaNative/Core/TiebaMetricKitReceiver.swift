// TiebaMetricKitReceiver —— 系统级闪退诊断（MetricKit）
//
// 系统会在下次启动时把上一次的闪退诊断（调用栈树、信号、Objective-C 异常原因……）交给 App，
// 这里转存成一条「系统诊断」记录，和 TiebaCrashRecorder 自己的记录一起出现在「闪退与日志」里。
// 侧载（免费签名）的 App 能否收到取决于系统；收不到也不影响 App 自己的闪退记录。
import Foundation
import MetricKit

final class TiebaMetricKitReceiver: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
  /// 无可变状态：@unchecked Sendable 只为能放进 static let。
  static let shared = TiebaMetricKitReceiver()

  /// 启动时登记一次（TiebaAppBootstrap.installLaunchHandlers）。
  func start() {
    MXMetricManager.shared.add(self)
  }

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    for payload in payloads {
      guard let crashes = payload.crashDiagnostics, let first = crashes.first else { continue }
      let kind: String
      if let reason = first.exceptionReason {
        kind = reason.exceptionName
      } else if let signal = first.signal {
        kind = "signal \(signal)"
      } else if let type = first.exceptionType {
        kind = "exception \(type)"
      } else {
        kind = "未知"
      }
      let reason = first.exceptionReason?.composedMessage ?? first.terminationReason ?? ""
      TiebaCrashRecorder.writeSystemDiagnosticRecord(
        kind: kind,
        reason: reason,
        version: first.applicationVersion,
        body: String(decoding: payload.jsonRepresentation(), as: UTF8.self)
      )
    }
  }
}
