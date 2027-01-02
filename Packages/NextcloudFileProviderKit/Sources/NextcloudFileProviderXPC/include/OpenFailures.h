/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef OpenFailures_h
#define OpenFailures_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** What failed. The metadata database stores these values, so they never change. */
typedef NS_ENUM(NSInteger, SyncOperationKind) {
    SyncOperationKindCreate = 1,
    SyncOperationKindModify = 2,
    SyncOperationKindDelete = 3,
    /** Downloading the contents. */
    SyncOperationKindFetch = 4,
    /** Listing a folder for macOS. */
    SyncOperationKindEnumerate = 5,
    /** Looking for changes on the server in everything this Mac holds. With an item, macOS could not be told about this one. */
    SyncOperationKindScan = 6
};

/** Why it failed. The metadata database stores these values, so they never change. */
typedef NS_ENUM(NSInteger, SyncFailureKind) {
    /** macOS retries by itself only when creating and modifying. Otherwise it waits until this error is signalled as resolved. */
    SyncFailureKindServerUnreachable = 1,
    /** macOS retries by itself. */
    SyncFailureKindTemporary = 2,
    /** This Mac has not enough free space. macOS retries by itself. */
    SyncFailureKindDiskFull = 3,
    SyncFailureKindSignInRequired = 4,
    /** The server has not enough free space. */
    SyncFailureKindStorageFull = 5,
    SyncFailureKindNotPermitted = 6,
    /** Repeating it would fail again. */
    SyncFailureKindPermanent = 7,
    /** Another item has the name. macOS renames one of them. */
    SyncFailureKindNameTaken = 8,
    /** The folder of the item is not on the server. macOS creates it again for a new item. */
    SyncFailureKindFolderMissing = 9,
    /** The server changes nothing in its trash. macOS waits until this error is signalled as resolved, but retries a new file by itself. */
    SyncFailureKindInTrash = 10,
    /** The server no longer has the item, and its contents are not on this Mac. Repeating it would fail again. */
    SyncFailureKindNeverDownloaded = 11,
    /** The server may have the file already, and nothing can tell. Repeating it could create another one. */
    SyncFailureKindUnconfirmedUpload = 12,
    /** Somebody deleted the file on the server, or the folder, while it was changed here. It waits for the user. */
    SyncFailureKindDeletedOnServer = 13,
    /** The item was moved into a folder that an ignored pattern keeps on this Mac, and stays where it was on the server. */
    SyncFailureKindKeptBackFolder = 14,
    /** This and the two below are never stored: said instead of SyncFailureKindTemporary while a lock is on the file. Here a person's, not one's own. */
    SyncFailureKindLockedByOthers = 15,
    /** A program's lock, also one of a program of this person. */
    SyncFailureKindLockedByApp = 16,
    /** A lock which does not say who holds it. */
    SyncFailureKindLocked = 17
};

/**
 * @brief An operation that failed and did not succeed since.
 */
NS_SWIFT_SENDABLE
@interface OpenFailure : NSObject <NSSecureCoding>

@property (nonatomic, readonly, copy) NSString *itemIdentifier;
@property (nonatomic, readonly) SyncOperationKind operation;
@property (nonatomic, readonly) SyncFailureKind kind;
/** Empty for the top-level folder, the Trash and the scan, and if it is not known. */
@property (nonatomic, readonly, copy) NSString *name;
/** Relative to the account's top-level folder, nil if it is not known. */
@property (nonatomic, readonly, copy, nullable) NSString *path;
/** When it failed the last time. */
@property (nonatomic, readonly, copy) NSDate *date;

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             operation:(SyncOperationKind)operation
                                  kind:(SyncFailureKind)kind
                                  name:(NSString *)name
                                  path:(nullable NSString *)path
                                  date:(NSDate *)date;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * @brief Everything of one domain that failed and did not succeed since.
 */
NS_SWIFT_SENDABLE
@interface OpenFailureList : NSObject <NSSecureCoding>

/** The latest first. */
@property (nonatomic, readonly, copy) NSArray<OpenFailure *> *failures;
/** Higher than the number of failures if the list was too long to be sent. */
@property (nonatomic, readonly) NSInteger totalCount;
/** The items which are not synced or have a question about their versions, each once, also beyond the cut list. What could only not be read is not among them. -1 from an extension which does not say. */
@property (nonatomic, readonly) NSInteger itemCount;
/** The items beyond the cut list whose changes all wait for the server. While syncing is paused, they are held back and no errors. */
@property (nonatomic, readonly, copy) NSArray<NSString *> *unlistedWaitingForServer;
/**
 * NO while the last search for changes on the server did not get to its end, and before the first one with a new or replaced database.
 * Then an empty list does not mean that everything is synced.
 */
@property (nonatomic, readonly) BOOL hasReadRemoteChanges;
/** YES while macOS has not finished offering the items of a replaced database again. */
@property (nonatomic, readonly) BOOL isAwaitingImport;

/** Whether the user keeps anything downloaded. */
@property (nonatomic, readonly) BOOL hasKeptItems;
/** YES while a kept folder, or one below it, was not listed to the end. Then the missing files are not all of them. */
@property (nonatomic, readonly) BOOL isListingKeptItems;
/** YES while a folder below a pin cannot be read. Its files are not among the missing ones. */
@property (nonatomic, readonly) BOOL hasUnreadableKeptFolders;
/** The kept files whose current contents are not on this Mac. Never cut. */
@property (nonatomic, readonly) NSInteger missingKeptFiles;

- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport;
- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport
                    hasKeptItems:(BOOL)hasKeptItems
              isListingKeptItems:(BOOL)isListingKeptItems
                missingKeptFiles:(NSInteger)missingKeptFiles
        hasUnreadableKeptFolders:(BOOL)hasUnreadableKeptFolders;
- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport
                    hasKeptItems:(BOOL)hasKeptItems
              isListingKeptItems:(BOOL)isListingKeptItems
                missingKeptFiles:(NSInteger)missingKeptFiles
        hasUnreadableKeptFolders:(BOOL)hasUnreadableKeptFolders
                       itemCount:(NSInteger)itemCount;
- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport
                    hasKeptItems:(BOOL)hasKeptItems
              isListingKeptItems:(BOOL)isListingKeptItems
                missingKeptFiles:(NSInteger)missingKeptFiles
        hasUnreadableKeptFolders:(BOOL)hasUnreadableKeptFolders
                       itemCount:(NSInteger)itemCount
        unlistedWaitingForServer:(NSArray<NSString *> *)unlistedWaitingForServer;
- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END

#endif /* OpenFailures_h */
