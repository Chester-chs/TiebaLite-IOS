// TiebaNotificationsViewController 的 数据（登录态/计数） 分片（由 TiebaNotificationsViewController.swift 逐字拆出，行为与原实现完全一致）。
// 拆分纪律：只搬方法；跨文件访问的 private 成员已放宽为 internal。
import UIKit

extension TiebaNotificationsViewController {

  // MARK: - 登录态与计数

  /// 登录、换号、登出。
  func handleSessionChange() {
    resetPagesIfAccountChanged()
    applyLoginState()
    // 登录页是弹出的表单，关掉它不会触发 viewWillAppear，正在看本页时要就地补拉。
    // 不在屏上就只清空，等回到本页再拉。
    guard TiebaUserAPI.isLoggedIn, view.window != nil else { return }
    requestShow(activeIndex)
    current?.loadIfNeeded()
    refreshCounts()
  }

  /// 三页常驻，换号后旧账号的行要当场清掉，否则会一直显示，翻页还会把两个账号的数据拼在一起。
  func resetPagesIfAccountChanged() {
    let uid = TiebaSession.activeUid
    guard uid != accountUid else { return }
    accountUid = uid
    for page in pages { page.resetForAccountChange() }
  }

  func applyLoginState() {
    let loggedIn = TiebaUserAPI.isLoggedIn
    stateView.isHidden = loggedIn
    // 分段已进 titleView：未登录时隐藏它（栏中间留空），登录后自动回来。
    segmented.isHidden = !loggedIn
    container.isHidden = !loggedIn
    guard loggedIn else {
      var buttons: [TiebaStateButton] = []
      stateView.showsSpinner = false
      stateView.imageName = "bell.slash"
      stateView.text = "请先登录"
      stateView.secondaryText = "登录后查看消息通知"
      buttons.append(
        TiebaStateButton(raw: [
          "id": "login",
          "title": "登录百度账号",
          "style": "glassProminent",
          "icon": "person.crop.circle.badge.checkmark",
          "capsule": true,
        ])
      )
      stateView.buttons = buttons
      return
    }
    if current == nil {
      pager.setViewControllers(
        [pages[activeIndex]] as [UIViewController], direction: .forward, animated: false)
      current = pages[activeIndex]
    }
    // 登录态会影响右栏（私信入口）→ 让宿主重新落地一次原生屏幕壳。
    (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
  }

  /// 分页器给回来的是 UIViewController；区分「是不是同一页实例」而不引入强 cast。
  func isSamePage(_ lhs: UIViewController?, _ rhs: UIViewController?) -> Bool {
    guard let lhs, let rhs else { return false }
    return lhs === rhs
  }

  func reloadCurrent() {
    current?.refreshFromReselect()
  }


  /// 聚焦刷新未读计数（失败不重置基线——原 loadNotificationCounts 语义）。
  func refreshCounts() {
    guard TiebaUserAPI.isLoggedIn, !countsInFlight else { return }
    countsInFlight = true
    let uid = TiebaUserAPI.uid
    Task { @MainActor in
      let counts = try? await TiebaMessageAPI.counts()
      countsInFlight = false
      guard uid == TiebaUserAPI.uid else {
        // 等待期间换了号：旧账号的数丢掉。新账号那次被闸门挡住了，还在看本页就补一次。
        if view.window != nil { refreshCounts() }
        return
      }
      if let counts { TiebaMessageAPI.markSeen(counts: counts, uid: uid) }
    }
  }
}
