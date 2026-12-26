import Foundation

/// 一次要等网络的凭据操作（比如续期 tbs）是替谁做的：发起那一刻的 uid 和 BDUSS。
///
/// 等网络的这段时间里用户可能换号、登出、清除全部数据。结果回来时拿发起时的归属
/// 和此刻的登录状态比一下，对不上就整份作废：旧账号换来的凭据不能记到新账号名下。
struct TiebaCredentialOwner: Sendable, Equatable {
  let uid: String
  let bduss: String

  /// 没有 BDUSS 就是没登录，谈不上归属。
  var isSignedIn: Bool { !bduss.isEmpty }

  /// 发起时的归属到现在还作不作数。uid 和 BDUSS 都要没变：
  /// 同一个账号重新登录后 BDUSS 是新的，旧会话换来的 tbs 已经对不上了。
  func stillOwns(_ current: TiebaCredentialOwner) -> Bool {
    isSignedIn && self == current
  }
}
