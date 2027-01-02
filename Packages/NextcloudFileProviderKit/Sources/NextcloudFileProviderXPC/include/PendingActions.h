/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef PendingActions_h
#define PendingActions_h

#import <Foundation/Foundation.h>
#import "OpenFailures.h"

NS_ASSUME_NONNULL_BEGIN

/** What became of the request to cancel an operation. */
typedef NS_ENUM(NSInteger, OperationCancellation) {
    /** An error says why. */
    OperationCancellationFailed = 0,
    OperationCancellationCancelled = 1,
    /** It was not waiting anymore, or the server has it. */
    OperationCancellationAlreadyFinished = 2,
    /** Nothing more is sent. An upload: nothing tells yet whether the server has it; once macOS offers the item again, it is canceled, done, unconfirmed or a question. A deletion: an earlier request can still be carried out. */
    OperationCancellationUnconfirmed = 3
};

/** What the user has to decide about. The metadata database stores these values, so they never change. */
typedef NS_ENUM(NSInteger, QuestionSituation) {
    /** The user lacks the right, or the server refuses the item. */
    QuestionSituationNotPermitted = 1,
    /** The server may have the file already, and nothing can tell. */
    QuestionSituationUnconfirmedUpload = 2,
    /** It fails for good, for another reason. */
    QuestionSituationPermanent = 3,
    /** The edit is on the server as a copy, and the item has the server's version. Nothing is held. */
    QuestionSituationChangedOnBothSides = 4,
    /** The item is back in the server's version. Nothing is held. */
    QuestionSituationDeletedHereChangedThere = 5,
    /** The change is only on this Mac, and the server no longer has the file. */
    QuestionSituationFileDeletedThere = 6,
    /** The same for a file or new item whose folder the server no longer has. */
    QuestionSituationFolderDeletedThere = 7,
    /** Like QuestionSituationDeletedHereChangedThere, for a folder in which something was not uploaded. Only asked after the user wanted to delete it anyway. */
    QuestionSituationFolderHoldsUnsentChanges = 8,
    /** Like QuestionSituationChangedOnBothSides, for a file macOS offered again after it lost what it knew. Nothing tells which side changed. */
    QuestionSituationFoundDifferent = 9,
    /** The item is still on the server, because an ignored pattern kept a file of its name from being uploaded just before it was deleted. */
    QuestionSituationDeletedHereKeptBack = 10
};

/** What an answer has the engine do. The metadata database stores these values, so they never change. */
typedef NS_ENUM(NSInteger, QuestionChoice) {
    QuestionChoiceTryAgain = 1,
    /** Only for an unconfirmed upload. The item stays on this Mac and in the list of failures. */
    QuestionChoiceCancel = 2,

    // Changed on both sides.
    QuestionChoiceKeepBoth = 3,
    /** The engine confirms both versions. After that, the main app writes the copy into the item. */
    QuestionChoiceKeepMine = 4,
    /** The engine confirms both versions. After that, the main app puts the copy in the Trash. */
    QuestionChoiceKeepServers = 5,
    /** The main app did not write the copy into the item, so the question is open again. */
    QuestionChoiceAskAgain = 6,

    // Deleted here, changed on the server.
    QuestionChoiceKeep = 7,
    /** The engine confirms the version. After that, the main app puts the item in the Trash. */
    QuestionChoiceDeleteAnyway = 8,

    // Changed here, deleted on the server.
    /** Creates the file on the server, with the folders that are missing. */
    QuestionChoiceUploadAgain = 9,
    /** The engine confirms the question. After that, the main app puts the item in the Trash. */
    QuestionChoiceDiscard = 10,

    /** Only for a CancelledUpload. The main app then has macOS offer the item again. */
    QuestionChoiceUpload = 11
};

/** How far keeping the user's version of an item got. The metadata database stores these values, so they never change. */
typedef NS_ENUM(NSInteger, QuestionProgress) {
    QuestionProgressAsked = 0,
    /** The main app may write the copy into the item. */
    QuestionProgressReplacing = 1,
    /** The server has the user's version in the item. Only the copy is left. */
    QuestionProgressReplaced = 2,
    /** The server refuses the user's version in the item for good. Never stored: it follows from the held change of the item. */
    QuestionProgressRefused = 3
};

/** What became of an answer. */
typedef NS_ENUM(NSInteger, QuestionAnswer) {
    /** An error says why. */
    QuestionAnswerFailed = 0,
    QuestionAnswerAccepted = 1,
    /** The question is another one now, or gone. Nothing happened. */
    QuestionAnswerChanged = 2
};

/**
 * @brief The user's version of a file that was changed on both sides.
 */
NS_SWIFT_SENDABLE
@interface KeptCopy : NSObject <NSSecureCoding>

@property (nonatomic, readonly, copy) NSString *itemIdentifier;
@property (nonatomic, readonly, copy) NSString *name;
/** Relative to the account's top-level folder, nil if it is not known. */
@property (nonatomic, readonly, copy, nullable) NSString *path;
/** SHA-256 of the contents, in Base64. */
@property (nonatomic, readonly, copy) NSString *digest;
/** The same for the server's version of the item. Only known while that is being replaced. */
@property (nonatomic, readonly, copy, nullable) NSString *replacedDigest;
@property (nonatomic, readonly) QuestionProgress progress;

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                                digest:(NSString *)digest
                        replacedDigest:(nullable NSString *)replacedDigest
                              progress:(QuestionProgress)progress;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * @brief A file or folder that waits for the user's decision.
 *
 * One that is held is in the list of failures too. An item can also have one question for every copy of it.
 */
NS_SWIFT_SENDABLE
@interface PendingQuestion : NSObject <NSSecureCoding>

@property (nonatomic, readonly, copy) NSString *itemIdentifier;
@property (nonatomic, readonly) QuestionSituation situation;
@property (nonatomic, readonly, copy) NSString *name;
/** Relative to the account's top-level folder, nil if it is not known. */
@property (nonatomic, readonly, copy, nullable) NSString *path;
/** An answer names it, so that it never counts for another question. */
@property (nonatomic, readonly) NSInteger revision;
/** When it was asked the last time. */
@property (nonatomic, readonly, copy) NSDate *date;
/** SHA-256 of the contents that are held, in Base64. Nil if nothing is held, or for a folder. */
@property (nonatomic, readonly, copy, nullable) NSString *heldDigest;
/** Only for an item changed on both sides. */
@property (nonatomic, readonly, nullable) KeptCopy *keptCopy;

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             situation:(QuestionSituation)situation
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                              revision:(NSInteger)revision
                                  date:(NSDate *)date
                            heldDigest:(nullable NSString *)heldDigest
                              keptCopy:(nullable KeptCopy *)keptCopy;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/** What an operation in the queue means for the user. */
typedef NS_ENUM(NSInteger, QueuedOperationPurpose) {
    QueuedOperationPurposeDownload = 1,
    /** The contents of a new file or an edit. */
    QueuedOperationPurposeUpload = 2,
    /** Also when macOS put the item in the Trash. */
    QueuedOperationPurposeDeletion = 3,
    /** A new folder, or another name or folder. */
    QueuedOperationPurposeChange = 4
};

/**
 * @brief An operation macOS asked for that runs, or that failed and is repeated.
 */
NS_SWIFT_SENDABLE
@interface QueuedOperation : NSObject <NSSecureCoding>

@property (nonatomic, readonly, copy) NSString *itemIdentifier;
@property (nonatomic, readonly) SyncOperationKind operation;
@property (nonatomic, readonly) QueuedOperationPurpose purpose;
/** Empty if it is not known. */
@property (nonatomic, readonly, copy) NSString *name;
/** Relative to the account's top-level folder, nil if it is not known. */
@property (nonatomic, readonly, copy, nullable) NSString *path;
/** When it failed the last time. Nil while it runs. */
@property (nonatomic, readonly, copy, nullable) NSDate *waitingSince;
@property (nonatomic, readonly) BOOL canBeCancelled;
/** How much of the file a running upload or download moved, and its size. Both 0 when that is not known. */
@property (nonatomic, readonly) int64_t completedBytes;
@property (nonatomic, readonly) int64_t totalBytes;

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             operation:(SyncOperationKind)operation
                               purpose:(QueuedOperationPurpose)purpose
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                          waitingSince:(nullable NSDate *)waitingSince
                        canBeCancelled:(BOOL)canBeCancelled;
- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             operation:(SyncOperationKind)operation
                               purpose:(QueuedOperationPurpose)purpose
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                          waitingSince:(nullable NSDate *)waitingSince
                        canBeCancelled:(BOOL)canBeCancelled
                        completedBytes:(int64_t)completedBytes
                            totalBytes:(int64_t)totalBytes;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * @brief A new file or an edit whose upload the user canceled, so that it is only on this Mac.
 *
 * It is neither a failure nor a question, and stays so until QuestionChoiceUpload is answered with this revision.
 */
NS_SWIFT_SENDABLE
@interface CancelledUpload : NSObject <NSSecureCoding>

@property (nonatomic, readonly, copy) NSString *itemIdentifier;
/** As macOS sent it the last time. Empty if it is not known. */
@property (nonatomic, readonly, copy) NSString *name;
/** Relative to the account's top-level folder, nil if it is not known. */
@property (nonatomic, readonly, copy, nullable) NSString *path;
@property (nonatomic, readonly) NSInteger revision;
/** When it was canceled. */
@property (nonatomic, readonly, copy) NSDate *date;

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                              revision:(NSInteger)revision
                                  date:(NSDate *)date;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * @brief What one domain is doing, and what it asks the user.
 */
NS_SWIFT_SENDABLE
@interface PendingActions : NSObject <NSSecureCoding>

/** Those that run in the order in which they began, then those that wait, the latest first. Each item once. Waiting downloads are only in the list of failures, and what is held for a question only there. A long list is cut. */
@property (nonatomic, readonly, copy) NSArray<QueuedOperation *> *operations;

/** The latest first. */
@property (nonatomic, readonly, copy) NSArray<CancelledUpload *> *cancelledUploads;

/** The latest first. A long list is one page of all of them, see showNextQuestionsWithCompletionHandler:, and what the app is busy with. */
@property (nonatomic, readonly, copy) NSArray<PendingQuestion *> *questions;

/** The items which wait in the queue or to be downloaded, each once, also those the cut lists leave out. */
@property (nonatomic, readonly) NSInteger waitingItemCount;
/** Also the questions the cut list leaves out. */
@property (nonatomic, readonly) NSInteger questionCount;

- (instancetype)initWithOperations:(NSArray<QueuedOperation *> *)operations
                  cancelledUploads:(NSArray<CancelledUpload *> *)cancelledUploads
                         questions:(NSArray<PendingQuestion *> *)questions;
- (instancetype)initWithOperations:(NSArray<QueuedOperation *> *)operations
                  cancelledUploads:(NSArray<CancelledUpload *> *)cancelledUploads
                         questions:(NSArray<PendingQuestion *> *)questions
                  waitingItemCount:(NSInteger)waitingItemCount
                     questionCount:(NSInteger)questionCount;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/** What a finished transfer did. The list of the extension stores these values, so they never change. */
typedef NS_ENUM(NSInteger, TransferKind) {
    TransferKindUploaded = 1,
    TransferKindDownloaded = 2,
    TransferKindDeleted = 3,
    TransferKindDatabaseRepaired = 4
};

/**
 * @brief An upload, download or deletion this Mac finished, or a repair of the sync information.
 */
NS_SWIFT_SENDABLE
@interface TransferRecord : NSObject <NSSecureCoding>

/** Empty for a repair. */
@property (nonatomic, readonly, copy) NSString *itemIdentifier;
@property (nonatomic, readonly) TransferKind kind;
/** Empty for a repair. */
@property (nonatomic, readonly, copy) NSString *name;
/** Relative to the account's top-level folder, nil if it is not known or the item was deleted. */
@property (nonatomic, readonly, copy, nullable) NSString *path;
@property (nonatomic, readonly, copy) NSDate *date;

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                                  kind:(TransferKind)kind
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                                  date:(NSDate *)date;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * @brief The latest finished transfers of one domain.
 */
NS_SWIFT_SENDABLE
@interface TransferRecordList : NSObject <NSSecureCoding>

/** The latest first. */
@property (nonatomic, readonly, copy) NSArray<TransferRecord *> *records;

- (instancetype)initWithRecords:(NSArray<TransferRecord *> *)records;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END

#endif /* PendingActions_h */
