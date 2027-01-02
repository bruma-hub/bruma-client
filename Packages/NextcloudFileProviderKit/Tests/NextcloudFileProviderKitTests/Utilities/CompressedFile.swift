//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import XCTest

/// Writes a file which the volume keeps compressed, and returns its contents.
@discardableResult
func writeTransparentlyCompressedFile(at url: URL) throws -> Data {
    let contents = Data(repeating: 7, count: 100_000)
    let plain = url.appendingPathExtension("plain")
    try contents.write(to: plain)
    defer { try? FileManager.default.removeItem(at: plain) }
    try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["--hfsCompression", plain.path, url.path]).waitUntilExit()
    var info = stat()
    XCTAssertEqual(stat(url.path, &info), 0)
    XCTAssertNotEqual(info.st_flags & UInt32(UF_COMPRESSED), 0, "The volume did not compress the file.")
    return contents
}
