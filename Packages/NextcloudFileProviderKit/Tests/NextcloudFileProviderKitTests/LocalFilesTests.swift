//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import Testing

struct LocalFilesTests {
    @Test func recognisesLockFileNames() {
        // Microsoft Office.
        #expect(isLockFileName("~$Test.docx"))
        // LibreOffice.
        #expect(isLockFileName(".~lock.Test.odt#"))
        // Adobe InDesign / InCopy.
        #expect(isLockFileName("~Test~0kjyv(.idlk"))
        #expect(isLockFileName("Test.idlk"))
        #expect(isLockFileName("Test.IDLK")) // Case-insensitive extension.
        // Adobe Premiere Pro.
        #expect(isLockFileName("Test.prlock"))
        // AutoCAD.
        #expect(isLockFileName("Drawing.dwl"))
        #expect(isLockFileName("Drawing.dwl2"))
        #expect(isLockFileName("drawing.DWL")) // Case-insensitive extension.

        // Guarded documents themselves are not lock files.
        #expect(!isLockFileName("Test.indd"))
        #expect(!isLockFileName("Test.icml"))
        #expect(!isLockFileName("Test.prproj"))
        #expect(!isLockFileName("Test.dwg"))
        #expect(!isLockFileName("Test.docx"))
        #expect(!isLockFileName("Test.odt"))
    }

    @Test func recognisesAdobeLockFileNames() {
        #expect(isAdobeLockFileName("~Test~0kjyv(.idlk"))
        #expect(isAdobeLockFileName("Test.prlock"))
        #expect(isAdobeLockFileName("Test.IdLk")) // Case-insensitive extension.

        #expect(!isAdobeLockFileName("~$Test.docx")) // Microsoft Office is not Adobe.
        #expect(!isAdobeLockFileName(".~lock.Test.odt#")) // LibreOffice is not Adobe.
        #expect(!isAdobeLockFileName("Test.indd"))
        #expect(!isAdobeLockFileName("Test.prproj"))
        #expect(!isAdobeLockFileName("Drawing.dwl")) // AutoCAD is not Adobe.
    }

    @Test func recognisesAutoCADLockFileNames() {
        #expect(isAutoCADLockFileName("Drawing.dwl"))
        #expect(isAutoCADLockFileName("Drawing.dwl2"))
        #expect(isAutoCADLockFileName("drawing.DWL2")) // Case-insensitive extension.

        #expect(!isAutoCADLockFileName("~$Test.docx")) // Microsoft Office is not AutoCAD.
        #expect(!isAutoCADLockFileName(".~lock.Test.odt#")) // LibreOffice is not AutoCAD.
        #expect(!isAutoCADLockFileName("Test.idlk")) // Adobe is not AutoCAD.
        #expect(!isAutoCADLockFileName("Test.prlock"))
        #expect(!isAutoCADLockFileName("Test.dwg")) // The document itself is not a lock file.
    }

    @Test func extractsAdobeDocumentBaseName() {
        // InDesign / InCopy with a random token.
        #expect(adobeLockFileDocumentBaseName("~Test~0kjyv(.idlk") == "Test")
        // InDesign / InCopy without a token.
        #expect(adobeLockFileDocumentBaseName("~Test(.idlk") == "Test")
        // Base name containing a tilde is preserved (only the trailing token is dropped).
        #expect(adobeLockFileDocumentBaseName("~My~Doc~0kjyv(.idlk") == "My~Doc")
        // Premiere Pro.
        #expect(adobeLockFileDocumentBaseName("Test.prlock") == "Test")

        // Non-Adobe extensions yield no base name.
        #expect(adobeLockFileDocumentBaseName("Test.docx") == nil)
        #expect(adobeLockFileDocumentBaseName("~$Test.docx") == nil)
    }

    @Test func matchesAutoCADLockFilesWithTheirDrawing() {
        // Both lock files belong to the same .dwg document.
        #expect(isLockFile("Drawing.dwl", ofDocument: "Drawing.dwg"))
        #expect(isLockFile("Drawing.dwl2", ofDocument: "Drawing.dwg"))
        // Case-insensitive extension matching.
        #expect(isLockFile("drawing.DWL", ofDocument: "drawing.dwg"))
        #expect(isLockFile("Drawing.dwl", ofDocument: "Drawing.DWG"))

        // Names that are not AutoCAD's.
        #expect(!isLockFile("Test.docx", ofDocument: "Test.dwg"))
        #expect(!isLockFile("Test.idlk", ofDocument: "Test.dwg"))
        #expect(!isLockFile("Test.dwg", ofDocument: "Test.dwg")) // The document is not a lock file.
    }

    @Test(arguments: [
        ("A.docx", ["~$A.docx"]),
        ("Report.docx", ["~$Report.docx"]),
        ("Monthly.docx", ["~$Monthly.docx", "~$onthly.docx"]),
        ("Document.docx", ["~$Document.docx", "~$cument.docx"]),
        ("Plan v1.2 final.doc", ["~$Plan v1.2 final.doc", "~$an v1.2 final.doc"]),
        ("Annual budget.xlsx", ["~$Annual budget.xlsx", "~$nual budget.xlsx"])
    ])
    func namesOfficeLockFiles(document: String, lockFiles: [String]) {
        #expect(officeLockFileNames(forDocument: document) == Set(lockFiles))
    }

    /// The server and macOS can spell the same name differently.
    @Test func matchesLockFilesInEitherUnicodeForm() {
        let document = "Résumé 2026.docx"
        #expect(isLockFile("~$sumé 2026.docx".decomposedStringWithCanonicalMapping, ofDocument: document))
        #expect(isLockFile(".~lock.\(document)#", ofDocument: document.decomposedStringWithCanonicalMapping))
    }
}
