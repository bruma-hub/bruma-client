/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef DatabaseFault_h
#define DatabaseFault_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** Why the metadata database of a domain cannot be used. */
typedef NS_ENUM(NSInteger, DatabaseFaultKind) {
    /** Repairing it loses something. */
    DatabaseFaultKindDamaged = 1,
    DatabaseFaultKindNewerVersion = 2,
    DatabaseFaultKindMissing = 3,
    /** It may work later: disk full, no permission, in use. */
    DatabaseFaultKindCannotOpen = 4
};

/** What an answer has the engine do. */
typedef NS_ENUM(NSInteger, DatabaseFaultChoice) {
    /** Only for a damaged one: a new file with every row that can be read. */
    DatabaseFaultChoiceRepair = 1,
    /** For a newer or missing one: start an empty file and import the items again. */
    DatabaseFaultChoiceRebuild = 2,
    /** Only for one that cannot be opened. */
    DatabaseFaultChoiceTryAgain = 3
};

/**
 * @brief How many rows a repair cannot read. -1 means that there is no telling.
 */
NS_SWIFT_SENDABLE
@interface DatabaseLosses : NSObject <NSSecureCoding>

/** Records of files and folders, with their "Always Keep Downloaded" marks. */
@property (nonatomic, readonly) NSInteger items;
/** Which items are not synced on purpose. */
@property (nonatomic, readonly) NSInteger exclusionMarks;
/** Uploads and edits that were not finished. */
@property (nonatomic, readonly) NSInteger unfinishedUploads;
/** Failures, questions and canceled operations. */
@property (nonatomic, readonly) NSInteger failures;

- (instancetype)initWithItems:(NSInteger)items
               exclusionMarks:(NSInteger)exclusionMarks
            unfinishedUploads:(NSInteger)unfinishedUploads
                     failures:(NSInteger)failures;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_SWIFT_SENDABLE
@interface DatabaseFault : NSObject <NSSecureCoding>

@property (nonatomic, readonly) DatabaseFaultKind kind;
/** Only for a damaged one. */
@property (nonatomic, readonly, nullable) DatabaseLosses *losses;
/** Only for one that cannot be opened: what SQLite or macOS said. */
@property (nonatomic, readonly, copy, nullable) NSString *reason;

- (instancetype)initWithKind:(DatabaseFaultKind)kind
                      losses:(nullable DatabaseLosses *)losses
                      reason:(nullable NSString *)reason;
- (nullable instancetype)initWithCoder:(NSCoder *)coder;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END

#endif /* DatabaseFault_h */
