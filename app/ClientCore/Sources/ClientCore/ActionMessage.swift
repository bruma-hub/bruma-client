// SPDX-FileCopyrightText: 2026 Bruma project
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What to say after a button, if the list alone does not say it.
public enum ActionMessage {
    public static func text(for result: AnswerResult) -> String? {
        switch result {
            case .accepted: nil
            case .changed: "This changed in the meantime. Nothing was done."
            case .waiting: "macOS has not taken this up yet. Your answer counts, and you can try again."
        }
    }

    public static func text(for result: CancelResult, deletion: Bool) -> String? {
        switch result {
            case .cancelled: nil
            case .alreadyFinished: "It had already finished."
            case .unconfirmed:
                deletion ? "Nothing more is sent, but the server can still delete it."
                    : "Nothing more is sent. The server may already have it."
            case .cancelledWhenItBegins: "The download is canceled if macOS begins it."
        }
    }

    /// - Parameter lost: Nil if there was no such question anymore.
    public static func text(for lost: DatabaseProblem.Losses?, choice: DatabaseProblem.Choice) -> String? {
        guard lost != nil else { return text(for: AnswerResult.changed) }
        return choice == .notNow ? "Nothing was changed. The account is not synced until you answer." : nil
    }

    /// To be shown while the answer is carried out, which can take long.
    public static func progress(for choice: DatabaseProblem.Choice) -> String? {
        switch choice {
            case .repair: "Repairing…"
            case .rebuild: "Rebuilding…"
            case .tryAgain: "Trying again…"
            case .notNow: nil
        }
    }

    public static func text(for error: any Error) -> String {
        // The engine fails a comparison like this while one of the files is being transferred.
        if (error as? CocoaError)?.code == .fileWriteUnknown {
            return "This could not be done, possibly because the file is being transferred. Try again in a moment."
        }
        if let text = (error as? any LocalizedError)?.errorDescription { return text }
        if let error = error as? CocoaError { return error.localizedDescription }
        return "This did not work. Try again in a moment."
    }
}
