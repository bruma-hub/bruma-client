// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct ReportCredential: Sendable {
    public let logins: [String]
    public let password: String
    /// Host and port.
    public let server: String?

    public init(logins: [String], password: String, server: String? = nil) {
        self.logins = logins
        self.password = password
        self.server = server
    }
}

/// Removes from a problem report what must not leave the Mac. Passwords and tokens never pass. Unless the user wants
/// them, names of files, folders and accounts and the server address become stand-ins, the same one everywhere.
public struct ReportCleaner {
    static let removed = "[removed]"
    static let leftOut = "[left out]"

    let includesNames: Bool
    private let secrets: [String]
    /// By `key`.
    private var standIns: [String: String] = [:]
    /// Parts of names, which are looked for in the user's own text only.
    private var aliases: [String: String] = [:]
    private var identifiers: [String: String] = [:]
    private var labels: [Account.ID: String] = [:]
    /// By the name lists show and the server.
    private var listNames: [String: String] = [:]
    private var counts: [String: Int] = [:]

    public init(includesNames: Bool, credentials: [ReportCredential] = []) {
        self.includesNames = includesNames
        let forms = credentials.flatMap { credential -> [String] in
            let password = credential.password
            // A short one takes words out of the whole report, but no stored password passes.
            guard !password.isEmpty else { return [] }
            let encoded = ([password] + credential.logins.map { "\($0):\(password)" }).map { Data($0.utf8).base64EncodedString() }
            return [password, Self.plain(password), Self.quoted(password)] + encoded
        }
        secrets = Set(forms).sorted { ($0.count, $0) > ($1.count, $1) }
    }

    /// As a JSON text holds it.
    private static func quoted(_ text: String) -> String {
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: options) else { return text }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    // MARK: - Secrets

    // Every repetition is possessive or bounded, and a run is tried only from its start, so that the time grows with the length.
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"\b(authorization|set-cookie|cookie)([\\"']*+\s*+[:=]\s*+[\\"']*+)(?![\s\\"']*+\[removed\])[^\n"']++"#, "$1$2[removed]"),
        (#"\b(bearer|basic)\s++[A-Za-z0-9+/=_.\-]{12,}+"#, "$1 [removed]"),
        (#"opaquelocktoken:[A-Za-z0-9\-]++"#, "[removed]"),
        (#"://[^/\s"@]++@"#, "://[removed]@"),
        // Public shares and sign-ins.
        (#"(/(?:s|login/v2(?:/flow)?|publicpreview|public\.php/dav(?:/(?:files|uploads))?)/)(?!(?:files|uploads)/)[A-Za-z0-9_\-]++"#, "$1[removed]"),
        (#"(public\.php[^\s"']{0,200}?[?&]t=)[A-Za-z0-9_\-]++"#, "$1[removed]"),
        // The shapes of the server's app passwords, for one which is not known anymore.
        (#"\b[A-Za-z0-9]{72}\b"#, "[removed]"),
        (#"\b[A-Za-z0-9]{5}(?:-[A-Za-z0-9]{5}){4}\b"#, "[removed]"),
    ].map { (regex($0.0), $0.1) }

    private static let assignment = regex(#"(?<![a-z0-9_.\-])([a-z0-9_.\-]++)[\\"']*+\s*+[:=]\s*+[\\"']*+"#)
    private static let assignedValue = regex(#"\[?[^\s&\\"',;)\[\]\{\}]++"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    /// These count also at the end of a longer word, as in "apppassword".
    private static let secretWords = ["password", "passwd", "passphrase", "secret", "token"]
    /// These are parts of harmless words, so they count alone or after one of ``keyOwners``, as "key" does.
    private static let shortSecretWords: Set<String> = ["auth", "credential", "pass", "pin", "pwd", "session", "sig", "signature"]
    private static let keyOwners: Set<String> = ["access", "api", "app", "auth", "client", "encryption", "private", "secret", "session", "signing"]

    /// Whether a name says as a whole part of it that its value is a secret: "client_secret" and "apiKey" do, "monkey" and
    /// "ErrorCodeKey" do not.
    static func namesASecret(_ name: String) -> Bool {
        let characters = Array(name)
        var words: [String] = []
        var word = ""
        for (index, character) in characters.enumerated() {
            let isSeparator = "_.-".contains(character)
            // "apiKey" and "APIKey" both end in the word "Key".
            let startsWord = character.isUppercase && index > 0
                && (!characters[index - 1].isUppercase || (index + 1 < characters.count && characters[index + 1].isLowercase))
            if isSeparator || startsWord, !word.isEmpty {
                words.append(word.lowercased())
                word = ""
            }
            if !isSeparator { word.append(character) }
        }
        if !word.isEmpty { words.append(word.lowercased()) }

        return words.enumerated().contains { index, word in
            // Also in the plural.
            let forms = word.hasSuffix("s") ? [word, String(word.dropLast())] : [word]
            return forms.contains { form in
                if secretWords.contains(where: form.hasSuffix) || shortSecretWords.contains(form) { return true }
                if form == "key" { return words.count == 1 || index > 0 && keyOwners.contains(words[index - 1]) }
                return shortSecretWords.union(["key"]).contains { secret in
                    form.hasSuffix(secret) && keyOwners.contains(String(form.dropLast(secret.count)))
                }
            }
        }
    }

    /// Replaces each match, or keeps it if there is nothing to put there, in one pass through the text.
    private static func rewritten(_ text: String, _ pattern: NSRegularExpression, _ replacement: (String) -> String?) -> String {
        let source = text as NSString
        var result = ""
        var end = 0
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let new = replacement(source.substring(with: match.range)) else { continue }
            result += source.substring(with: NSRange(location: end, length: match.range.location - end)) + new
            end = NSMaxRange(match.range)
        }
        return end == 0 ? text : result + source.substring(from: end)
    }

    private static func namedValuesRemoved(_ text: String) -> String {
        let source = text as NSString
        var result = ""
        var end = 0
        for match in assignment.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let start = NSMaxRange(match.range)
            guard match.range.location >= end, namesASecret(source.substring(with: match.range(at: 1))) else { continue }
            let rest = NSRange(location: start, length: source.length - start)
            if source.range(of: removed, options: .anchored, range: rest).location != NSNotFound { continue }
            guard let value = assignedValue.firstMatch(in: text, options: .anchored, range: rest) else { continue }
            result += source.substring(with: NSRange(location: end, length: start - end)) + removed
            end = NSMaxRange(value.range)
        }
        return end == 0 ? text : result + source.substring(from: end)
    }

    /// The one function which every part of a report passes.
    public func secretsRemoved(_ text: String) -> String {
        let cleaned = withoutSecrets(text)
        let plain = Self.plain(cleaned)
        guard plain.utf8.elementsEqual(cleaned.utf8) == false else { return cleaned }
        // A secret can be hidden by percent encoding.
        let again = withoutSecrets(plain)
        return again.utf8.elementsEqual(plain.utf8) ? cleaned : again
    }

    private func withoutSecrets(_ text: String) -> String {
        var result = text
        for secret in secrets {
            result = result.replacingOccurrences(of: secret, with: Self.removed, options: .caseInsensitive)
        }
        for (pattern, template) in Self.patterns {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
        return Self.namedValuesRemoved(result)
    }

    private static let encodedRun = regex("(?:%[0-9A-Fa-f]{2})++")

    /// Without percent encoding, and with composed characters.
    private static func plain(_ text: String) -> String {
        var result = text
        // Twice covers an address inside an address.
        for _ in 0 ..< 2 where result.contains("%") {
            // One search through the whole text, because log files are long and full of addresses.
            result = rewritten(result, encodedRun) { $0.removingPercentEncoding }
        }
        return result.precomposedStringWithCanonicalMapping
    }

    private static func key(_ name: String) -> String { straightQuotes(plain(name)).lowercased() }

    // The system types curly quotes where a file name can have a straight one.
    private static func straightQuotes(_ text: String) -> String {
        text.replacing("\u{2019}", with: "'").replacing("\u{2018}", with: "'")
    }

    // MARK: - Names

    /// Extensions which say what kind of file it is and nothing else.
    private static let extensions: Set<String> = [
        "app", "csv", "doc", "docx", "gif", "heic", "jpeg", "jpg", "key", "md", "mov", "mp4", "numbers", "pages", "pdf", "png",
        "pptx", "rtf", "rtfd", "txt", "xlsx", "zip",
    ]

    private mutating func standIn(_ prefix: String) -> String {
        counts[prefix, default: 0] += 1
        return "\(prefix)-\(counts[prefix]!)"
    }

    /// The name of a file or folder.
    public mutating func name(_ name: String) -> String {
        if includesNames { return secretsRemoved(name) }
        if name.isEmpty { return "" }
        let key = Self.key(name)
        if let known = standIns[key] { return known }
        var result = standIn("name")
        let suffix = (key as NSString).pathExtension
        if Self.extensions.contains(suffix) { result += ".\(suffix)" }
        // People leave out the extension. One letter alone would take too much of the text with it.
        if let dot = key.lastIndex(of: "."), key[..<dot].count >= 2 { aliases[String(key[..<dot])] = result }
        standIns[key] = result
        return result
    }

    public mutating func path(_ path: String) -> String {
        if includesNames { return secretsRemoved(path) }
        return path.split(separator: "/").map { name(String($0)) }.joined(separator: "/")
    }

    public mutating func identifier(_ identifier: String) -> String {
        if includesNames { return secretsRemoved(identifier) }
        if let known = identifiers[identifier] { return known }
        let result = standIn("id")
        identifiers[identifier] = result
        return result
    }

    public mutating func register(_ account: Account) {
        let label = labels[account.id] ?? standIn("account")
        labels[account.id] = label
        guard !includesNames else { return }
        for name in [account.userID, account.loginName, account.displayName] where !name.isEmpty {
            keep(label, for: name)
        }
        for word in account.displayName.split(separator: " ") where Self.isDistinctive(word) {
            aliases[Self.key(String(word))] = label
        }
        let shown = [
            account.displayName, "\(account.displayName) (\(account.userID))", "\(account.displayName) (\(account.serverLabel))",
            "\(account.displayName) (\(account.userID), \(account.serverLabel))",
        ]
        for name in shown {
            let key = Self.key("\(name)\n\(account.serverLabel)")
            listNames[key] = listNames[key] ?? label
        }
        let server = registerServer(account.serverLabel, host: account.server.host(percentEncoded: false))
        keep(server, for: account.server.absoluteString)
        for folder in account.server.pathComponents where folder != "/" {
            aliases[Self.key(folder)] = server
        }
    }

    // Too common in the languages people write in to be taken for a part of a name.
    private static let particles: Set<String> = [
        "al", "am", "an", "and", "as", "at", "da", "das", "de", "del", "dem", "den", "der", "des", "di", "die", "do", "dos", "du",
        "el", "en", "et", "im", "in", "la", "las", "le", "les", "lo", "los", "no", "of", "on", "or", "the", "to", "und", "van",
        "von", "za", "zu",
    ]

    private static func isDistinctive(_ word: some StringProtocol) -> Bool {
        word.count >= 2 && !particles.contains(word.lowercased())
    }

    // The first one with a name has it in the user's text.
    private mutating func keep(_ standIn: String, for name: String) {
        let key = Self.key(name)
        standIns[key] = standIns[key] ?? standIn
    }

    /// Takes "host", "host:port" or "host/path", and the host if it is known.
    @discardableResult
    private mutating func registerServer(_ label: String, host knownHost: String? = nil) -> String {
        let authority = String(label.prefix { $0 != "/" })
        let host = knownHost ?? authority.replacing(/:\d+$/, with: "").trimmingCharacters(in: ["[", "]"])
        let server = standIns[Self.key(host)] ?? standIns[Self.key(label)] ?? standIn("server")
        for name in [host, authority, label] where !name.isEmpty { keep(server, for: name) }
        return server
    }

    /// The stand-in of an account, the same whether names are included or not.
    public mutating func label(of account: Account) -> String {
        register(account)
        return labels[account.id] ?? Self.leftOut
    }

    public mutating func user(of account: Account) -> String {
        if includesNames { return secretsRemoved("\(account.displayName) (\(account.userID), login \(account.loginName))") }
        return label(of: account)
    }

    public mutating func server(of account: Account) -> String {
        if includesNames { return secretsRemoved(account.server.absoluteString) }
        register(account)
        return standIns[Self.key(account.server.host(percentEncoded: false) ?? "")] ?? Self.leftOut
    }

    /// The name lists show for an account which can be gone.
    public mutating func accountName(_ name: String, server: String? = nil) -> String {
        if includesNames { return secretsRemoved(name) }
        if let server { registerServer(server) }
        let key = Self.key("\(name)\n\(server ?? "")")
        if let known = listNames[key] { return known }
        let result = standIn("account")
        listNames[key] = result
        keep(result, for: name)
        // "Name (user ID, server)", as lists show it.
        let parts = name.split(separator: "(", maxSplits: 1)
        let detail = parts.count > 1 ? parts[1].split(separator: ")").first?.split(separator: ",") ?? [] : []
        let words = (parts.first?.split(separator: " ").filter(Self.isDistinctive) ?? []) + detail
        for word in words.map({ $0.trimmingCharacters(in: .whitespaces) }) where word.count >= 2 && word != server {
            if standIns[Self.key(word)] == nil { aliases[Self.key(word)] = aliases[Self.key(word)] ?? result }
        }
        return result
    }

    /// The user names of a removed account whose password is still stored.
    public mutating func register(_ credential: ReportCredential) {
        guard !includesNames else { return }
        if let server = credential.server { registerServer(server) }
        let unknown = credential.logins.filter { !$0.isEmpty && standIns[Self.key($0)] == nil && aliases[Self.key($0)] == nil }
        guard !unknown.isEmpty else { return }
        let label = standIn("account")
        for login in unknown { keep(label, for: login) }
    }

    /// Text which can say anything.
    public func freeText(_ text: String) -> String {
        includesNames ? secretsRemoved(text) : Self.leftOut
    }

    // MARK: - The user's own text

    // A typed time or date stays.
    private static let namelike: [NSRegularExpression] = [
        #"(?<![a-z0-9+.\-])[a-z0-9+.\-]++://\S*+"#,
        #"(?<![^\s@,;()])[^\s@,;()]++@[^\s@,;()]++"#,
        // A path with two slashes.
        #"(?<![^\s,])(?![(\[]*+\d{1,4}/\d{1,2}/\d{1,4}[)\]\.;:!?]*+(?![^\s,]))(?=[^\s,/]*+/[^\s,/]*+/)[^\s,]++"#,
        // IPv6 in brackets, IPv6 bare, IPv4, and a host with a port.
        #"\[(?=[0-9a-f.]*+:[0-9a-f.]*+:)[0-9a-f:.]++(?:%[a-z0-9]++)?\](?::\d{1,5})?"#,
        #"(?<![\p{L}\p{N}:])(?:(?:[0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?::(?:[0-9a-f]{1,4}(?:[:.][0-9a-f]{1,4}){0,6})?)(?:%[a-z0-9]++)?(?![\p{L}\p{N}])"#,
        #"(?<![\p{N}.])(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?(?!\.?\p{N})"#,
        #"(?<![\p{L}\p{N}.\-])(?!\d{4}-\d\d-\d\dT)(?=[\p{N}.\-]*+\p{L})[\p{L}\p{N}.\-]++:\d{2,5}+(?![\p{L}\p{N}])"#,
    ].map(regex)

    // A whole run of words with dots, which is a file name or a host if one of its parts looks like an extension.
    private static let dottedRun = regex(#"(?<![\p{L}\p{N}_\-])(?<![\p{L}\p{N}_\-]\.)[\p{L}\p{N}_\-]++(?:\.[\p{L}\p{N}_\-]++)*+"#)
    private static let extensionInRun = regex(#"\.\p{L}{2,10}+(?![\p{L}\p{N}])"#)
    private static let mark = regex("\u{E000}\\d++\u{E001}")

    /// Loses the names the report knows, and what looks like a file, an address or a path. It is to be asked for last, when
    /// all names are known.
    public func userText(_ text: String) -> String {
        let secretless = secretsRemoved(text)
        if includesNames { return secretless }
        var result = Self.straightQuotes(Self.plain(secretless))
        let known = aliases.merging(standIns) { _, name in name }
        var found: [String] = []
        if !known.isEmpty {
            let alternatives = known.keys.sorted { ($0.count, $0) > ($1.count, $1) }.map(NSRegularExpression.escapedPattern(for:))
            let pattern = #"(?<![\p{L}\p{N}])(?:"# + alternatives.joined(separator: "|") + #")(?![\p{L}\p{N}])"#
            guard let names = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return Self.leftOut }
            result = Self.rewritten(result, names) { name in
                found.append(known[name.lowercased()] ?? Self.leftOut)
                // A mark which the patterns below do not take for a part of a name.
                return "\u{E000}\(found.count - 1)\u{E001}"
            }
        }
        for pattern in Self.namelike {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: Self.leftOut)
        }
        result = Self.rewritten(result, Self.dottedRun) { run in
            let range = NSRange(run.startIndex..., in: run)
            return Self.extensionInRun.firstMatch(in: run, range: range) == nil ? nil : Self.leftOut
        }
        // The port of a server which was replaced by its name.
        result = result.replacingOccurrences(of: "(\u{E001}\\]?):\\d{1,5}", with: "$1", options: .regularExpression)
        return Self.rewritten(result, Self.mark) { mark in
            Int(mark.dropFirst().dropLast()).flatMap { found.indices.contains($0) ? found[$0] : nil }
        }
    }

    // MARK: - Log lines

    private static func isSecretKey(_ key: String) -> Bool {
        let lowercase = key.lowercased()
        return namesASecret(key) || lowercase.contains("authorization") || lowercase.contains("cookie")
    }

    /// A line of the engine's log files, nil if it cannot be read.
    public mutating func logLine(_ line: String) -> String? {
        guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
        var result: [String: Any] = [:]
        if includesNames {
            result = withoutSecretKeys(entry) as? [String: Any] ?? [:]
        } else {
            result["category"] = matching(entry["category"], #"^[A-Za-z0-9_+.]+$"#)
            result["date"] = matching(entry["date"], #"^[0-9. :]+$"#)
            result["level"] = matching(entry["level"], "^(debug|info|default|error|fault)$")
            for key in ["count", "dropped"] { result[key] = entry[key] as? Int }
            for key in ["first", "from", "to"] where entry[key] != nil { result[key] = matching(entry[key], #"^[0-9. :]+$"#) }
            let isConstant = entry["constant"] as? Bool == true
            result["message"] = isConstant ? entry["message"] as? String ?? Self.leftOut : Self.leftOut
            if let details = entry["details"] as? [String: Any] {
                // In the order of the keys, so that the stand-ins do not change from one report to the next.
                result["details"] = known(details)
            }
        }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: options) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func matching(_ value: Any?, _ pattern: String) -> String {
        guard let text = value as? String, text.range(of: pattern, options: .regularExpression) != nil else { return Self.leftOut }
        return text
    }

    private func withoutSecretKeys(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return Dictionary(uniqueKeysWithValues: dictionary.map { key, value in
                return (key, Self.isSecretKey(key) ? Self.removed : withoutSecretKeys(value))
            })
        }
        if let array = value as? [Any] { return array.map(withoutSecretKeys) }
        return value
    }

    /// The parts of a log line's details which are known, by their key.
    private mutating func known(_ dictionary: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in dictionary.keys.sorted() where key.range(of: "^[A-Za-z]+$", options: .regularExpression) != nil {
            result[key] = known(dictionary[key]!, as: key)
        }
        return result
    }

    private mutating func known(_ value: Any, as key: String) -> Any {
        if Self.isSecretKey(key) { return Self.removed }
        if let dictionary = value as? [String: Any] { return known(dictionary) }
        if let array = value as? [Any] { return array.map { known($0, as: key) } }
        guard let text = value as? String else { return value }
        switch key {
            case "item", "ocId": return identifier(text)
            case "name": return name(text)
            // Only the name at its end, which is what other lines and lists name too.
            case "url", "serverUrl": return name((Self.plain(text) as NSString).lastPathComponent)
            case "domain": return matching(text, #"^([A-Za-z0-9_.]*ErrorDomain|[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12})$"#)
            case "date", "creationDate", "syncTime", "lockTimeOut": return matching(text, #"^[0-9T:+\-.Z ]+$"#)
            case "error": return matching(text, #"^NSFileProviderError\.Code: [A-Za-z0-9_()\-: .]*$"#)
            default: return Self.leftOut
        }
    }
}
