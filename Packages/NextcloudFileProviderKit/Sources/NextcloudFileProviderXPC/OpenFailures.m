/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "OpenFailures.h"

@implementation OpenFailure

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItemIdentifier:(NSString *)itemIdentifier
                             operation:(SyncOperationKind)operation
                                  kind:(SyncFailureKind)kind
                                  name:(NSString *)name
                                  path:(NSString *)path
                                  date:(NSDate *)date {
    self = [super init];
    if (self) {
        _itemIdentifier = [itemIdentifier copy];
        _operation = operation;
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
                              operation:[coder decodeIntegerForKey:@"operation"]
                                   kind:[coder decodeIntegerForKey:@"kind"]
                                   name:name
                                   path:[coder decodeObjectOfClass:NSString.class forKey:@"path"]
                                   date:date];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.itemIdentifier forKey:@"itemIdentifier"];
    [coder encodeInteger:self.operation forKey:@"operation"];
    [coder encodeInteger:self.kind forKey:@"kind"];
    [coder encodeObject:self.name forKey:@"name"];
    [coder encodeObject:self.path forKey:@"path"];
    [coder encodeObject:self.date forKey:@"date"];
}

@end

@implementation OpenFailureList

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges {
    return [self initWithFailures:failures totalCount:totalCount hasReadRemoteChanges:hasReadRemoteChanges isAwaitingImport:NO];
}

- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport {
    return [self initWithFailures:failures
                       totalCount:totalCount
             hasReadRemoteChanges:hasReadRemoteChanges
                 isAwaitingImport:isAwaitingImport
                     hasKeptItems:NO
               isListingKeptItems:NO
                 missingKeptFiles:0
         hasUnreadableKeptFolders:NO];
}

- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport
                    hasKeptItems:(BOOL)hasKeptItems
              isListingKeptItems:(BOOL)isListingKeptItems
                missingKeptFiles:(NSInteger)missingKeptFiles
        hasUnreadableKeptFolders:(BOOL)hasUnreadableKeptFolders {
    return [self initWithFailures:failures
                       totalCount:totalCount
             hasReadRemoteChanges:hasReadRemoteChanges
                 isAwaitingImport:isAwaitingImport
                     hasKeptItems:hasKeptItems
               isListingKeptItems:isListingKeptItems
                 missingKeptFiles:missingKeptFiles
         hasUnreadableKeptFolders:hasUnreadableKeptFolders
                        itemCount:totalCount];
}

- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport
                    hasKeptItems:(BOOL)hasKeptItems
              isListingKeptItems:(BOOL)isListingKeptItems
                missingKeptFiles:(NSInteger)missingKeptFiles
        hasUnreadableKeptFolders:(BOOL)hasUnreadableKeptFolders
                       itemCount:(NSInteger)itemCount {
    return [self initWithFailures:failures
                       totalCount:totalCount
             hasReadRemoteChanges:hasReadRemoteChanges
                 isAwaitingImport:isAwaitingImport
                     hasKeptItems:hasKeptItems
               isListingKeptItems:isListingKeptItems
                 missingKeptFiles:missingKeptFiles
         hasUnreadableKeptFolders:hasUnreadableKeptFolders
                        itemCount:itemCount
         unlistedWaitingForServer:@[]];
}

- (instancetype)initWithFailures:(NSArray<OpenFailure *> *)failures
                      totalCount:(NSInteger)totalCount
            hasReadRemoteChanges:(BOOL)hasReadRemoteChanges
                isAwaitingImport:(BOOL)isAwaitingImport
                    hasKeptItems:(BOOL)hasKeptItems
              isListingKeptItems:(BOOL)isListingKeptItems
                missingKeptFiles:(NSInteger)missingKeptFiles
        hasUnreadableKeptFolders:(BOOL)hasUnreadableKeptFolders
                       itemCount:(NSInteger)itemCount
        unlistedWaitingForServer:(NSArray<NSString *> *)unlistedWaitingForServer {
    self = [super init];
    if (self) {
        _failures = [failures copy];
        _totalCount = totalCount;
        _hasReadRemoteChanges = hasReadRemoteChanges;
        _isAwaitingImport = isAwaitingImport;
        _hasKeptItems = hasKeptItems;
        _isListingKeptItems = isListingKeptItems;
        _missingKeptFiles = missingKeptFiles;
        _hasUnreadableKeptFolders = hasUnreadableKeptFolders;
        _itemCount = itemCount;
        _unlistedWaitingForServer = [unlistedWaitingForServer copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSArray<OpenFailure *> *failures = [coder decodeArrayOfObjectsOfClass:OpenFailure.class forKey:@"failures"];
    if (!failures || ![coder containsValueForKey:@"totalCount"]) {
        return nil;
    }
    return [self initWithFailures:failures
                       totalCount:[coder decodeIntegerForKey:@"totalCount"]
             hasReadRemoteChanges:[coder decodeBoolForKey:@"hasReadRemoteChanges"]
                 isAwaitingImport:[coder decodeBoolForKey:@"isAwaitingImport"]
                     hasKeptItems:[coder decodeBoolForKey:@"hasKeptItems"]
               isListingKeptItems:[coder decodeBoolForKey:@"isListingKeptItems"]
                 missingKeptFiles:[coder decodeIntegerForKey:@"missingKeptFiles"]
         hasUnreadableKeptFolders:[coder decodeBoolForKey:@"hasUnreadableKeptFolders"]
                        itemCount:[coder containsValueForKey:@"itemCount"] ? [coder decodeIntegerForKey:@"itemCount"] : -1
         unlistedWaitingForServer:[coder decodeArrayOfObjectsOfClass:NSString.class forKey:@"unlistedWaitingForServer"] ?: @[]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.failures forKey:@"failures"];
    [coder encodeInteger:self.totalCount forKey:@"totalCount"];
    [coder encodeBool:self.hasReadRemoteChanges forKey:@"hasReadRemoteChanges"];
    [coder encodeBool:self.isAwaitingImport forKey:@"isAwaitingImport"];
    [coder encodeBool:self.hasKeptItems forKey:@"hasKeptItems"];
    [coder encodeBool:self.isListingKeptItems forKey:@"isListingKeptItems"];
    [coder encodeInteger:self.missingKeptFiles forKey:@"missingKeptFiles"];
    [coder encodeBool:self.hasUnreadableKeptFolders forKey:@"hasUnreadableKeptFolders"];
    [coder encodeInteger:self.itemCount forKey:@"itemCount"];
    [coder encodeObject:self.unlistedWaitingForServer forKey:@"unlistedWaitingForServer"];
}

@end
