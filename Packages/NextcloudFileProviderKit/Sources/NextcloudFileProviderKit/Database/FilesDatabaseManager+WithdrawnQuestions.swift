//  SPDX-FileCopyrightText: 2027 Bruma project
//  SPDX-License-Identifier: GPL-2.0-or-later

import GRDB
import NextcloudFileProviderXPC

extension FilesDatabaseManager {
    /// Forget the questions about permissions. What the server forbids is refused and asked about again.
    func withdrawPermissionQuestions() throws {
        try database.write(durability: .full) { db in
            let asked = try PendingDecisionRecord
                .filter(PendingDecisionRecord.isQuestion && Column("situation") == QuestionSituation.notPermitted.rawValue)
                .fetchAll(db)
            for question in asked {
                try OpenFailureRecord
                    .filter(OpenFailureRecord.Columns.itemIdentifier == question.itemIdentifier && OpenFailureRecord.Columns.operation == question.operation)
                    .deleteAll(db)
                try question.delete(db)
            }
        }
    }
}
