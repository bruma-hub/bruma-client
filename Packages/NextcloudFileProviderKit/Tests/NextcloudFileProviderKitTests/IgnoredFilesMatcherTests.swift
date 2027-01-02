//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

struct IgnoredFilesMatcherTests {
    @Test func accentsWrittenApartMatchTheComposedLetter() {
        let matcher = IgnoredFilesMatcher(ignoreList: ["caf\u{E9}*", "*.re\u{301}sume\u{301}"], log: FileProviderLogMock())

        #expect(matcher.isExcluded("cafe\u{301}.txt"))
        #expect(matcher.isExcluded("a.r\u{E9}sum\u{E9}"))
    }

    @Test func theMarkedLinesSayWhichPatternsAreTheUsers() {
        let matcher = IgnoredFilesMatcher(ignoreList: [".DS_Store", ".env", "#own:.env"], log: FileProviderLogMock())

        #expect(matcher.isOwn("a/.env") && !matcher.isOwn("a/.DS_Store"))
        #expect(matcher.isExcluded("a/.env") && !matcher.isExcluded("#own:.env"))
    }

    @Test func patternMatchingWorks() {
        let patterns = [
            "*.tmp",
            "build/",
            "folder/*",
            "secret.txt",
            "deep/**"
        ]

        let matcher = IgnoredFilesMatcher(ignoreList: patterns, log: FileProviderLogMock())

        #expect(matcher.isExcluded("foo.tmp"))
        #expect(matcher.isExcluded("a/b/c/hello.tmp"))
        #expect(matcher.isExcluded("/a/b/c/hello.tmp"))
        #expect(matcher.isExcluded("build/"))
        #expect(!matcher.isExcluded("build")) // We should not match files, just children of build
        #expect(matcher.isExcluded("folder/file.txt"))
        #expect(!matcher.isExcluded("folder/sub/file.txt"))
        #expect(matcher.isExcluded("secret.txt"))
        #expect(!matcher.isExcluded("secret.doc"))
        #expect(matcher.isExcluded("deep/one.txt"))
        #expect(matcher.isExcluded("deep/more/files/here.doc"))
        #expect(!matcher.isExcluded("other/deep/file.txt"))
        #expect(!matcher.isExcluded("random.file"))
    }

    @Test func excludeAndRemovePrefixMatchesDesktopTemporaryFiles() {
        let matcher = IgnoredFilesMatcher(ignoreList: ["]*.~*"], log: FileProviderLogMock())

        #expect(matcher.isExcluded(".testbestand.docx.~485bd8b"))
        #expect(matcher.isExcluded("folder/.testbestand.docx.~485bd8b"))
        #expect(!matcher.isExcluded("testbestand.docx"))
    }
}
