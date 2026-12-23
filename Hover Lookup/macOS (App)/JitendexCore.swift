import AppKit
import Foundation
import SQLite3
import os.log

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SharedBundleResource {
    static let extensionAppexName = "Jitendex Hover Lookup Extension.appex"

    static func url(forResource name: String, withExtension ext: String) -> URL? {
        if let mainURL = Bundle.main.url(forResource: name, withExtension: ext) {
            return mainURL
        }
        if let plugInsURL = Bundle.main.builtInPlugInsURL {
            let extResourceURL = plugInsURL
                .appendingPathComponent(extensionAppexName)
                .appendingPathComponent("Contents/Resources")
                .appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: extResourceURL.path) {
                return extResourceURL
            }
        }
        return nil
    }
}

struct AccentPreset {
    let name: String
    let hex: String
    let bgHex: String
    let color: NSColor
    let bgColor: NSColor
}

enum AppTheme {
    static let presets: [AccentPreset] = [
        AccentPreset(name: "Red", hex: "#991b1b", bgHex: "#e0b3cf", color: NSColor(hex: "#991b1b"), bgColor: NSColor(hex: "#e0b3cf")),
        AccentPreset(name: "Green", hex: "#166534", bgHex: "#9ad4d1", color: NSColor(hex: "#166534"), bgColor: NSColor(hex: "#9ad4d1")),
        AccentPreset(name: "Yellow", hex: "#92400e", bgHex: "#d6c0aa", color: NSColor(hex: "#92400e"), bgColor: NSColor(hex: "#d6c0aa")),
        AccentPreset(name: "Blue", hex: "#103077", bgHex: "#bcd0ff", color: NSColor(hex: "#103077"), bgColor: NSColor(hex: "#bcd0ff")),
        AccentPreset(name: "Magenta", hex: "#6b21a8", bgHex: "#d6c2ef", color: NSColor(hex: "#6b21a8"), bgColor: NSColor(hex: "#d6c2ef")),
        AccentPreset(name: "Cyan", hex: "#0f766e", bgHex: "#a7d7ee", color: NSColor(hex: "#0f766e"), bgColor: NSColor(hex: "#a7d7ee"))
    ]

    static let defaultHex = "#166534"

    static func color(for hex: String) -> NSColor {
        return presets.first(where: { $0.hex == hex.lowercased() })?.color ?? presets[1].color
    }

    static func bgColor(for hex: String) -> NSColor {
        return presets.first(where: { $0.hex == hex.lowercased() })?.bgColor ?? presets[1].bgColor
    }
}

extension NSColor {
    convenience init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

struct LookupMatch {
    let expression: String
    let reading: String
    let altReading: String?
    let surface: String
    let senses: [[String]]
    let startOffset: Int
    let matchLength: Int
    let rank: Int?
}

// MARK: - Yomitan Japanese Deinflector

private struct YomitanTransformFile: Decodable {
    let conditionFlags: [String: UInt32]
    let rules: [YomitanRule]
}

private struct YomitanRule: Decodable {
    let t: Int      // 0 = suffix, 1 = wholeWord
    let i: String   // inflected text/suffix
    let o: String   // deinflected replacement
    let ci: UInt32  // conditionsIn bitmask
    let co: UInt32  // conditionsOut bitmask
}

struct DeinflectionCandidate {
    let text: String
    let conditions: UInt32
}

final class YomitanDeinflector {
    static let shared = YomitanDeinflector()

    private var conditionFlags: [String: UInt32] = [:]
    private var suffixRulesByLastChar: [Character: [YomitanRule]] = [:]
    private var wholeWordRules: [String: [YomitanRule]] = [:]

    init(jsonURL: URL? = SharedBundleResource.url(forResource: "yomitan_ja_transforms", withExtension: "json")) {
        guard let url = jsonURL,
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(YomitanTransformFile.self, from: data) else {
            os_log(.error, "Failed to load yomitan_ja_transforms.json")
            return
        }
        self.conditionFlags = parsed.conditionFlags
        for rule in parsed.rules {
            if rule.t == 1 {
                wholeWordRules[rule.i, default: []].append(rule)
            } else if let last = rule.i.last {
                suffixRulesByLastChar[last, default: []].append(rule)
            }
        }
    }

    func maskForRulesString(_ rulesStr: String) -> UInt32 {
        guard !rulesStr.isEmpty else { return 0 }
        var mask: UInt32 = 0
        for part in rulesStr.split(separator: " ") {
            if let flag = conditionFlags[String(part)] {
                mask |= flag
            }
        }
        return mask
    }

    func deinflect(_ source: String) -> [DeinflectionCandidate] {
        var results: [DeinflectionCandidate] = [DeinflectionCandidate(text: source, conditions: 0)]
        var visited: Set<String> = ["\(source)\u{0}0"]
        var index = 0

        while index < results.count && results.count < 256 {
            let current = results[index]
            index += 1

            let text = current.text
            let cond = current.conditions

            if let ww = wholeWordRules[text] {
                for rule in ww {
                    if cond != 0 && (cond & rule.ci) == 0 { continue }
                    let key = "\(rule.o)\u{0}\(rule.co)"
                    if visited.insert(key).inserted {
                        results.append(DeinflectionCandidate(text: rule.o, conditions: rule.co))
                    }
                }
            }

            guard let lastChar = text.last, let rules = suffixRulesByLastChar[lastChar] else { continue }
            for rule in rules {
                if cond != 0 && (cond & rule.ci) == 0 { continue }
                guard text.count > rule.i.count, text.hasSuffix(rule.i) else { continue }
                let nextText = String(text.dropLast(rule.i.count)) + rule.o
                let key = "\(nextText)\u{0}\(rule.co)"
                if visited.insert(key).inserted {
                    results.append(DeinflectionCandidate(text: nextText, conditions: rule.co))
                }
            }
        }

        return results
    }
}

// MARK: - Bundled SQLite Store

final class JitendexStore {
    static let shared = JitendexStore()

    private var dictDB: OpaquePointer?
    private var freqDB: OpaquePointer?
    private let deinflector: YomitanDeinflector
    private let queue = DispatchQueue(label: "com.local.JitendexSystemHover.sqlite")

    init(
        dictURL: URL? = SharedBundleResource.url(forResource: "jitendex_clean", withExtension: "sqlite"),
        freqURL: URL? = SharedBundleResource.url(forResource: "freq_index", withExtension: "sqlite"),
        deinflector: YomitanDeinflector = .shared
    ) {
        self.deinflector = deinflector
        if let dictURL = dictURL {
            if sqlite3_open_v2(dictURL.path, &dictDB, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
                os_log(.error, "Failed to open jitendex_clean.sqlite")
                dictDB = nil
            }
        }
        if let freqURL = freqURL {
            if sqlite3_open_v2(freqURL.path, &freqDB, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
                os_log(.error, "Failed to open freq_index.sqlite")
                freqDB = nil
            }
        }
    }

    deinit {
        if let dictDB = dictDB { sqlite3_close(dictDB) }
        if let freqDB = freqDB { sqlite3_close(freqDB) }
    }

    func lookupLongestMatch(in text: String, cursor: Int) -> LookupMatch? {
        return queue.sync {
            guard dictDB != nil else { return nil }
            let chars = Array(text)
            guard !chars.isEmpty else { return nil }

            let clampedCursor = max(0, min(chars.count - 1, cursor))
            let minStart = max(0, clampedCursor - 8)
            var best: LookupMatch?
            var bestLen = 0
            var bestStart = -1

            for start in minStart...clampedCursor {
                let minLen = clampedCursor - start + 1
                let maxLen = min(16, chars.count - start)
                if maxLen < minLen || maxLen < bestLen { continue }

                for length in stride(from: maxLen, through: max(minLen, bestLen), by: -1) {
                    let surface = String(chars[start..<(start + length)])
                    let candidates = deinflector.deinflect(surface)
                    for candidate in candidates {
                        if let entry = fetchBestEntry(
                            expression: candidate.text,
                            requiredConditions: candidate.conditions
                        ) {
                            if length > bestLen || (length == bestLen && start > bestStart) {
                                best = LookupMatch(
                                    expression: entry.expression,
                                    reading: entry.reading,
                                    altReading: entry.altReading,
                                    surface: surface,
                                    senses: entry.senses,
                                    startOffset: start,
                                    matchLength: length,
                                    rank: entry.rank
                                )
                                bestLen = length
                                bestStart = start
                            }
                            break
                        }
                    }
                    if bestLen == length && bestStart == start { break }
                }
            }
            return best
        }
    }

    private func fetchBestEntry(expression: String, requiredConditions: UInt32) -> (expression: String, reading: String, altReading: String?, senses: [[String]], rank: Int?)? {
        if let entry = queryEntries(column: "expression", value: expression, requiredConditions: requiredConditions) {
            return entry
        }
        if JapaneseText.isKanaOnly(expression) {
            return queryEntries(column: "reading", value: expression, requiredConditions: requiredConditions)
        }
        return nil
    }

    private func queryEntries(column: String, value: String, requiredConditions: UInt32) -> (expression: String, reading: String, altReading: String?, senses: [[String]], rank: Int?)? {
        guard let db = dictDB else { return nil }
        let sql = "SELECT expression, reading, score, rules, senses_json FROM entries WHERE \(column) = ? ORDER BY score DESC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, value, -1, SQLITE_TRANSIENT)

        var rows: [(expr: String, reading: String, score: Int, sensesJSON: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let expr = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let reading = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let score = Int(sqlite3_column_int(stmt, 2))
            let rulesStr = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let sensesJSON = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "[]"

            if requiredConditions != 0 {
                let entryMask = deinflector.maskForRulesString(rulesStr)
                if (requiredConditions & entryMask) == 0 { continue }
            }
            rows.append((expr, reading, score, sensesJSON))
        }
        guard !rows.isEmpty else { return nil }

        let ranked = rows.map { row -> (row: (expr: String, reading: String, score: Int, sensesJSON: String), rank: Int?) in
            let r = fetchReadingRank(expression: row.expr, reading: row.reading) ?? fetchExprRank(expression: row.expr)
            return (row, r)
        }.sorted { a, b in
            let ra = a.rank ?? Int.max
            let rb = b.rank ?? Int.max
            if ra != rb { return ra < rb }
            return a.row.score > b.row.score
        }

        let best = ranked[0].row
        let bestRank = ranked[0].rank
        let altReading = ranked.dropFirst().first(where: { !$0.row.reading.isEmpty && $0.row.reading != best.reading })?.row.reading

        let senses = (try? JSONSerialization.jsonObject(with: Data(best.sensesJSON.utf8))) as? [[String]] ?? []
        return (best.expr, best.reading, altReading, senses, bestRank)
    }

    private func fetchExprRank(expression: String) -> Int? {
        guard let db = freqDB else { return nil }
        let sql = "SELECT rank FROM freqs WHERE expression = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, expression, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return nil
    }

    private func fetchReadingRank(expression: String, reading: String) -> Int? {
        guard let db = freqDB else { return nil }
        let sql = "SELECT rank FROM reading_freqs WHERE expression = ? AND reading = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, expression, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, reading, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return nil
    }
}

// MARK: - Japanese Text Helpers

nonisolated enum JapaneseText {
    static func isKanji(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) || v == 0x3005 {
                return true
            }
        }
        return false
    }

    static func containsJapanese(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) || v == 0x3005 {
                return true
            }
        }
        return false
    }

    static func containsKanji(_ s: String) -> Bool {
        return s.contains(where: { isKanji($0) })
    }

    static func isKanaOnly(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if !(0x3040...0x309F).contains(v) && !(0x30A0...0x30FF).contains(v) {
                return false
            }
        }
        return true
    }

    static func toHiragana(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0x30A1...0x30F6).contains(v), let h = UnicodeScalar(v - 0x60) {
                out.unicodeScalars.append(h)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func stripOkuriganaReading(expression: String, reading: String) -> String {
        guard containsKanji(expression), !reading.isEmpty else { return "" }
        let eChars = Array(expression)
        let rChars = Array(reading)
        var eStart = 0, rStart = 0
        var eEnd = eChars.count, rEnd = rChars.count

        while eStart < eEnd && rStart < rEnd && !isKanji(eChars[eStart]) &&
              toHiragana(String(eChars[eStart])) == toHiragana(String(rChars[rStart])) {
            eStart += 1
            rStart += 1
        }
        while eEnd > eStart && rEnd > rStart && !isKanji(eChars[eEnd - 1]) &&
              toHiragana(String(eChars[eEnd - 1])) == toHiragana(String(rChars[rEnd - 1])) {
            eEnd -= 1
            rEnd -= 1
        }
        return String(rChars[rStart..<rEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the character range (within surface) covering only the kanji span.
    static func kanjiSubrange(in surface: String) -> Range<Int>? {
        let chars = Array(surface)
        var start = 0
        var end = chars.count
        while start < end && !isKanji(chars[start]) { start += 1 }
        while end > start && !isKanji(chars[end - 1]) { end -= 1 }
        return start < end ? start..<end : nil
    }
}
