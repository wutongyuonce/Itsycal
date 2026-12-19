//
//  Created by Sanjay Madan on 12/9/16.
//  Copyright © 2016 Mowglii. All rights reserved.
//

#import "MoLoginItem.h"

// LSSharedFileList API was deprecated in macOS 10.11
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static BOOL LoginItemMatchesApp(NSURL *itemURL, NSURL *appURL)
{
    if (!itemURL.isFileURL || !appURL.isFileURL) return NO;
    NSString *itemPath = itemURL.URLByStandardizingPath.URLByResolvingSymlinksInPath.path;
    NSString *appPath = appURL.URLByStandardizingPath.URLByResolvingSymlinksInPath.path;
    return [itemPath isEqualToString:appPath];
}

BOOL MOIsLoginItemEnabled(void)
{
    BOOL isEnabled = NO;
    NSURL *appURL = [[NSBundle mainBundle] bundleURL];
    LSSharedFileListRef loginItemsRef = LSSharedFileListCreate(NULL, kLSSharedFileListSessionLoginItems, NULL);

    if (loginItemsRef) {
        UInt32 seedValue;
        NSArray *loginItems = CFBridgingRelease(LSSharedFileListCopySnapshot(loginItemsRef, &seedValue));
        for (id item in loginItems) {
            LSSharedFileListItemRef itemRef = (__bridge LSSharedFileListItemRef)item;
            NSURL *pathURL = CFBridgingRelease(LSSharedFileListItemCopyResolvedURL(itemRef, 0, NULL));
            if (LoginItemMatchesApp(pathURL, appURL)) {
                isEnabled = YES;
                break;
            }
        }
        CFRelease(loginItemsRef);
    }
    return isEnabled;
}

BOOL MODisableLoginItem(NSError **error)
{
    NSURL *appURL = [[NSBundle mainBundle] bundleURL];
    LSSharedFileListRef loginItemsRef = LSSharedFileListCreate(NULL, kLSSharedFileListSessionLoginItems, NULL);
    NSArray *loginItems = loginItemsRef ? CFBridgingRelease(LSSharedFileListCopySnapshot(loginItemsRef, NULL)) : nil;
    OSStatus status = loginItems ? noErr : kLSUnknownErr;
    for (id item in loginItems) {
        LSSharedFileListItemRef itemRef = (__bridge LSSharedFileListItemRef)item;
        NSURL *pathURL = CFBridgingRelease(LSSharedFileListItemCopyResolvedURL(itemRef, 0, NULL));
        if (LoginItemMatchesApp(pathURL, appURL)) {
            status = LSSharedFileListItemRemove(loginItemsRef, itemRef);
            if (status != noErr) break;
        }
    }
    if (loginItemsRef) CFRelease(loginItemsRef);
    if (status != noErr && error) {
        *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:@{
            NSLocalizedDescriptionKey: NSLocalizedString(@"Could not remove Itsycal's login item.", @""),
        }];
    }
    return status == noErr;
}

void MOEnableLoginItem(BOOL enable)
{
    if (!enable) {
        MODisableLoginItem(NULL);
        return;
    }
    NSString *appPath = [[NSBundle mainBundle] bundlePath];
    LSSharedFileListRef loginItemsRef = LSSharedFileListCreate(NULL, kLSSharedFileListSessionLoginItems, NULL);

    if (loginItemsRef) {
        // We call LSSharedFileListInsertItemURL to insert the item at the bottom of Login Items list.
        CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:appPath];
        LSSharedFileListItemRef item = LSSharedFileListInsertItemURL(loginItemsRef, kLSSharedFileListItemLast, NULL, NULL, url, NULL, NULL);
        if (item != NULL) CFRelease(item);
        CFRelease(loginItemsRef);
    }
}

#pragma clang diagnostic pop
