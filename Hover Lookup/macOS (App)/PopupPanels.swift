import AppKit

final class FloatingCardPanel: NSPanel {
    let effectView = NSVisualEffectView()
    let label = NSTextField(wrappingLabelWithString: "")

    init(cornerRadius: CGFloat) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 28),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false

        effectView.material = .hudWindow
        effectView.state = .active
        effectView.blendingMode = .behindWindow
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = cornerRadius
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1.0
        effectView.layer?.borderColor = NSColor.black.withAlphaComponent(0.1).cgColor

        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping

        effectView.addSubview(label)
        contentView = effectView
    }

    func applyGlassStyle(liquidGlass: Bool) {
        effectView.appearance = NSAppearance(named: .aqua)
        if liquidGlass {
            effectView.material = .popover
            effectView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.58).cgColor
            effectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        } else {
            effectView.material = .sheet
            effectView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.94).cgColor
            effectView.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
        }
    }
}

final class HighlightPanel: NSPanel {
    private let box = NSView()

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false

        box.wantsLayer = true
        box.layer?.cornerRadius = 4
        box.layer?.masksToBounds = true
        contentView = box
    }

    func show(rect: NSRect, color: NSColor) {
        box.layer?.backgroundColor = color.withAlphaComponent(0.32).cgColor
        setFrame(rect.insetBy(dx: -2, dy: -1), display: true)
        orderFrontRegardless()
    }
}

final class PopupController {
    private let highlightPanel = HighlightPanel()
    private let furiganaPanel = FloatingCardPanel(cornerRadius: 6)
    private let altFuriganaPanel = FloatingCardPanel(cornerRadius: 6)
    private let definitionPanel = FloatingCardPanel(cornerRadius: 8)

    var accentHex: String = AppTheme.defaultHex
    var liquidGlass: Bool = true
    var fontSize: CGFloat = 14.0

    func hide() {
        highlightPanel.orderOut(nil)
        furiganaPanel.orderOut(nil)
        altFuriganaPanel.orderOut(nil)
        definitionPanel.orderOut(nil)
    }

    func show(match: LookupMatch, wordScreenRect: NSRect, kanjiScreenRect: NSRect?, isVertical: Bool = false) {
        let accentColor = AppTheme.color(for: accentHex)
        let highlightColor = AppTheme.bgColor(for: accentHex)
        highlightPanel.show(rect: wordScreenRect, color: highlightColor)
        furiganaPanel.applyGlassStyle(liquidGlass: liquidGlass)
        altFuriganaPanel.applyGlassStyle(liquidGlass: liquidGlass)
        definitionPanel.applyGlassStyle(liquidGlass: liquidGlass)

        var rightAvoidX = wordScreenRect.maxX
        // 1. Furigana pill (above kanji for horizontal; vertically on right for vertical text)
        let furiText = JapaneseText.stripOkuriganaReading(expression: match.expression, reading: match.reading)
        let furiToShow = furiText.isEmpty ? "" : furiText
        let altRaw = match.altReading.map { JapaneseText.stripOkuriganaReading(expression: match.expression, reading: $0) } ?? ""
        let altToShow = (!altRaw.isEmpty && altRaw != furiToShow) ? altRaw : ""
        if !furiToShow.isEmpty {
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            if isVertical {
                para.lineSpacing = 0
                para.maximumLineHeight = fontSize + 1
            }
            let primaryAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: accentColor,
                .paragraphStyle: para
            ]
            let altAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor(hex: "#1d1d1f"),
                .paragraphStyle: para
            ]
            let primaryDisplay = isVertical
                ? furiToShow.map { $0 == "ー" ? "｜" : String($0) }.joined(separator: "\n")
                : furiToShow
            furiganaPanel.label.attributedStringValue = NSAttributedString(string: primaryDisplay, attributes: primaryAttrs)
            let fit = furiganaPanel.label.sizeThatFits(NSSize(width: isVertical ? 60 : 260, height: isVertical ? 400 : 60))
            let padX: CGFloat = isVertical ? 4 : 6
            let padY: CGFloat = isVertical ? 6 : 2
            let w = ceil(fit.width + padX * 2)
            let h = ceil(fit.height + padY * 2)
            furiganaPanel.label.frame = NSRect(x: padX, y: padY, width: fit.width, height: fit.height)

            let anchor = kanjiScreenRect ?? wordScreenRect
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) ?? NSScreen.main
            let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            var x: CGFloat
            var y: CGFloat
            if isVertical {
                x = anchor.maxX + 3
                if x + w > vf.maxX - 6 {
                    x = max(vf.minX + 6, anchor.minX - w - 3)
                }
                y = anchor.midY - h / 2
                y = max(vf.minY + 6, min(vf.maxY - h - 6, y))
            } else {
                x = anchor.midX - w / 2
                x = max(vf.minX + 6, min(vf.maxX - w - 6, x))
                y = anchor.maxY + 2
                if y + h > vf.maxY - 4 {
                    y = anchor.minY - h - 2
                }
            }
            let primaryFrame = NSRect(x: round(x), y: round(y), width: w, height: h)
            furiganaPanel.setFrame(primaryFrame, display: true)
            furiganaPanel.orderFrontRegardless()
            if isVertical {
                rightAvoidX = max(rightAvoidX, primaryFrame.maxX)
            }

            // Optional separate pill for the second most common reading.
            if !altToShow.isEmpty {
                let altDisplay = isVertical
                    ? altToShow.map { $0 == "ー" ? "｜" : String($0) }.joined(separator: "\n")
                    : altToShow
                altFuriganaPanel.label.attributedStringValue = NSAttributedString(string: altDisplay, attributes: altAttrs)
                let altFit = altFuriganaPanel.label.sizeThatFits(NSSize(width: isVertical ? 60 : 260, height: isVertical ? 400 : 60))
                let aw = ceil(altFit.width + padX * 2)
                let ah = ceil(altFit.height + padY * 2)
                altFuriganaPanel.label.frame = NSRect(x: padX, y: padY, width: altFit.width, height: altFit.height)

                let gap: CGFloat = 4
                var ax: CGFloat
                var ay: CGFloat
                if isVertical {
                    ax = primaryFrame.minX
                    ay = primaryFrame.minY - ah - gap
                    if ay < vf.minY + 6 {
                        ay = min(vf.maxY - ah - 6, primaryFrame.maxY + gap)
                    }
                } else {
                    ax = primaryFrame.maxX + gap
                    if ax + aw > vf.maxX - 6 {
                        ax = max(vf.minX + 6, primaryFrame.minX - aw - gap)
                    }
                    ay = primaryFrame.minY
                }
                let altFrame = NSRect(x: round(ax), y: round(ay), width: aw, height: ah)
                altFuriganaPanel.setFrame(altFrame, display: true)
                altFuriganaPanel.orderFrontRegardless()
                if isVertical {
                    rightAvoidX = max(rightAvoidX, altFrame.maxX)
                }
            } else {
                altFuriganaPanel.orderOut(nil)
            }
        } else {
            furiganaPanel.orderOut(nil)
            altFuriganaPanel.orderOut(nil)
        }

        // 2. Compact definition card centered below the word (max 3 senses, 2 glosses each, dot bullets)
        let senses = Array(match.senses.prefix(3))
        if !senses.isEmpty {
            let attrStr = NSMutableAttributedString()
            let textColor = NSColor(hex: "#1d1d1f")
            let dotColor = NSColor(hex: "#8e8e93")
            let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
            let dotFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 2

            for (idx, glosses) in senses.enumerated() {
                if idx > 0 {
                    attrStr.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                }
                if senses.count > 1 {
                    attrStr.append(NSAttributedString(string: "• ", attributes: [
                        .font: dotFont,
                        .foregroundColor: dotColor,
                        .paragraphStyle: para
                    ]))
                }
                let line = glosses.prefix(2).joined(separator: "; ")
                attrStr.append(NSAttributedString(string: line, attributes: [
                    .font: font,
                    .foregroundColor: textColor,
                    .paragraphStyle: para
                ]))
            }

            definitionPanel.label.attributedStringValue = attrStr
            let maxWidth: CGFloat = 240
            let fit = definitionPanel.label.sizeThatFits(NSSize(width: maxWidth, height: 300))
            let padX: CGFloat = 8
            let padY: CGFloat = 5
            let w = ceil(fit.width + padX * 2)
            let h = ceil(fit.height + padY * 2)
            definitionPanel.label.frame = NSRect(x: padX, y: padY, width: fit.width, height: fit.height)

            let screen = NSScreen.screens.first(where: { $0.frame.intersects(wordScreenRect) }) ?? NSScreen.main
            let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            var x: CGFloat
            var y: CGFloat
            if isVertical {
                x = wordScreenRect.minX - w - 8
                if x < vf.minX + 6 {
                    x = min(vf.maxX - w - 6, rightAvoidX + 8)
                }
                y = wordScreenRect.midY - h / 2
                y = max(vf.minY + 6, min(vf.maxY - h - 6, y))
            } else {
                x = wordScreenRect.midX - w / 2
                x = max(vf.minX + 6, min(vf.maxX - w - 6, x))
                y = wordScreenRect.minY - h - 4
                if y < vf.minY + 6 {
                    y = wordScreenRect.maxY + 28
                }
            }
            definitionPanel.setFrame(NSRect(x: round(x), y: round(y), width: w, height: h), display: true)
            definitionPanel.orderFrontRegardless()
        } else {
            definitionPanel.orderOut(nil)
        }
    }
}
