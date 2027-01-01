// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

@testable import ClientCore
import Foundation
import Testing

struct ReportCleanerTests {
    private static let password = "Kp4Xq-9mTz2-Ab7cD-eF8gH-jK3Lm"

    private let account = Account(
        server: URL(string: "https://cloud.example.com/nc")!, loginName: "ana.login", userID: "ana.ruiz", displayName: "Ana Ruiz"
    )

    private func cleaner(includesNames: Bool = false) -> ReportCleaner {
        var cleaner = ReportCleaner(
            includesNames: includesNames,
            credentials: [ReportCredential(logins: [account.loginName, account.userID], password: Self.password)]
        )
        cleaner.register(account)
        return cleaner
    }

    @Test(arguments: [false, true]) func aPasswordNeverPasses(includesNames: Bool) {
        let basic = Data("ana.login:\(Self.password)".utf8).base64EncodedString()
        let encoded = Self.password.map { String(format: "%%%02X", $0.asciiValue!) }.joined()
        let texts = [
            "The password is \(Self.password).", "\(Self.password.uppercased()) and \(Self.password.lowercased())",
            "https://ana.login:\(Self.password)@cloud.example.com/", "/remote.php/\(Self.password)/x", encoded,
            "Error Domain=A Code=1 {NSUnderlyingError={msg=\(Self.password)}}", "Authorization: Basic \(basic)", basic,
        ]
        let cleaner = cleaner(includesNames: includesNames)
        for text in texts {
            for cleaned in [cleaner.secretsRemoved(text), cleaner.userText(text)] {
                #expect(!cleaned.localizedCaseInsensitiveContains(Self.password), "\(text)")
                #expect(!cleaned.contains(basic), "\(text)")
                #expect(!cleaned.contains(encoded), "\(text)")
            }
        }
    }

    @Test(arguments: [
        "Authorization: Bearer abcdefghijklmnop123456", #""Authorization":"Basic dXNlcjpzZWNyZXQ=""#,
        "Cookie: nc_session_id=s3cr3tvalue; other=s3cr3tvalue", "Set-Cookie: oc_sessionPassphrase=s3cr3tvalue",
        "requesttoken: s3cr3tvalue", "?token=s3cr3tvalue&x=1", #"{"token":"s3cr3tvalue"}"#, "password=s3cr3tvalue",
        "Lock opaquelocktoken:s3cr3tvalue-1", "https://cloud.example.com/index.php/s/s3cr3tvalue",
        "https://cloud.example.com/login/v2/flow/s3cr3tvalue", "https://x:s3cr3tvalue@cloud.example.com",
    ])
    func whatLooksLikeASecretIsRemoved(text: String) {
        let cleaned = cleaner(includesNames: true).secretsRemoved(text)
        for secret in ["s3cr3tvalue", "abcdefghijklmnop123456", "dXNlcjpzZWNyZXQ"] { #expect(!cleaned.contains(secret), "\(cleaned)") }
    }

    @Test func anAppPasswordNobodyKnowsIsRemovedByItsShape() {
        let token = String(repeating: "a1B2c3D4", count: 9)
        let cleaned = cleaner(includesNames: true).secretsRemoved("old \(token) and Zz9Yy-Xx8Ww-Vv7Uu-Tt6Ss-Rr5Qq")
        #expect(!cleaned.contains(token) && !cleaned.contains("Zz9Yy"))
    }

    @Test func aTextWithoutSecretsStaysAsItIs() {
        let text = "The password could not be saved. 50% done, a%20b."
        #expect(cleaner(includesNames: true).secretsRemoved(text) == text)
    }

    @Test func aStandInStaysTheSameForOneName() {
        var cleaner = cleaner()
        let first = cleaner.name("Café Plan.pdf")
        #expect(first == "name-1.pdf")
        #expect(cleaner.name("Cafe\u{301} Plan.pdf") == first)
        #expect(cleaner.name("CAFÉ PLAN.PDF") == first)
        #expect(cleaner.name("Caf%C3%A9%20Plan.pdf") == first)
        #expect(cleaner.path("/Photos/Café Plan.pdf") == "name-2/name-1.pdf")
        #expect(cleaner.name("Photos") == "name-2")
        #expect(cleaner.name("Notes.SecretClient") == "name-3")
    }

    @Test func withTheCheckboxNamesStay() {
        var cleaner = cleaner(includesNames: true)
        #expect(cleaner.path("Photos/Café.pdf") == "Photos/Café.pdf")
        #expect(cleaner.userText("Ana Ruiz lost Café.pdf") == "Ana Ruiz lost Café.pdf")
    }

    @Test func theUsersTextLosesEveryKnownName() {
        var cleaner = cleaner()
        let file = cleaner.name("Café Payroll 2026.xlsx")
        _ = cleaner.path("Clients/Umbrella")
        let text = """
            Ana Ruiz (ANA.RUIZ, ana.login, ana) on cloud.example.com and https://CLOUD.EXAMPLE.COM/nc/f/1:
            Cafe\u{301} payroll 2026.XLSX, Caf%C3%A9%20Payroll%202026.xlsx, Café Payroll 2026, Clients/Umbrella/x and umbrella.
            """
        let cleaned = cleaner.userText(text)
        for name in ["Ana", "ruiz", "login", "example", "Payroll", "Clients", "Umbrella"] {
            #expect(!cleaned.localizedCaseInsensitiveContains(name), "\(name) in \(cleaned)")
        }
        #expect(cleaned.contains(file) && cleaned.contains("account-1") && cleaned.contains("server-1"))
    }

    @Test func theUsersTextLosesWhatLooksLikeANameNobodyKnows() {
        let cleaner = cleaner()
        let cleaned = cleaner.userText("Budget.xlsx, other.host.org, bob@corp.com, /Users/bob/x and Team/Secret/Deal. 2.5 GB.")
        for name in ["Budget", "host", "bob", "corp", "Secret", "Deal"] {
            #expect(!cleaned.localizedCaseInsensitiveContains(name), "\(name) in \(cleaned)")
        }
        #expect(cleaned.contains("2.5 GB"))
    }

    // As FileProviderLog writes them: sorted keys, an error as a dictionary, an NKError with an error in it.
    private let line = #"""
        {"category":"Item","constant":true,"date":"2026.12.31 10:00:00.000","details":{"error":{"code":-1005,"domain":"NSFileProviderErrorDomain","localizedDescription":"No “Payroll.xlsx” of Ana Ruiz"},"item":"00000042ocabc","lock":{"owner":"Ana Ruiz","token":"opaquelocktoken:s3cr3tvalue"},"name":"Payroll.xlsx","url":"https:\/\/cloud.example.com\/nc\/remote.php\/dav\/files\/ana.ruiz\/Clients\/Payroll.xlsx"},"level":"error","message":"Could not move the item."}
        """#

    @Test func aLogLineKeepsOnlyWhatIsKnownToNameNothing() throws {
        var cleaner = cleaner()
        let result = cleaner.logLine(line)
        let cleaned = try #require(result)
        for name in ["Payroll", "Clients", "Ana", "example", "ocabc", "s3cr3t"] {
            #expect(!cleaned.localizedCaseInsensitiveContains(name), "\(name) in \(cleaned)")
        }
        for kept in ["Could not move the item.", "-1005", "NSFileProviderErrorDomain", "name-1.xlsx", "2026.12.31 10:00:00.000"] {
            #expect(cleaned.contains(kept), "\(kept) not in \(cleaned)")
        }
    }

    @Test func aMessagePutTogetherAtRunTimeIsLeftOut() throws {
        var cleaner = cleaner()
        let result = cleaner.logLine(line.replacingOccurrences(of: #""constant":true,"#, with: ""))
        let cleaned = try #require(result)
        #expect(!cleaned.contains("Could not move") && cleaned.contains("[left out]"))
    }

    @Test func withTheCheckboxALogLineKeepsNamesAndLosesSecrets() throws {
        var cleaner = cleaner(includesNames: true)
        let result = cleaner.logLine(line)
        let cleaned = try #require(result)
        #expect(cleaned.contains("Payroll.xlsx") && cleaned.contains("Ana Ruiz"))
        #expect(!cleaned.contains("s3cr3tvalue"))
    }

    @Test func aLineThatCannotBeReadIsLeftOut() {
        var cleaner = cleaner()
        #expect(cleaner.logLine(#"{"category":"Item","message":"Payroll"#) == nil)
    }

    @Test func aKnownNameIsAlsoLostWithoutItsExtension() {
        var cleaner = cleaner()
        _ = cleaner.name("Merger.dwg")
        _ = cleaner.name("Old Budget.xls")
        _ = cleaner.name("Ana's plan.odt")
        let cleaned = cleaner.userText("Merger is gone, old budget too, and Ana\u{2019}s plan. Mergers stay.")
        for name in ["Merger is", "budget", "plan"] {
            #expect(!cleaned.localizedCaseInsensitiveContains(name), "\(name) in \(cleaned)")
        }
        #expect(cleaned.contains("Mergers stay"))
    }

    @Test(arguments: [
        "192.168.1.20", "192.168.1.20:8443", "fe80::1", "fe80::1c2d:3eff%en0", "[2001:db8::7]", "[2001:db8::7]:8443",
        "2001:db8:0:0:0:0:0:7", "::ffff:10.0.0.9", "nas:8080", "files.lan:444",
    ])
    func anAddressIsReplacedByItsForm(address: String) {
        let cleaned = cleaner().userText("I use \(address) at home")
        #expect(cleaned == "I use [left out] at home", "\(cleaned)")
    }

    @Test func aTimeIsNotAnAddress() {
        #expect(cleaner().userText("It failed at 10:30:00.") == "It failed at 10:30:00.")
    }

    @Test(arguments: ["http://nas:8080", "https://192.168.1.20:8443", "https://[fe80::1]:8443"])
    func theHostOfAnAccountIsReplacedWithItsPort(server: String) throws {
        var cleaner = ReportCleaner(includesNames: false)
        let url = try #require(URL(string: server))
        cleaner.register(Account(server: url, loginName: "bo", userID: "bo", displayName: "Bo"))
        let host = try #require(url.host(percentEncoded: false))
        let typed = server.components(separatedBy: "//")[1]
        let cleaned = cleaner.userText("\(host) and \(typed)")
        #expect(!cleaned.contains(host) && !cleaned.contains("8080") && !cleaned.contains("8443"), "\(cleaned)")
    }

    @Test func aRemovedAccountLosesItsNamesAndItsHost() {
        var cleaner = cleaner()
        _ = cleaner.accountName("Bo Lindqvist (bo77, vault:9000)", server: "vault:9000")
        let cleaned = cleaner.userText("vault lost what Lindqvist, bo77, had at vault:9000")
        for name in ["vault", "Lindqvist", "bo77", "9000"] {
            #expect(!cleaned.localizedCaseInsensitiveContains(name), "\(name) in \(cleaned)")
        }
    }

    @Test(arguments: [
        "appPassword=s3cr3tvalue", "client_secret=s3cr3tvalue", "sharePassword: s3cr3tvalue", "X-API-Key: s3cr3tvalue",
        "refresh_token=s3cr3tvalue", #"{"privateKey":"s3cr3tvalue"}"#, "token=[s3cr3tvalue]",
        "https://cloud.example.com/s/s3cr", "https://cloud.example.com/public.php/dav/files/s3cr3tvalue/a",
        "/public.php/dav/s3cr3tvalue", "/index.php/apps/files_sharing/publicpreview/s3cr3tvalue?x=32",
        "/public.php?service=files&t=s3cr3tvalue",
    ])
    func aSecretIsFoundByItsNameOrItsLink(text: String) {
        let cleaned = cleaner(includesNames: true).secretsRemoved(text)
        #expect(!cleaned.contains("s3cr"), "\(cleaned)")
    }

    @Test func aListAfterSuchANameStaysReadable() {
        let text = #"{"keys":["a"],"token":{}}"#
        #expect(cleaner(includesNames: true).secretsRemoved(text) == text)
    }

    @Test func aStoredPasswordIsRemovedWhateverItsLength() {
        let cleaner = ReportCleaner(includesNames: true, credentials: [ReportCredential(logins: ["bo"], password: "q7")])
        #expect(!cleaner.secretsRemoved("It is q7.").contains("q7"))
    }

    @Test func aPasswordWithQuotesIsFoundInALogLine() throws {
        var cleaner = ReportCleaner(includesNames: true, credentials: [ReportCredential(logins: ["bo"], password: #"pa"ss\word"#)])
        let line = #"{"category":"Item","date":"2026.12.31 10:00:00.000","details":{},"level":"error","message":"got pa\"ss\\word"}"#
        let result = cleaner.logLine(line)
        let cleaned = cleaner.secretsRemoved(try #require(result))
        #expect(!cleaned.contains("ss\\\\word"), "\(cleaned)")
    }

    @Test func aDetailWithSuchANameLosesItsWholeValue() throws {
        var cleaner = cleaner(includesNames: true)
        let line = #"{"category":"Item","date":"2026.12.31 10:00:00.000","details":{"apiKey":"two words","passwd":"more words"},"level":"error","message":"m"}"#
        let result = cleaner.logLine(line)
        #expect(!(try #require(result)).contains("words"))
    }

    @Test func aLineKeepsHowOftenItHappenedAndWhatWasDropped() throws {
        var cleaner = cleaner()
        let result = cleaner.logLine(#"{"category":"ProblemLog","constant":true,"count":1401,"date":"2026.12.31 10:00:00.000","details":{},"dropped":12,"first":"2026.12.31 09:00:00.000","from":"2026.12.31 08:00:00.000","level":"error","message":"m","to":"2026.12.31 08:30:00.000"}"#)
        let cleaned = try #require(result)
        for kept in [#""count":1401"#, #""dropped":12"#, "09:00:00.000", "08:00:00.000", "08:30:00.000"] {
            #expect(cleaned.contains(kept), "\(kept) not in \(cleaned)")
        }
    }

    // Each of these took seconds for a few kilobytes. The limit is far above what a loaded machine needs.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "a.a.", "a-a-", "key.key.", "token=", "password ", "a:a:", ":", "\"", "a", "aaaa ", "1.1.", "%41", "[", "[1:", "/s/",
        "://", "public.php", "cookie\"", "a@", "a/", "name ",
    ])
    func theTimeGrowsWithTheLengthOfTheText(piece: String) {
        var cleaner = cleaner()
        _ = cleaner.name("name")
        let text = String(repeating: piece, count: 65536 / piece.utf8.count)
        _ = cleaner.secretsRemoved(text)
        _ = cleaner.userText(text)
    }

    @Test func aSecretAfterALongRunIsStillRemoved() {
        let text = String(repeating: "a.", count: 50000) + "client_secret=s3cr3tvalue"
        #expect(!cleaner(includesNames: true).secretsRemoved(text).contains("s3cr3t"))
    }

    @Test(arguments: [
        "monkey: banana", "_kCFStreamErrorCodeKey=61", "NSErrorFailingURLStringKey=there", "sortKey=name", "hockey = fun",
    ])
    func aNameWhichOnlyHoldsTheLettersKeepsItsValue(text: String) {
        #expect(cleaner(includesNames: true).secretsRemoved(text) == text)
    }

    @Test(arguments: [
        "apiKey=s3cr", "APIKEY=s3cr", "api_key: s3cr", "accessKey=s3cr", "access_token=s3cr", "authToken=s3cr", "X-Auth-Token: s3cr",
        "CLIENT_SECRET=s3cr", "AppPassword=s3cr", "apppassword=s3cr", "APIKey: s3cr", "key=s3cr", "tokens=s3cr", "passphrase: s3cr",
    ])
    func aNameWhichSaysItAsAWholePartLosesItsValue(text: String) {
        #expect(!cleaner(includesNames: true).secretsRemoved(text).contains("s3cr"), "\(text)")
    }

    @Test(arguments: [
        "pwd", "passwd", "pass", "pin", "sig", "signature", "auth", "credential", "credentials", "session", "user_pwd", "userPass",
        "X-Pin", "oauth_signature", "nc_session_id", "apppass",
    ])
    func theseNamesHoldASecretInEveryForm(name: String) {
        let forms = [
            "\(name)=s3cr", "\(name): s3cr", #"{"\#(name)":"s3cr"}"#, "https://cloud.example.com/x?a=1&\(name)=s3cr&b=2",
        ]
        for text in forms {
            #expect(!cleaner(includesNames: true).secretsRemoved(text).contains("s3cr"), "\(text)")
        }
    }

    @Test(arguments: ["bypass: on", "spin=3", "design: flat", "author: me", "passed: 3", "pinned=yes", "compass: north"])
    func aWordWhichOnlyHoldsOneOfThemKeepsItsValue(text: String) {
        #expect(cleaner(includesNames: true).secretsRemoved(text) == text)
    }

    @Test func theSmallWordsOfANameStay() {
        var cleaner = ReportCleaner(includesNames: false)
        cleaner.register(Account(
            server: URL(string: "https://cloud.example.com")!, loginName: "mc", userID: "mc", displayName: "María de la Cruz"
        ))
        _ = cleaner.accountName("Juan del Monte", server: nil)
        let cleaned = cleaner.userText("La copia de la carpeta del equipo: María de la Cruz, María, Cruz, Monte")
        #expect(cleaned == "La copia de la carpeta del equipo: account-1, account-1, account-1, account-2", "\(cleaned)")
    }

    @Test(arguments: [
        "10:30:00", "[12:30]", "2026-12-31T19:15:03Z", "2026-12-31T19:15:03.123+01:00", "31/12/2026", "(12/31/2026).", "31.12.2026",
    ])
    func aTypedTimeOrDateStays(time: String) {
        let cleaned = cleaner().userText("It failed at \(time) again")
        #expect(cleaned == "It failed at \(time) again", "\(cleaned)")
    }
}
