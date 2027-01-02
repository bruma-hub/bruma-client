/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "PendingActions.h"

@implementation KeptCopy

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                                  name:(NSString *)name
                                  path:(NSString *)path
                                digest:(NSString *)digest
                        replacedDigest:(NSString *)replacedDigest
                              progress:(QuestionProgress)progress {
    self = [super init];
    if (self) {
        _itemIdentifier = [itemIdentifier copy];
        _name = [name copy];
        _path = [path copy];
        _digest = [digest copy];
        _replacedDigest = [replacedDigest copy];
        _progress = progress;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *itemIdentifier = [coder decodeObjectOfClass:NSString.class forKey:@"itemIdentifier"];
    NSString *name = [coder decodeObjectOfClass:NSString.class forKey:@"name"];
    NSString *digest = [coder decodeObjectOfClass:NSString.class forKey:@"digest"];
    if (!itemIdentifier || !name || !digest) {
        return nil;
    }
    return [self initWithItemIdentifier:itemIdentifier
                                   name:name
                                   path:[coder decodeObjectOfClass:NSString.class forKey:@"path"]
                                 digest:digest
                         replacedDigest:[coder decodeObjectOfClass:NSString.class forKey:@"replacedDigest"]
                               progress:[coder decodeIntegerForKey:@"progress"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.itemIdentifier forKey:@"itemIdentifier"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.path forKey:@"path"];
    [coder encodeObject:self.digest forKey:@"digest"];
    [coder encodeObject:self.replacedDigest forKey:@"replacedDigest"];
    [coder encodeInteger:self.progress forKey:@"progress"];
}

@end

@implementation PendingQuestion

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             situation:(QuestionSituation)situation
                                  name:(NSString *)name
                                  path:(NSString *)path
                              revision:(NSInteger)revision
                                  date:(NSDate *)date
                            heldDigest:(NSString *)heldDigest
                              keptCopy:(KeptCopy *)keptCopy {
    self = [super init];
    if (self) {
        _itemIdentifier = [itemIdentifier copy];
        _situation = situation;
        _name = [name copy];
        _path = [path copy];
        _revision = revision;
        _date = [date copy];
        _heldDigest = [heldDigest copy];
        _keptCopy = keptCopy;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *itemIdentifier = [coder decodeObjectOfClass:NSString.class forKey:@"itemIdentifier"];
    NSString *name = [coder decodeObjectOfClass:NSString.class forKey:@"name"];
    NSDate *date = [coder decodeObjectOfClass:NSDate.class forKey:@"date"];
    if (!itemIdentifier || !name || !date) {
        return nil;
    }
    return [self initWithItemIdentifier:itemIdentifier
                              situation:[coder decodeIntegerForKey:@"situation"]
                                   name:name
                                   path:[coder decodeObjectOfClass:NSString.class forKey:@"path"]
                               revision:[coder decodeIntegerForKey:@"revision"]
                                   date:date
                             heldDigest:[coder decodeObjectOfClass:NSString.class forKey:@"heldDigest"]
                               keptCopy:[coder decodeObjectOfClass:KeptCopy.class forKey:@"keptCopy"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.itemIdentifier forKey:@"itemIdentifier"];
    [coder encodeInteger:self.situation forKey:@"situation"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.path forKey:@"path"];
    [coder encodeInteger:self.revision forKey:@"revision"];
    [coder encodeObject:self.date forKey:@"date"];
    [coder encodeObject:self.heldDigest forKey:@"heldDigest"];
    [coder encodeObject:self.keptCopy forKey:@"keptCopy"];
}

@end

@implementation QueuedOperation

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             operation:(SyncOperationKind)operation
                               purpose:(QueuedOperationPurpose)purpose
                                  name:(NSString *)name
                                  path:(NSString *)path
                          waitingSince:(NSDate *)waitingSince
                        canBeCancelled:(BOOL)canBeCancelled {
    return [self initWithItemIdentifier:itemIdentifier operation:operation purpose:purpose name:name path:path waitingSince:waitingSince canBeCancelled:canBeCancelled completedBytes:0 totalBytes:0];
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             operation:(SyncOperationKind)operation
                               purpose:(QueuedOperationPurpose)purpose
                                  name:(NSString *)name
                                  path:(NSString *)path
                          waitingSince:(NSDate *)waitingSince
                        canBeCancelled:(BOOL)canBeCancelled
                        completedBytes:(int64_t)completedBytes
                            totalBytes:(int64_t)totalBytes {
    self = [super init];
    if (self) {
        _itemIdentifier = [itemIdentifier copy];
        _operation = operation;
        _purpose = purpose;
        _name = [name copy];
        _path = [path copy];
        _waitingSince = [waitingSince copy];
        _canBeCancelled = canBeCancelled;
        _completedBytes = completedBytes;
        _totalBytes = totalBytes;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *itemIdentifier = [coder decodeObjectOfClass:NSString.class forKey:@"itemIdentifier"];
    NSString *name = [coder decodeObjectOfClass:NSString.class forKey:@"name"];
    if (!itemIdentifier || !name) {
        return nil;
    }
    return [self initWithItemIdentifier:itemIdentifier
                              operation:[coder decodeIntegerForKey:@"operation"]
                                purpose:[coder decodeIntegerForKey:@"purpose"]
                                   name:name
                                   path:[coder decodeObjectOfClass:NSString.class forKey:@"path"]
                           waitingSince:[coder decodeObjectOfClass:NSDate.class forKey:@"waitingSince"]
                         canBeCancelled:[coder decodeBoolForKey:@"canBeCancelled"]
                         completedBytes:[coder decodeInt64ForKey:@"completedBytes"]
                             totalBytes:[coder decodeInt64ForKey:@"totalBytes"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.itemIdentifier forKey:@"itemIdentifier"];
    [coder encodeInteger:self.operation forKey:@"operation"];
    [coder encodeInteger:self.purpose forKey:@"purpose"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.path forKey:@"path"];
    [coder encodeObject:self.waitingSince forKey:@"waitingSince"];
    [coder encodeBool:self.canBeCancelled forKey:@"canBeCancelled"];
    [coder encodeInt64:self.completedBytes forKey:@"completedBytes"];
    [coder encodeInt64:self.totalBytes forKey:@"totalBytes"];
}

@end

@implementation CancelledUpload

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                                  name:(NSString *)name
                                  path:(NSString *)path
                              revision:(NSInteger)revision
                                  date:(NSDate *)date {
    self = [super init];
    if (self) {
        _itemIdentifier = [itemIdentifier copy];
        _name = [name copy];
        _path = [path copy];
        _revision = revision;
        _date = [date copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *itemIdentifier = [coder decodeObjectOfClass:NSString.class forKey:@"itemIdentifier"];
    NSString *name = [coder decodeObjectOfClass:NSString.class forKey:@"name"];
    NSDate *date = [coder decodeObjectOfClass:NSDate.class forKey:@"date"];
    if (!itemIdentifier || !name || !date) {
        return nil;
    }
    return [self initWithItemIdentifier:itemIdentifier
                                   name:name
                                   path:[coder decodeObjectOfClass:NSString.class forKey:@"path"]
                               revision:[coder decodeIntegerForKey:@"revision"]
                                   date:date];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.itemIdentifier forKey:@"itemIdentifier"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.path forKey:@"path"];
    [coder encodeInteger:self.revision forKey:@"revision"];
    [coder encodeObject:self.date forKey:@"date"];
}

@end

@implementation PendingActions

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithOperations:(NSArray<QueuedOperation *> *)operations
                  cancelledUploads:(NSArray<CancelledUpload *> *)cancelledUploads
                         questions:(NSArray<PendingQuestion *> *)questions {
    NSInteger waiting = 0;
    for (QueuedOperation *operation in operations) {
        waiting += operation.waitingSince != nil;
    }
    return [self initWithOperations:operations
                   cancelledUploads:cancelledUploads
                          questions:questions
                   waitingItemCount:waiting
                      questionCount:questions.count];
}

- (instancetype)initWithOperations:(NSArray<QueuedOperation *> *)operations
                  cancelledUploads:(NSArray<CancelledUpload *> *)cancelledUploads
                         questions:(NSArray<PendingQuestion *> *)questions
                  waitingItemCount:(NSInteger)waitingItemCount
                     questionCount:(NSInteger)questionCount {
    self = [super init];
    if (self) {
        _waitingItemCount = waitingItemCount;
        _questionCount = questionCount;
        _operations = [operations copy];
        _cancelledUploads = [cancelledUploads copy];
        _questions = [questions copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSArray<QueuedOperation *> *operations = [coder decodeArrayOfObjectsOfClass:QueuedOperation.class forKey:@"operations"];
    NSArray<CancelledUpload *> *cancelledUploads = [coder decodeArrayOfObjectsOfClass:CancelledUpload.class forKey:@"cancelledUploads"];
    NSArray<PendingQuestion *> *questions = [coder decodeArrayOfObjectsOfClass:PendingQuestion.class forKey:@"questions"];
    if (!operations || !cancelledUploads || !questions) {
        return nil;
    }
    return [self initWithOperations:operations
                   cancelledUploads:cancelledUploads
                          questions:questions
                   waitingItemCount:[coder decodeIntegerForKey:@"waitingItemCount"]
                      questionCount:[coder decodeIntegerForKey:@"questionCount"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.operations forKey:@"operations"];
    [coder encodeObject:self.cancelledUploads forKey:@"cancelledUploads"];
    [coder encodeObject:self.questions forKey:@"questions"];
    [coder encodeInteger:self.waitingItemCount forKey:@"waitingItemCount"];
    [coder encodeInteger:self.questionCount forKey:@"questionCount"];
}

@end

@implementation TransferRecord

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                                  kind:(TransferKind)kind
                                  name:(NSString *)name
                                  path:(NSString *)path
                                  date:(NSDate *)date {
    self = [super init];
    if (self) {
        _itemIdentifier = [itemIdentifier copy];
        _kind = kind;
        _name = [name copy];
        _path = [path copy];
        _date = [date copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *itemIdentifier = [coder decodeObjectOfClass:NSString.class forKey:@"itemIdentifier"];
    NSString *name = [coder decodeObjectOfClass:NSString.class forKey:@"name"];
    NSDate *date = [coder decodeObjectOfClass:NSDate.class forKey:@"date"];
    if (!itemIdentifier || !name || !date) {
        return nil;
    }
    return [self initWithItemIdentifier:itemIdentifier
                                   kind:[coder decodeIntegerForKey:@"kind"]
                                   name:name
                                   path:[coder decodeObjectOfClass:NSString.class forKey:@"path"]
                                   date:date];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.itemIdentifier forKey:@"itemIdentifier"];
    [coder encodeInteger:self.kind forKey:@"kind"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.path forKey:@"path"];
    [coder encodeObject:self.date forKey:@"date"];
}

@end

@implementation TransferRecordList

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithRecords:(NSArray<TransferRecord *> *)records {
    self = [super init];
    if (self) {
        _records = [records copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSArray<TransferRecord *> *records = [coder decodeArrayOfObjectsOfClass:TransferRecord.class forKey:@"records"];
    if (!records) {
        return nil;
    }
    return [self initWithRecords:records];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.records forKey:@"records"];
}

@end
