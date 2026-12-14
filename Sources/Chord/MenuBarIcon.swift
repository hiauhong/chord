import AppKit
import CoreText

/// 菜单栏图标：`⌘` + 上标 `x`，渲成模板图交给系统上色。
///
/// 为什么不用 `⌘x` 这一串文字：`x` 会和 `⌘` 齐平，看上去不像上标。
/// 这里把 `x` 单独画、按 `⌘` 墨迹高度的 8% 抬起来，`x` 顶高出 `⌘` —— 和 app 图标同一个写法。
/// 两段文字拼在同一张图里；系统只认 alpha，颜色与高亮仍归按钮自己管。
enum MenuBarIcon {
    /// `⌘` 字号。量过：16pt 夹在一排 18~20pt 的第三方图标里刚好（见开发笔记）。
    static let commandSize: CGFloat = 16
    /// 上标 `x` 相对 `⌘` 的字号。
    static let superscriptScale: CGFloat = 0.62
    /// `x` 顶高出 `⌘` 顶多少（按 `⌘` 的墨迹高度算）。
    static let superscriptRise: CGFloat = 0.08
    /// `x` 排在 `⌘` 的 advance 之后，再留这一点缝。
    static let gap: CGFloat = 0.02
    /// 画布沿用旧图（`⌘x` 一行文字的排版盒）的 21×21：
    /// 菜单栏占位和 `⚠️` 角标的位置都按它算，别跟着字形变。
    static let canvasSize = NSSize(width: 21, height: 21)

    /// 已授权时的图标。未授权由 `StatusWarningOverlay` 另叠角标。
    static func template() -> NSImage {
        let commandFont = NSFont.systemFont(ofSize: commandSize)
        let supFont = NSFont.systemFont(ofSize: commandSize * superscriptScale)
        let command = ink("⌘", font: commandFont)
        let sup = ink("x", font: supFont)

        let supX = command.advance + commandSize * gap
        let rise = command.rect.height * superscriptRise
        let supBaseline = command.rect.maxY + rise - sup.rect.height

        // 整个字形块在画布里横向居中；纵向让 `⌘` 的墨迹中心落在画布中线 ——
        // `x` 抬高会把包围盒往上撑，不按 `⌘` 对齐的话图标会整体下沉。
        let left = command.rect.minX
        let right = supX + sup.rect.maxX
        let x0 = (canvasSize.width - (right - left)) / 2 - left
        let baseline = canvasSize.height / 2 - command.rect.midY

        let image = NSImage(size: canvasSize, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.black.cgColor)
            draw("⌘", font: commandFont, x: x0, baseline: baseline, in: context)
            draw("x", font: supFont, x: x0 + supX, baseline: baseline + supBaseline, in: context)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// 一行文字的墨迹框与 advance。用墨迹而不是排版盒：
    /// `x` 的抬升量按 `⌘` 的墨迹高度算，不掺行高。
    private static func ink(_ text: String, font: NSFont) -> (rect: CGRect, advance: CGFloat) {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: font]))
        let rect = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        return (rect, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    private static func draw(_ text: String, font: NSFont,
                             x: CGFloat, baseline: CGFloat, in context: CGContext) {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: font]))
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, context)
    }
}

/// 彩色角标独立绘制；点击继续由状态栏按钮处理。
final class StatusWarningOverlay: NSView {
    var iconSize = NSSize(width: 18, height: 18)

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let warning = "⚠️" as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10)]
        let size = warning.size(withAttributes: attributes)
        let iconRight = (bounds.width + iconSize.width) / 2
        let iconBottom = (bounds.height - iconSize.height) / 2
        warning.draw(at: NSPoint(x: iconRight - size.width + 2, y: max(0, iconBottom - 2)),
                     withAttributes: attributes)
    }
}
