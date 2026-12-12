import Foundation
import SwiftUI

public enum AnsiColor: Equatable, Hashable, Sendable {
    case `default`
    case indexed(UInt8)
    case rgb(UInt8, UInt8, UInt8)

    public func resolve(isForeground: Bool, theme: RexTheme) -> RexRGB {
        switch self {
        case .default:
            return isForeground ? theme.termFgRGB : theme.termBgRGB
        case .indexed(let idx):
            return Self.xterm256(idx, ansi16: theme.ansi16)
        case .rgb(let r, let g, let b):
            return RexRGB(r: r, g: g, b: b)
        }
    }

    public static func xterm256(_ index: UInt8, ansi16: [RexRGB]) -> RexRGB {
        let i = Int(index)
        if i < 16 {
            return i < ansi16.count ? ansi16[i] : RexRGB(hex: 0xD4D4D8)
        }
        if i < 232 {
            let offset = i - 16
            let rIdx = offset / 36
            let gIdx = (offset % 36) / 6
            let bIdx = offset % 6
            let ramp: [UInt8] = [0, 95, 135, 175, 215, 255]
            return RexRGB(r: ramp[rIdx], g: ramp[gIdx], b: ramp[bIdx])
        }
        let gray = UInt8(8 + (i - 232) * 10)
        return RexRGB(r: gray, g: gray, b: gray)
    }
}

public struct AnsiStyle: Equatable, Hashable, Sendable {
    public var fg: AnsiColor = .default
    public var bg: AnsiColor = .default
    public var bold: Bool = false
    public var dim: Bool = false
    public var italic: Bool = false
    public var underline: Bool = false
    public var inverse: Bool = false
    public var strikethrough: Bool = false

    public static let plain = AnsiStyle()

    public init(
        fg: AnsiColor = .default,
        bg: AnsiColor = .default,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        inverse: Bool = false,
        strikethrough: Bool = false
    ) {
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.italic = italic
        self.underline = underline
        self.inverse = inverse
        self.strikethrough = strikethrough
    }
}

public struct AnsiSpan: Equatable, Hashable, Sendable {
    public let text: String
    public let style: AnsiStyle

    public init(text: String, style: AnsiStyle) {
        self.text = text
        self.style = style
    }
}

public struct ParsedTerminalLine: Identifiable, Equatable, Sendable {
    public let id: Int
    public let spans: [AnsiSpan]
    public let plainText: String

    public init(id: Int, spans: [AnsiSpan], plainText: String) {
        self.id = id
        self.spans = spans
        self.plainText = plainText
    }

    public func attributedString(theme: RexTheme, fontSize: CGFloat) -> AttributedString {
        guard !spans.isEmpty else {
            var empty = AttributedString(" ")
            empty.font = .system(size: fontSize, weight: .regular, design: .monospaced)
            empty.foregroundColor = theme.termFg
            return empty
        }

        var result = AttributedString()
        for span in spans {
            var chunk = AttributedString(span.text)
            let style = span.style

            let weight: Font.Weight = style.bold ? .bold : .regular
            var font = Font.system(size: fontSize, weight: weight, design: .monospaced)
            if style.italic {
                font = font.italic()
            }
            chunk.font = font

            let resolvedFg: RexRGB
            let resolvedBg: RexRGB?
            if style.inverse {
                resolvedFg = style.bg.resolve(isForeground: false, theme: theme)
                resolvedBg = style.fg.resolve(isForeground: true, theme: theme)
            } else {
                resolvedFg = style.fg.resolve(isForeground: true, theme: theme)
                resolvedBg =
                    style.bg == .default
                    ? nil
                    : style.bg.resolve(isForeground: false, theme: theme)
            }

            let fgColor = resolvedFg.color
            chunk.foregroundColor = style.dim ? fgColor.opacity(0.62) : fgColor
            if let resolvedBg {
                chunk.backgroundColor = resolvedBg.color
            }
            if style.underline {
                chunk.underlineStyle = .single
            }
            if style.strikethrough {
                chunk.strikethroughStyle = .single
            }
            result.append(chunk)
        }
        return result
    }
}

/// Fast pure-Swift incremental ANSI/VT parser.
/// Handles 16-color, 256-color, 24-bit truecolor SGR, styles, CR overwrite, basic CSI erase/cursor,
/// and cleanly strips OSC / DCS / APC / PM / SOS control strings with zero raw escape leakage.
public struct AnsiParser: Sendable {
    private enum State: Sendable {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
        case stringConsume
        case stringEscape
        case charset
    }

    private struct Cell: Equatable, Sendable {
        var ch: Character
        var style: AnsiStyle
    }

    public let maxLines: Int
    private var state: State = .ground
    private var style: AnsiStyle = .plain
    private var csiBuffer: [UInt8] = []
    private var pendingUTF8: [UInt8] = []
    private var lines: [[Cell]] = [[]]
    private var cursorRow: Int = 0
    private var cursorCol: Int = 0
    private var baseLineID: Int = 0
    public private(set) var mode2004Hint: Bool?
    public private(set) var altScreenHint: Bool?

    public init(maxLines: Int = 10_000) {
        self.maxLines = max(100, maxLines)
    }

    public mutating func reset() {
        state = .ground
        style = .plain
        csiBuffer.removeAll(keepingCapacity: true)
        pendingUTF8.removeAll(keepingCapacity: true)
        lines = [[]]
        cursorRow = 0
        cursorCol = 0
        baseLineID += 100_000
    }

    public mutating func feed(_ text: String) {
        feed(Data(text.utf8))
    }

    public mutating func feed(_ data: Data) {
        guard !data.isEmpty else {
            return
        }
        var bytes: [UInt8]
        if pendingUTF8.isEmpty {
            bytes = [UInt8](data)
        } else {
            bytes = pendingUTF8
            bytes.append(contentsOf: data)
            pendingUTF8.removeAll(keepingCapacity: true)
        }

        var idx = 0
        let count = bytes.count
        while idx < count {
            let b = bytes[idx]
            switch state {
            case .ground:
                if b == 0x1B {
                    state = .escape
                    idx += 1
                } else if b == 0x0A {  // LF
                    newline()
                    idx += 1
                } else if b == 0x0D {  // CR
                    cursorCol = 0
                    idx += 1
                } else if b == 0x08 {  // BS
                    if cursorCol > 0 {
                        cursorCol -= 1
                    }
                    idx += 1
                } else if b == 0x09 {  // TAB
                    let spaces = 8 - (cursorCol % 8)
                    for _ in 0..<spaces {
                        putCharacter(" ")
                    }
                    idx += 1
                } else if b == 0x07 || b == 0x00 || b == 0x0E || b == 0x0F {
                    idx += 1
                } else if b < 0x20 {
                    idx += 1
                } else if b < 0x80 {
                    putCharacter(Character(UnicodeScalar(b)))
                    idx += 1
                } else {
                    let expectedLen = Self.utf8SequenceLength(lead: b)
                    if expectedLen == 0 {
                        idx += 1
                    } else if idx + expectedLen > count {
                        pendingUTF8.append(contentsOf: bytes[idx..<count])
                        return
                    } else {
                        let slice = bytes[idx..<(idx + expectedLen)]
                        if let str = String(bytes: slice, encoding: .utf8) {
                            for ch in str {
                                putCharacter(ch)
                            }
                        }
                        idx += expectedLen
                    }
                }

            case .escape:
                switch b {
                case 0x5B:  // [ -> CSI
                    csiBuffer.removeAll(keepingCapacity: true)
                    state = .csi
                case 0x5D:  // ] -> OSC
                    state = .osc
                case 0x50, 0x58, 0x5E, 0x5F:  // DCS, SOS, PM, APC
                    state = .stringConsume
                case 0x28, 0x29, 0x2A, 0x2B, 0x23:  // charset / DECALN
                    state = .charset
                case 0x63:  // RIS full reset
                    reset()
                default:
                    state = .ground
                }
                idx += 1

            case .charset:
                state = .ground
                idx += 1

            case .csi:
                if b >= 0x40 && b <= 0x7E {
                    dispatchCSI(finalByte: b)
                    state = .ground
                } else if b == 0x1B {
                    state = .escape
                } else if csiBuffer.count < 128 {
                    csiBuffer.append(b)
                }
                idx += 1

            case .osc:
                if b == 0x07 {
                    state = .ground
                } else if b == 0x1B {
                    state = .oscEscape
                }
                idx += 1

            case .oscEscape:
                if b == 0x5C {
                    state = .ground
                } else if b == 0x1B {
                    state = .oscEscape
                } else {
                    state = .osc
                }
                idx += 1

            case .stringConsume:
                if b == 0x1B {
                    state = .stringEscape
                }
                idx += 1

            case .stringEscape:
                if b == 0x5C {
                    state = .ground
                } else if b == 0x1B {
                    state = .stringEscape
                } else {
                    state = .stringConsume
                }
                idx += 1
            }
        }
    }

    public func snapshotLines() -> [ParsedTerminalLine] {
        var result: [ParsedTerminalLine] = []
        result.reserveCapacity(lines.count)
        for (offset, row) in lines.enumerated() {
            var spans: [AnsiSpan] = []
            var plain = ""
            plain.reserveCapacity(row.count)

            var currentText = ""
            var currentStyle: AnsiStyle?

            for cell in row {
                plain.append(cell.ch)
                if let active = currentStyle, active == cell.style {
                    currentText.append(cell.ch)
                } else {
                    if let active = currentStyle, !currentText.isEmpty {
                        spans.append(AnsiSpan(text: currentText, style: active))
                    }
                    currentText = String(cell.ch)
                    currentStyle = cell.style
                }
            }
            if let active = currentStyle, !currentText.isEmpty {
                spans.append(AnsiSpan(text: currentText, style: active))
            }

            result.append(
                ParsedTerminalLine(
                    id: baseLineID + offset,
                    spans: spans,
                    plainText: plain
                )
            )
        }
        return result
    }

    public static func parse(_ vt: String) -> [ParsedTerminalLine] {
        var parser = AnsiParser()
        parser.feed(vt)
        return parser.snapshotLines()
    }

    // MARK: - Cursor & Line Ops

    private mutating func ensureRow(_ row: Int) {
        while lines.count <= row {
            lines.append([])
        }
    }

    private mutating func newline() {
        cursorRow += 1
        cursorCol = 0
        ensureRow(cursorRow)
        if lines.count > maxLines {
            let overflow = lines.count - maxLines
            lines.removeFirst(overflow)
            baseLineID += overflow
            cursorRow = max(0, cursorRow - overflow)
        }
    }

    private mutating func putCharacter(_ ch: Character) {
        ensureRow(cursorRow)
        if cursorCol < lines[cursorRow].count {
            lines[cursorRow][cursorCol] = Cell(ch: ch, style: style)
        } else {
            if cursorCol > lines[cursorRow].count {
                let pad = cursorCol - lines[cursorRow].count
                lines[cursorRow].append(
                    contentsOf: repeatElement(Cell(ch: " ", style: .plain), count: pad)
                )
            }
            lines[cursorRow].append(Cell(ch: ch, style: style))
        }
        cursorCol += 1
    }

    // MARK: - CSI Dispatch

    private mutating func dispatchCSI(finalByte: UInt8) {
        let raw = String(bytes: csiBuffer, encoding: .ascii) ?? ""

        // Private DEC modes (`CSI ? ... h / l`)
        if raw.hasPrefix("?") {
            let modeStr = String(raw.dropFirst())
            let modes = modeStr.split(separator: ";").compactMap { Int($0) }
            let enabled = finalByte == 0x68  // 'h'
            let disabled = finalByte == 0x6C  // 'l'
            if enabled || disabled {
                for mode in modes {
                    if mode == 2004 {
                        mode2004Hint = enabled
                    } else if mode == 1049 || mode == 47 || mode == 1047 {
                        altScreenHint = enabled
                    }
                }
            }
            return
        }

        // Ignore secondary/other private prefixes (`>`, `<`, `=`) cleanly.
        if raw.first == ">" || raw.first == "<" || raw.first == "=" {
            return
        }

        switch finalByte {
        case 0x6D:  // 'm' SGR
            applySGR(raw)
        case 0x4B:  // 'K' EL - Erase in line
            let mode = parseSingleParam(raw, defaultValue: 0)
            ensureRow(cursorRow)
            switch mode {
            case 0:
                if cursorCol < lines[cursorRow].count {
                    lines[cursorRow].removeSubrange(cursorCol..<lines[cursorRow].count)
                }
            case 1:
                let end = min(cursorCol + 1, lines[cursorRow].count)
                for c in 0..<end {
                    lines[cursorRow][c] = Cell(ch: " ", style: .plain)
                }
            case 2:
                lines[cursorRow].removeAll(keepingCapacity: true)
            default:
                break
            }
        case 0x4A:  // 'J' ED - Erase in display
            let mode = parseSingleParam(raw, defaultValue: 0)
            switch mode {
            case 0:
                ensureRow(cursorRow)
                if cursorCol < lines[cursorRow].count {
                    lines[cursorRow].removeSubrange(cursorCol..<lines[cursorRow].count)
                }
                if cursorRow + 1 < lines.count {
                    lines.removeSubrange((cursorRow + 1)..<lines.count)
                }
            case 1:
                for r in 0..<min(cursorRow, lines.count) {
                    lines[r].removeAll(keepingCapacity: true)
                }
            case 2, 3:
                lines = [[]]
                cursorRow = 0
                cursorCol = 0
                baseLineID += 1000
            default:
                break
            }
        case 0x41:  // 'A' CUU
            let n = max(1, parseSingleParam(raw, defaultValue: 1))
            cursorRow = max(0, cursorRow - n)
        case 0x42:  // 'B' CUD
            let n = max(1, parseSingleParam(raw, defaultValue: 1))
            cursorRow = min(cursorRow + n, max(lines.count - 1, cursorRow + 1))
            ensureRow(cursorRow)
        case 0x43:  // 'C' CUF
            let n = max(1, parseSingleParam(raw, defaultValue: 1))
            cursorCol += n
        case 0x44:  // 'D' CUB
            let n = max(1, parseSingleParam(raw, defaultValue: 1))
            cursorCol = max(0, cursorCol - n)
        case 0x47:  // 'G' CHA
            let col = max(1, parseSingleParam(raw, defaultValue: 1))
            cursorCol = col - 1
        case 0x48, 0x66:  // 'H'/'f' CUP
            let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
            let row = max(1, Int(parts.first ?? "") ?? 1) - 1
            let col = max(1, Int(parts.count > 1 ? parts[1] : "") ?? 1) - 1
            cursorRow = min(row, maxLines - 1)
            cursorCol = min(col, 512)
            ensureRow(cursorRow)
        default:
            break
        }
    }

    private func parseSingleParam(_ raw: String, defaultValue: Int) -> Int {
        guard !raw.isEmpty else {
            return defaultValue
        }
        let first = raw.split(separator: ";").first ?? ""
        return Int(first) ?? defaultValue
    }

    private mutating func applySGR(_ raw: String) {
        if raw.isEmpty {
            style = .plain
            return
        }

        let tokens = raw.split(separator: ";", omittingEmptySubsequences: false)
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            if token.contains(":") {
                applyColonSGR(token)
                i += 1
                continue
            }
            let code = Int(token) ?? 0
            switch code {
            case 0:
                style = .plain
            case 1:
                style.bold = true
            case 2:
                style.dim = true
            case 3:
                style.italic = true
            case 4:
                style.underline = true
            case 7:
                style.inverse = true
            case 9:
                style.strikethrough = true
            case 21, 22:
                style.bold = false
                style.dim = false
            case 23:
                style.italic = false
            case 24:
                style.underline = false
            case 27:
                style.inverse = false
            case 29:
                style.strikethrough = false
            case 30...37:
                style.fg = .indexed(UInt8(code - 30))
            case 38:
                let consumed = parseExtendedColor(tokens: tokens, startIndex: i, isFg: true)
                i += consumed
            case 39:
                style.fg = .default
            case 40...47:
                style.bg = .indexed(UInt8(code - 40))
            case 48:
                let consumed = parseExtendedColor(tokens: tokens, startIndex: i, isFg: false)
                i += consumed
            case 49:
                style.bg = .default
            case 90...97:
                style.fg = .indexed(UInt8(code - 90 + 8))
            case 100...107:
                style.bg = .indexed(UInt8(code - 100 + 8))
            default:
                break
            }
            i += 1
        }
    }

    private mutating func parseExtendedColor(
        tokens: [Substring],
        startIndex: Int,
        isFg: Bool
    ) -> Int {
        guard startIndex + 1 < tokens.count, let mode = Int(tokens[startIndex + 1]) else {
            return 0
        }
        if mode == 5, startIndex + 2 < tokens.count, let idx = Int(tokens[startIndex + 2]) {
            let color = AnsiColor.indexed(UInt8(clamping: idx))
            if isFg {
                style.fg = color
            } else {
                style.bg = color
            }
            return 2
        }
        if mode == 2, startIndex + 4 < tokens.count {
            let r = UInt8(clamping: Int(tokens[startIndex + 2]) ?? 0)
            let g = UInt8(clamping: Int(tokens[startIndex + 3]) ?? 0)
            let b = UInt8(clamping: Int(tokens[startIndex + 4]) ?? 0)
            let color = AnsiColor.rgb(r, g, b)
            if isFg {
                style.fg = color
            } else {
                style.bg = color
            }
            return 4
        }
        return 0
    }

    private mutating func applyColonSGR(_ token: Substring) {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard let head = Int(parts.first ?? "") else {
            return
        }
        if head == 4 {
            let sub = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
            style.underline = sub != 0
            return
        }
        guard head == 38 || head == 48, parts.count >= 3, let mode = Int(parts[1]) else {
            return
        }
        let isFg = head == 38
        if mode == 5, let idx = Int(parts[2]) {
            let color = AnsiColor.indexed(UInt8(clamping: idx))
            if isFg { style.fg = color } else { style.bg = color }
        } else if mode == 2 {
            // Supports both `38:2:r:g:b` (5 parts) and ITU `38:2:colorspace:r:g:b` (6 parts).
            let base = parts.count >= 6 ? 3 : 2
            guard parts.count >= base + 3 else { return }
            let r = UInt8(clamping: Int(parts[base]) ?? 0)
            let g = UInt8(clamping: Int(parts[base + 1]) ?? 0)
            let b = UInt8(clamping: Int(parts[base + 2]) ?? 0)
            let color = AnsiColor.rgb(r, g, b)
            if isFg { style.fg = color } else { style.bg = color }
        }
    }

    private static func utf8SequenceLength(lead: UInt8) -> Int {
        if lead & 0xE0 == 0xC0 { return 2 }
        if lead & 0xF0 == 0xE0 { return 3 }
        if lead & 0xF8 == 0xF0 { return 4 }
        return 0
    }
}
