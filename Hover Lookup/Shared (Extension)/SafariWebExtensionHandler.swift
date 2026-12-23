import SafariServices
import SQLite3
import os.log

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Yomitan Japanese Deinflector (loaded from yomitan_ja_transforms.json)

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
    let conditions: UInt32 // 0 means original un-deinflected surface (any POS allowed)
}

final class YomitanDeinflector {
    static let shared = YomitanDeinflector()

    private var conditionFlags: [String: UInt32] = [:]
    private var suffixRulesByLastChar: [Character: [YomitanRule]] = [:]
    private var wholeWordRules: [String: [YomitanRule]] = [:]

    init(jsonURL: URL? = Bundle.main.url(forResource: "yomitan_ja_transforms", withExtension: "json")) {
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
        // Track (text, conditions) visited to avoid duplicate states & cycles.
        var visited: Set<String> = ["\(source)\u{0}0"]
        var index = 0

        while index < results.count && results.count < 256 {
            let current = results[index]
            index += 1

            let text = current.text
            let cond = current.conditions

            // 1. Whole-word rules
            if let ww = wholeWordRules[text] {
                for rule in ww {
                    if cond != 0 && (cond & rule.ci) == 0 { continue }
                    let key = "\(rule.o)\u{0}\(rule.co)"
                    if visited.insert(key).inserted {
                        results.append(DeinflectionCandidate(text: rule.o, conditions: rule.co))
                    }
                }
            }

            // 2. Suffix rules indexed by last character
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

// MARK: - Bundled SQLite Store (Jitendex + jiten_freq_global)

final class JitendexStore {
    static let shared = JitendexStore()

    private var dictDB: OpaquePointer?
    private var freqDB: OpaquePointer?
    private let deinflector: YomitanDeinflector
    private let queue = DispatchQueue(label: "com.local.JitendexHoverLookup.sqlite")

    init(
        dictURL: URL? = Bundle.main.url(forResource: "jitendex_clean", withExtension: "sqlite"),
        freqURL: URL? = Bundle.main.url(forResource: "freq_index", withExtension: "sqlite"),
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

    func lookupLongestMatch(in text: String, cursor: Int = 0) -> [String: Any]? {
        return queue.sync {
            guard dictDB != nil else { return nil }
            let chars = Array(text)
            guard !chars.isEmpty else { return nil }

            let clampedCursor = max(0, min(chars.count - 1, cursor))
            let minStart = max(0, clampedCursor - 8)
            var best: [String: Any]? = nil
            var bestLen = 0
            var bestStart = -1

            // Try every starting position up to the cursor so hovering/tapping ANY
            // character inside a word returns the longest Jitendex match covering it.
            for start in minStart...clampedCursor {
                let minLen = clampedCursor - start + 1
                let maxLen = min(16, chars.count - start)
                if maxLen < minLen || maxLen < bestLen { continue }

                for length in stride(from: maxLen, through: max(minLen, bestLen), by: -1) {
                    let surface = String(chars[start..<(start + length)])
                    let candidates = deinflector.deinflect(surface)
                    var found: [String: Any]? = nil
                    for candidate in candidates {
                        if let entry = fetchBestEntry(
                            expression: candidate.text,
                            requiredConditions: candidate.conditions
                        ) {
                            found = entry
                            break
                        }
                    }
                    if var result = found {
                        if length > bestLen || (length == bestLen && start > bestStart) {
                            result["startOffset"] = start
                            result["matchLength"] = length
                            result["surface"] = surface
                            best = result
                            bestLen = length
                            bestStart = start
                        }
                        break
                    }
                }
            }
            return best
        }
    }

    private func fetchBestEntry(expression: String, requiredConditions: UInt32) -> [String: Any]? {
        if let entry = queryEntries(column: "expression", value: expression, requiredConditions: requiredConditions) {
            return entry
        }
        // Kana-written words (e.g. せわしない -> 忙しない) are stored under `reading`.
        if isKanaOnly(expression) {
            return queryEntries(column: "reading", value: expression, requiredConditions: requiredConditions)
        }
        return nil
    }

    private func isKanaOnly(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        for scalar in s.unicodeScalars {
            let v = scalar.value
            let isHira = (0x3040...0x309F).contains(v)
            let isKata = (0x30A0...0x30FF).contains(v)
            if !isHira && !isKata {
                return false
            }
        }
        return true
    }

    private func queryEntries(column: String, value: String, requiredConditions: UInt32) -> [String: Any]? {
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

            // Validate part-of-speech / inflection conditions for deinflected candidates.
            if requiredConditions != 0 {
                let entryMask = deinflector.maskForRulesString(rulesStr)
                if (requiredConditions & entryMask) == 0 {
                    continue
                }
            }
            rows.append((expr, reading, score, sensesJSON))
        }
        guard !rows.isEmpty else { return nil }

        // Choose most common reading according to freq_index.sqlite when multiple exist,
        // and also track the second most common distinct reading.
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
        var payload: [String: Any] = [
            "expression": best.expr,
            "reading": best.reading,
            "senses": senses
        ]
        if let alt = altReading {
            payload["altReading"] = alt
        }
        if let rank = bestRank {
            payload["rank"] = rank
        }
        return payload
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

class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = request?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let action = message?["action"] as? String ?? ""

        let response = NSExtensionItem()
        if action == "lookup", let text = message?["text"] as? String {
            let cursor = (message?["cursor"] as? NSNumber)?.intValue ?? 0
            if let match = JitendexStore.shared.lookupLongestMatch(in: text, cursor: cursor) {
                response.userInfo = [SFExtensionMessageKey: ["ok": true, "match": match]]
            } else {
                response.userInfo = [SFExtensionMessageKey: ["ok": true, "match": NSNull()]]
            }
        } else {
            response.userInfo = [SFExtensionMessageKey: ["ok": false, "error": "Unsupported action"]]
        }

        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
