/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef ClientCommunicationProtocol_h
#define ClientCommunicationProtocol_h

#import <Foundation/Foundation.h>
#import "DatabaseFault.h"
#import "OpenFailures.h"
#import "PendingActions.h"

@protocol ClientCommunicationProtocol

/**
 * @brief Get the raw file provider domain identifier value.
 */
- (void)getFileProviderDomainIdentifierWithCompletionHandler:(void(^)(NSString *extensionAccountId, NSError *error))completionHandler;

/**
 * @brief Ask the file provider extension whether it has dirty user data.
 */
- (void)hasDirtyUserDataWithCompletionHandler:(void(^)(BOOL hasDirtyUserData))completionHandler;

/**
 * @brief Set up the account of this domain and save it for the next launch.
 *
 * The completion handler is called once, after the first attempt to authenticate. Its error is nil if the server accepted the account and it was saved, else one of AccountSetupErrorDomain.
 * With AccountSetupErrorCredentialStorageUnavailable the account works, but was not saved.
 * An unreachable server is tried again in the background for some minutes. Sending the same account again checks it again.
 * Another server or user than the saved one is refused.
 */
- (void)configureAccountWithUser:(NSString *)user
                          userId:(NSString *)userId
                       serverUrl:(NSString *)serverUrl
                        password:(NSString *)password
                       userAgent:(NSString *)userAgent
               completionHandler:(void (NS_SWIFT_SENDABLE ^)(NSError *error))completionHandler;

/**
 * @brief Clear the in-memory account and delete the stored password.
 *
 * The main app sends this when the account is signed out, needs credentials again, is redirected or must accept the terms of service.
 * The domain still belongs to the same server and user afterwards.
 */
- (void)removeAccountConfig;

/**
 * @brief Forget the account and delete the password, the saved session and the ignore list the extension stored for this domain, then call the completion handler.
 *
 * A salted hash of server and user ID stays, so that the domain accepts no other account, which could inherit changes not uploaded yet.
 * It also deletes NextcloudKit's logs and cached replies. Files, and changes not uploaded yet, are kept.
 * The main app calls this before it removes the domain.
 * deleted is YES when no item of this domain is left in the Keychain, including when there was none, and the list of failures is deleted too.
 */
- (void)deletePasswordWithCompletionHandler:(void (^)(BOOL deleted))completionHandler;
/// As deletePassword, but the list of failures stays, with its questions and unsent edits.
- (void)forgetSessionWithCompletionHandler:(void (^)(BOOL forgotten))completionHandler;

/**
 * @brief Whether the account's folder is kept downloaded as a whole, also if chosen in Finder. Nil means that the extension cannot tell.
 */
- (void)getKeepsEverythingDownloadedWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(NSNumber *keeps))completionHandler;

/**
 * @brief Keep the account's folder downloaded, or allow its removal again. What the user left out stays left out.
 *
 * reportOpenFailuresChangedForDomainIdentifier announces the end. Keeping replies once everything is listed, and fails if this Mac has no room for it.
 */
- (void)setKeepsEverythingDownloaded:(BOOL)keeps
                   completionHandler:(void (NS_SWIFT_SENDABLE ^)(NSError *error))completionHandler;

/**
 * @brief Hold every change back, or let them go again, and save that for the next launch.
 *
 * While paused, running uploads and downloads are stopped and what macOS asks for is refused, to be repeated later. The answer comes once that is in effect.
 */
- (void)setSyncPaused:(BOOL)paused completionHandler:(void (NS_SWIFT_SENDABLE ^)(void))completionHandler;

/**
 * @brief Send nothing to the server of this domain until told otherwise, and save that for the next launch.
 *
 * "terms" while new terms of service wait to be accepted, "unsupportedVersion" while the server's version is not supported, nil to go on. Terms are also noticed by the extension, which reports them and looks again by itself: nil ends their hold only after the server itself says that they are accepted.
 * Held like a pause: running transfers are stopped, what macOS asks for is repeated later, and no question is asked.
 */
- (void)setServerHold:(NSString *)reason completionHandler:(void (NS_SWIFT_SENDABLE ^)(void))completionHandler NS_SWIFT_NAME(setServerHold(_:completionHandler:));

/**
 * @brief Set the patterns of the files that are not uploaded, and save them for the next launch.
 */
- (void)setIgnoreList:(NSArray<NSString *> *)ignoreList;

/**
 * @brief Set the number of files above which macOS asks before a deletion, and save it for the next launch.
 *
 * The rules of the alert are in the extension's Info.plist. Zero asks before every deletion.
 */
- (void)setDeletionWarningLimit:(NSInteger)limit NS_SWIFT_NAME(setDeletionWarningLimit(_:));

/**
 * @brief Process numeric WebDAV file IDs received from notify-push.
 *
 * An empty array represents a legacy notification without file IDs and must trigger a refresh.
 * Otherwise, the extension refreshes only if at least one file ID belongs to locally known metadata.
 */
- (void)processFileIdsChanged:(NSArray<NSNumber *> *)fileIds
             completionHandler:(void(^)(BOOL processed))completionHandler;

/**
 * @brief Get everything that failed and did not succeed since, also in an earlier process.
 *
 * Either the list or the error is nil. An error means that the extension cannot tell, not that nothing failed.
 * The main app is told with reportOpenFailuresChangedForDomainIdentifier when it should ask again.
 */
- (void)getOpenFailuresWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(OpenFailureList *list, NSError *error))completionHandler;

/**
 * @brief Have getPendingActionsWithCompletionHandler: list the next page of a long list of questions, and the first after the last.
 */
- (void)showNextQuestionsWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(void))completionHandler;

/**
 * @brief Which of these items OpenFailureList.itemCount counts, for those the cut lists leave out.
 *
 * Nil means that the extension cannot tell.
 */
- (void)getItemsCountedAmong:(NSArray<NSString *> *)itemIdentifiers completionHandler:(void (NS_SWIFT_SENDABLE ^)(NSArray<NSString *> *counted))completionHandler NS_SWIFT_NAME(getItemsCounted(among:completionHandler:));

/**
 * @brief What a problem report needs from the engine: the failures, and the server's version as far as the engine heard it.
 *
 * Unlike getOpenFailuresWithCompletionHandler it starts nothing, and it sends no request. The list is nil if the extension cannot tell.
 */
- (void)getReportFactsWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(OpenFailureList *failures, NSString *serverVersion))completionHandler;

/**
 * @brief Get the queue, the uploads the user canceled, and the questions.
 *
 * Nil means that the extension cannot tell. reportOpenFailuresChangedForDomainIdentifier also announces changed questions and canceled uploads, but not what begins or ends without a failure.
 */
- (void)getPendingActionsWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(PendingActions *actions))completionHandler;

/**
 * @brief Get what this Mac uploaded, downloaded and deleted lately.
 */
- (void)getRecentTransfersWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(TransferRecordList *list))completionHandler;

/**
 * @brief Cancel an operation of the queue.
 *
 * An upload, running or waiting: nothing more is sent, and the item is listed as a CancelledUpload. If all of it was sent already, the answer waits for the server's, which can take minutes.
 *
 * A deletion that waits: the item comes back when macOS offers the deletion again. The main app has to tell macOS that its error is resolved. A deletion whose request got no answer is looked up on the server first.
 *
 * A download that waits is only forgotten, because macOS gave it up already. This does not stop a running download: macOS repeats one the extension ends by itself, but not one that the app cancels through the progress macOS publishes for the file.
 */
- (void)cancelOperationWithIdentifier:(NSString *)itemIdentifier
                            operation:(SyncOperationKind)operation
                    completionHandler:(void (NS_SWIFT_SENDABLE ^)(OperationCancellation result, NSError *error))completionHandler;

/**
 * @brief Answer a question. An answer to an earlier revision does nothing.
 *
 * After trying again was accepted, the main app must have macOS offer the item once more.
 *
 * For an item that is on the server, the engine first compares every version the choice is about with the server, which takes its time. If one changed, the answer is QuestionAnswerChanged and the question has a new revision; an unreachable server is a failure. After it was accepted, the main app does what QuestionChoice says, and the question ends once the engine learns of that. Only keeping both, or the item, ends it at once.
 */
- (void)answerQuestionWithIdentifier:(NSString *)itemIdentifier
                            revision:(NSInteger)revision
                              choice:(QuestionChoice)choice
                   completionHandler:(void (NS_SWIFT_SENDABLE ^)(QuestionAnswer result, NSError *error))completionHandler;

/**
 * @brief Why the database cannot be used, nil if it can or was not opened yet.
 *
 * reportOpenFailuresChangedForDomainIdentifier also announces that this changed.
 */
- (void)getDatabaseFaultWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(DatabaseFault *fault))completionHandler;

/**
 * @brief Answer what to do about the database.
 *
 * Losses, also when there are none, mean that it was done. Neither losses nor an error mean that the problem is another one now, and nothing happened.
 */
- (void)answerDatabaseFault:(DatabaseFaultKind)kind
                     choice:(DatabaseFaultChoice)choice
          completionHandler:(void (NS_SWIFT_SENDABLE ^)(DatabaseLosses *losses, NSError *error))completionHandler
    NS_SWIFT_NAME(answerDatabaseFault(_:choice:completionHandler:));

/**
 * @brief What repairs lost which was not acknowledged, nil if nothing.
 *
 * It is stored, so that it is told also if the reply to the answer got lost.
 */
- (void)getDatabaseLossesWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(DatabaseLosses *losses))completionHandler;

/**
 * @brief The user was shown these losses.
 */
- (void)acknowledgeDatabaseLosses:(DatabaseLosses *)losses
                completionHandler:(void (NS_SWIFT_SENDABLE ^)(void))completionHandler
    NS_SWIFT_NAME(acknowledgeDatabaseLosses(_:completionHandler:));

/**
 * @brief Ask macOS once more for all items, on the user's wish, while they are awaited. Nothing happens otherwise.
 */
- (void)offerItemsAgainWithCompletionHandler:(void (NS_SWIFT_SENDABLE ^)(NSError *error))completionHandler
    NS_SWIFT_NAME(offerItemsAgain(completionHandler:));

@end

#endif /* ClientCommunicationProtocol_h */
