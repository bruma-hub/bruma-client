/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2026 Bruma project
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "DatabaseFault.h"

@implementation DatabaseLosses

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithItems:(NSInteger)items
               exclusionMarks:(NSInteger)exclusionMarks
            unfinishedUploads:(NSInteger)unfinishedUploads
                     failures:(NSInteger)failures {
    self = [super init];
    if (self) {
        _items = items;
        _exclusionMarks = exclusionMarks;
        _unfinishedUploads = unfinishedUploads;
        _failures = failures;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    return [self initWithItems:[coder decodeIntegerForKey:@"items"]
                exclusionMarks:[coder decodeIntegerForKey:@"exclusionMarks"]
             unfinishedUploads:[coder decodeIntegerForKey:@"unfinishedUploads"]
                      failures:[coder decodeIntegerForKey:@"failures"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeInteger:self.items forKey:@"items"];
    [coder encodeInteger:self.exclusionMarks forKey:@"exclusionMarks"];
    [coder encodeInteger:self.unfinishedUploads forKey:@"unfinishedUploads"];
    [coder encodeInteger:self.failures forKey:@"failures"];
}

@end

@implementation DatabaseFault

+ (BOOL)supportsSecureCoding {
    return YES;
}

- (instancetype)initWithKind:(DatabaseFaultKind)kind
                      losses:(DatabaseLosses *)losses
                      reason:(NSString *)reason {
    self = [super init];
    if (self) {
        _kind = kind;
        _losses = losses;
        _reason = [reason copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if (![coder containsValueForKey:@"kind"]) {
        return nil;
    }
    return [self initWithKind:[coder decodeIntegerForKey:@"kind"]
                       losses:[coder decodeObjectOfClass:DatabaseLosses.class forKey:@"losses"]
                       reason:[coder decodeObjectOfClass:NSString.class forKey:@"reason"]];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeInteger:self.kind forKey:@"kind"];
    [coder encodeObject:self.losses forKey:@"losses"];
    [coder encodeObject:self.reason forKey:@"reason"];
}

@end
