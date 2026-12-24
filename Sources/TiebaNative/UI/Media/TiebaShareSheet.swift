// 系统分享面板（UIActivityViewController）——替代旧分享库，同时收编大图
// 查看器原有的分享呈现代码（此前是 TiebaPhotoBrowserActionController 里的
// private presentShareSheet）。
//
// 为什么必须是共享的一份：查看器（下载字节 → 临时文件 → 分享）与上层门面
//（分享文件 / 导出日志，文件已在缓存目录）是同一个系统
// 面板的两种来料，差异只在"谁来准备文件"和"分享结束后删不删"。present 的
// 三条硬约束完全一样，复制第二份就是下一次"改了一处忘了另一处"：
//   1. 宿主 VC：查看器用浏览器自身，上层调用用顶层 VC（TiebaTopViewController）；
//   2. iPad 必须给 popover 锚点（sourceView/sourceRect），否则 present 崩溃；
//   3. completion 在"面板真正关闭"后回调——上层调用点是在 await 返回后
//      删临时文件，提前 resolve 会让文件在面板还开着时消失（旧分享库
//      同样是 completion 回调里 resolve，这是必须保住的行为）。
//
// 旧分享库 iOS 侧只消费 dialogTitle（落到 UIActivityViewController.title），
// mimeType/UTI 是 Android/Web 参数、从未被读；本实现保持同一取舍。
//
// 文件校验按旧实现语义：只受理可读的本地文件（旧实现内部就是对 file://
// 查 isReadableFile，失败抛 FilePermissionException）。本仓调用点全是本地缓存落盘的
// file://，非 file 一律报错，不把远程 URL 塞进分享面板（那会让面板先下载、
// 失败时机不可预期）。
import PDFKit
import UIKit
import LinkPresentation

/// 跨层抛错用的最小错误类型（与 TiebaCookieError 同形）：errorDescription 会成为
/// 上层 Error.message，文案与旧分享库的 reject 保持同义。
struct TiebaShareError: LocalizedError {
  let message: String

  var errorDescription: String? { message }
}

/// 分享 PDF 时给面板补一个「首页预览」的 item source。
///
/// [接线 2026-10-05] 只包一层 `LPLinkMetadata`（面板头部的标题 + 图标），**分享内容本身一个字节没变**：
/// `activityViewControllerPlaceholderItem` 与 `itemForActivityType` 返回的都是原来那个 file URL。
/// 非 PDF 文件根本不构造这个对象（present 里直接走原来的 `activityItems: [fileURL]` 路径）。
///
/// 为什么值得做：系统对 PDF 的默认头图是一张通用文档图标，用户在点分享的那一刻无法确认
/// 自己选的是哪一份 PDF；首页缩略图直接给答案。
private final class TiebaPdfActivityItemSource: NSObject, UIActivityItemSource {
  private let url: URL
  private let preview: UIImage

  init(url: URL, preview: UIImage) {
    self.url = url
    self.preview = preview
  }

  func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
    self.url
  }

  func activityViewController(
    _ activityViewController: UIActivityViewController,
    itemForActivityType activityType: UIActivity.ActivityType?
  ) -> Any? {
    // 分享的还是原文件：自定义 item source 不允许顺带改变分享载荷。
    self.url
  }

  func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
    let metadata = LPLinkMetadata()
    metadata.title = self.url.lastPathComponent
    metadata.iconProvider = NSItemProvider(object: self.preview)
    metadata.imageProvider = NSItemProvider(object: self.preview)
    return metadata
  }
}

/// 分享用的临时文件，由面板的回调闭包持有：面板关闭时删；没弹出来或回调没来，闭包释放时由 deinit 兜底。
final class TiebaShareTemporaryFile {
  let url: URL

  init(_ url: URL) { self.url = url }

  func remove() { try? FileManager.default.removeItem(at: url) }

  deinit { remove() }
}

@MainActor
enum TiebaShareSheet {
  /// 分享纯文本（帖子链接/吧链接/主页链接）。
  ///
  /// 收编原先散在 8 个页面里的同一段：构造 UIActivityViewController + iPad
  /// popover 锚点（`(midX, maxY - 44)`、无箭头）+ present。那段连锚点数值都是
  /// 逐字复制的，改一处必漏七处。
  /// - Returns: false = 当场就知道弹不了（宿主不在窗口上，或正在展示别的页面）。
  ///   提示都在这里给出，包括交给系统以后才发现没弹出来的。
  @discardableResult
  static func present(
    text: String,
    dialogTitle: String? = nil,
    from presenter: UIViewController,
    sourceRect: CGRect? = nil
  ) -> Bool {
    guard !text.isEmpty else { return false }
    let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
    controller.title = dialogTitle
    guard show(controller, from: presenter, sourceRect: sourceRect, onFailure: { showUnavailable() })
    else {
      showUnavailable()
      return false
    }
    return true
  }

  /// 呈现系统分享面板。
  /// - Parameters:
  ///   - fileURL: 本地文件 URL（分享的就是这个文件本身）。
  ///   - dialogTitle: 面板标题（旧分享库同名选项）。
  ///   - presenter: 呈现宿主。查看器传浏览器自身，上层调用传顶层 VC。
  ///   - sourceRect: iPad popover 锚点；nil = 底部居中（分享面板习惯）。
  ///   - completion: 面板关闭后回调（分享完成或用户收起）。选了活动又在它自己的界面里
  ///     取消时面板还开着，不回调。清理临时文件不要只靠它，用 TiebaShareTemporaryFile 兜底。
  /// - Returns: false = 当场就知道弹不了（宿主不在窗口上，或正在展示别的页面）。completion 不会再来，
  ///   由调用方清理文件并提示。返回 true 之后才发现没弹出来的，这里会回调 completion 并给出提示。
  @discardableResult
  static func present(
    fileURL: URL,
    dialogTitle: String? = nil,
    from presenter: UIViewController,
    sourceRect: CGRect? = nil,
    completion: (() -> Void)? = nil
  ) -> Bool {
    guard presenter.view.tiebaIsOnScreen else { return false }
    // [接线] 仅 PDF 走带首页预览的 item source；其它文件 activityItems 就是 [fileURL]，与接线前逐字一致。
    let activityItems: [Any]
    if let preview = self.pdfPreviewIcon(for: fileURL) {
      activityItems = [TiebaPdfActivityItemSource(url: fileURL, preview: preview)]
    } else {
      activityItems = [fileURL]
    }
    let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    controller.title = dialogTitle
    controller.completionWithItemsHandler = { activityType, completed, _, _ in
      // 在活动自己的界面里取消也会走到这里，但面板还开着。这时就删文件，换一个活动会拿不到。
      guard completed || activityType == nil else { return }
      completion?()
    }
    return show(controller, from: presenter, sourceRect: sourceRect, onFailure: {
      completion?()
      showUnavailable()
    })
  }

  /// 面板弹不出来时的统一提示。
  static func showUnavailable() {
    TiebaSceneHaptics.fire("action-fail")
    TiebaStatusPill.shared.show(message: "暂时无法打开分享面板，请稍后重试", style: .error)
  }

  /// 弹出面板。返回 false = 当场就知道弹不了；返回 true 之后才发现没弹出来，走 onFailure。
  private static func show(
    _ controller: UIActivityViewController,
    from presenter: UIViewController,
    sourceRect: CGRect?,
    onFailure: @escaping @MainActor () -> Void
  ) -> Bool {
    guard presenter.view.tiebaIsOnScreen, presentingHost(for: presenter) != nil else { return false }
    guard isInTransition(presenter) else {
      return openPanel(controller, from: presenter, sourceRect: sourceRect, onFailure: onFailure)
    }
    // 转场途中 UIKit 会直接丢掉这次呈现：等它结束再弹，最多等两秒。
    Task { @MainActor in
      for _ in 0..<40 where isInTransition(presenter) {
        try? await Task.sleep(for: .milliseconds(50))
      }
      if !openPanel(controller, from: presenter, sourceRect: sourceRect, onFailure: onFailure) {
        onFailure()
      }
    }
    return true
  }

  private static func openPanel(
    _ controller: UIActivityViewController,
    from presenter: UIViewController,
    sourceRect: CGRect?,
    onFailure: @escaping @MainActor () -> Void
  ) -> Bool {
    // 等转场的工夫页面可能已经离开，或者又开了别的页面。
    guard presenter.view.tiebaIsOnScreen, let host = presentingHost(for: presenter) else { return false }
    applyPopover(to: controller, presenter: presenter, sourceRect: sourceRect)
    let receipt = Receipt()
    host.present(controller, animated: true) { receipt.isShown = true }
    // 系统拒绝时只打一行日志，不报错也不回调；没有当场挂上又不等于被拒。过一秒再核对，
    // 确定没弹出来才收尾，免得面板开着文件却被删了。
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1))
      guard !receipt.isShown, controller.presentingViewController == nil else { return }
      onFailure()
    }
    return true
  }

  /// 面板弹出来过没有。
  @MainActor
  private final class Receipt {
    var isShown = false
  }

  /// 真正能往上弹的那一页；正开着别的页面时没有。搜索栏激活也算一次呈现，看搜索结果时它
  /// 一直在：改由搜索控制器来弹。
  private static func presentingHost(for presenter: UIViewController) -> UIViewController? {
    guard let occupant = presenter.presentedViewController, !occupant.isBeingDismissed else {
      return presenter
    }
    return occupant is UISearchController ? presentingHost(for: occupant) : nil
  }

  private static func isInTransition(_ presenter: UIViewController) -> Bool {
    presenter.transitionCoordinator != nil || presenter.presentedViewController?.isBeingDismissed == true
  }

  /// PDF 首页预览图标（分享面板头部用）。非 PDF 一律返回 nil —— 这条路径只服务 PDF。
  ///
  /// [接线 2026-10-05] 这一步串起了三件移植件，且全部作用在**新建位图**上，不碰任何既有显示路径：
  ///   1. PDFKit 的 PDFPage.thumbnail(of:for:) 出整页可见的首页图（系统件）；
  ///   2. `TiebaBitmapContext`（UI/Drawing/TiebaDrawingSupport.swift）离屏合成方框 + 白底 + 居中；
  ///   3. 12pt 圆角直接按圆角矩形路径裁剪（原 TiebaImageCorners / TiebaTransformImageArguments
  ///      移植件已随零调用清理删除，UIBezierPath 三行等价替代）。
  /// 尺寸用 `CGSize.fitted`（UI/Components/TiebaUIKitUtils.swift）算等比内接框。
  ///
  /// 成本：读一次 PDF 头 + 渲染 320pt 首页 + 缩小到 96pt 图标。只在用户点「分享」且文件是 PDF 时发生，
  /// 不是滚动路径；预览失败就返回 nil，分享面板退化成原来的通用文档图标（不会失败）。
  private static func pdfPreviewIcon(for fileURL: URL) -> UIImage? {
    guard fileURL.pathExtension.lowercased() == "pdf" else { return nil }
    let box: CGFloat = 96.0
    let boxSize = CGSize(width: box, height: box)
    // 判据（该用系统却自绘）：首页预览直接用 PDFKit —— PDFDocument + PDFPage.thumbnail(of:for:)。
    // 系统件自己处理 mediaBox / 页面旋转 / 裁剪 / 白底，比原来 CGPDFDocument + 离屏上下文
    // 手绘 320pt 页面再缩（UI/Drawing/TiebaPdfThumbnail.swift，已删）短得多，且旋转页现在是正的。
    guard let document = PDFDocument(url: fileURL), let page = document.page(at: 0) else { return nil }
    let pageBounds = page.bounds(for: .mediaBox)
    guard pageBounds.width > 0, pageBounds.height > 0 else { return nil }
    // 按页面宽高比要缩略图：thumbnail 会把整页等比画进给定尺寸，不加边也不裁角。
    let fitted = pageBounds.size.fitted(boxSize)
    let pageImage = page.thumbnail(of: fitted, for: .mediaBox)
    // scale 2：图标最多显示到 ~192px，2x 足够且比默认屏幕 scale（3x）省 55% 位图。
    // clear: true —— 下面按圆角路径裁剪，路径外的角必须保持透明（否则缓冲未零化会漏脏像素）。
    guard let bitmap = TiebaBitmapContext(size: boxSize, scale: 2.0, clear: true) else { return nil }
    bitmap.withContext { context in
      // 圆角 12：按圆角矩形路径裁剪后绘制，三个角都透明（原 TiebaImageCorners 四角遮罩已删，
      // 系统 UIBezierPath 等价替代）。
      context.addPath(UIBezierPath(roundedRect: CGRect(origin: .zero, size: boxSize), cornerRadius: 12.0).cgPath)
      context.clip()
      UIGraphicsPushContext(context)
      defer { UIGraphicsPopContext() }
      // 白底：PDF 页面本身没有背景，铺白才能在任何外观下面板里看清。
      UIColor.white.setFill()
      context.fill(CGRect(origin: .zero, size: boxSize))
      pageImage.draw(in: CGRect(
        x: (box - fitted.width) / 2.0,
        y: (box - fitted.height) / 2.0,
        width: fitted.width,
        height: fitted.height
      ))
    }

    return bitmap.generateImage()
  }

  /// iPad 锚点（两份 present 共用；无箭头居中展开，避免同一 App 两种面板形态）。
  private static func applyPopover(
    to controller: UIActivityViewController,
    presenter: UIViewController,
    sourceRect: CGRect?
  ) {
    guard let popover = controller.popoverPresentationController else { return }
    // iPad：必须给锚点，否则 present 崩溃；无箭头居中展开（查看器既有形态）。
    popover.sourceView = presenter.view
    popover.sourceRect = sourceRect ?? CGRect(
      x: presenter.view.bounds.midX,
      y: presenter.view.bounds.maxY - 44,
      width: 1,
      height: 1
    )
    popover.permittedArrowDirections = []
  }

  // MARK: - 预热（把系统侧首次构建面板的成本挪出关键路径）

  /// 是否已预热（幂等闸：只有"系统还没查过分享扩展"的首次预热有意义）。
  private static var prewarmed = false

  /// 预热系统分享面板。**为什么需要**：`UIActivityViewController` 的首次构建不等同
  /// 于普通 VC——它要等系统把可用的分享扩展查出来（进程外 sharesheet 服务 +
  /// pluginkit 扩展发现 + 图标解码），这笔成本正落在「用户点分享 → 面板出现」之间，
  /// 是本仓改不动的那一段（系统件）；之后同一份列表由系统缓存。
  /// 做法：建一个同形态的面板并让它 `loadViewIfNeeded()`——**不挂视图树、不 present**，
  /// 随即释放，只把系统那次查询提前到用户还在看菜单 / 等转场的时候。
  /// 幂等且不阻塞调用方：只置闸，构建推到下一拍主队列（调用点都在触摸回调里）。
  static func prewarm() {
    guard !prewarmed else { return }
    prewarmed = true
    Task { @MainActor in
      let controller = UIActivityViewController(activityItems: ["tieba"], applicationActivities: nil)
      controller.loadViewIfNeeded()
    }
  }

}
