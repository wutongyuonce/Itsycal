#!/usr/bin/env python3
"""Exercise install-week.py against temporary bundles, never the live app."""
import json
import os
import plistlib
import re
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import call, patch

installer = Path(__file__).resolve().parent.parent / 'Scripts' / 'install-week.py'


def make_app(root: Path, bundle: str, build: str, marker: str) -> None:
    contents = root / 'Contents'
    contents.mkdir(parents=True)
    with open(contents / 'Info.plist', 'wb') as handle:
        plistlib.dump({'CFBundleIdentifier': bundle, 'CFBundleVersion': build,
                       'CFBundleExecutable': 'stub', 'CFBundlePackageType': 'APPL'}, handle)
    macos = contents / 'MacOS'
    macos.mkdir()
    shutil.copy('/usr/bin/true', macos / 'stub')
    subprocess.run(['chmod', '+x', str(macos / 'stub')], check=True)
    resources = contents / 'Resources'
    resources.mkdir()
    (resources / marker).write_text(marker)
    subprocess.run(['codesign', '--force', '--sign', '-', str(root)], check=True,
                   capture_output=True)


def run(app: Path, stage: Path, backup: Path, *, pgrep_status: int = 1,
        cwd: Path = None, pgrep_log: Path = None) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env['PATH'] = str(stub_bin) + os.pathsep + env['PATH']
    env['ITSYCAL_TEST_PGREP_STATUS'] = str(pgrep_status)
    if pgrep_log:
        env['ITSYCAL_TEST_PGREP_LOG'] = str(pgrep_log)
    return subprocess.run([sys.executable, str(installer), '--app', str(app),
                           '--stage', str(stage), '--backup', str(backup)],
                          text=True, capture_output=True, env=env, cwd=cwd)


def check_login_items(temporary: Path) -> None:
    # Compile the real implementation with an in-memory shared file list.
    # Every LSSharedFileList call is replaced, so this cannot access user login items.
    source = temporary / 'LoginItemCheck.m'
    source.write_text(r'''#import <Cocoa/Cocoa.h>
static NSArray *items;
static NSMutableArray *removed;
static NSURL *appURL;
static BOOL failCreate, failSnapshot;
static OSStatus removeStatus;
@interface TestBundle : NSObject
+ (instancetype)mainBundle;
- (NSURL *)bundleURL;
- (NSString *)bundlePath;
- (NSString *)localizedStringForKey:(NSString *)key value:(NSString *)value table:(NSString *)table;
@end
@implementation TestBundle
+ (instancetype)mainBundle { return [self new]; }
- (NSURL *)bundleURL { return appURL; }
- (NSString *)bundlePath { return appURL.path; }
- (NSString *)localizedStringForKey:(NSString *)key value:(NSString *)value table:(NSString *)table { return key; }
@end
static LSSharedFileListRef TestCreate(void) {
    return failCreate ? NULL : (LSSharedFileListRef)CFBridgingRetain(items);
}
static CFArrayRef TestSnapshot(void) {
    return failSnapshot ? NULL : (CFArrayRef)CFBridgingRetain(items);
}
static OSStatus TestRemove(LSSharedFileListItemRef item) {
    if (removeStatus == noErr) [removed addObject:(__bridge id)item];
    return removeStatus;
}
#define NSBundle TestBundle
#define LSSharedFileListCreate(...) TestCreate()
#define LSSharedFileListCopySnapshot(...) TestSnapshot()
#define LSSharedFileListItemCopyResolvedURL(item, flags, error) ((CFURLRef)CFRetain(item))
#define LSSharedFileListItemRemove(list, item) TestRemove(item)
#define LSSharedFileListInsertItemURL(...) (abort(), (LSSharedFileListItemRef)NULL)
#import "MoLoginItem.m"
int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *root = @(argv[1]);
        appURL = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"Itsycal.app"]];
        NSURL *sibling = [NSURL fileURLWithPath:[appURL.path stringByAppendingString:@".backup"]];
        NSURL *standardized = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"./Itsycal.app"]];
        NSURL *alias = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"Alias.app"]];
        removed = [NSMutableArray new];
        items = @[sibling];
        NSCAssert(!MOIsLoginItemEnabled(), @"A similarly prefixed app is not Itsycal");
        NSError *error = nil;
        NSCAssert(MODisableLoginItem(&error) && !error && removed.count == 0, @"Never remove a sibling app");
        items = @[sibling, standardized, alias];
        NSCAssert(MOIsLoginItemEnabled(), @"Standardized paths and symlinks identify this app");
        NSCAssert((MODisableLoginItem(&error) && [removed isEqual:@[standardized, alias]]), @"Only equivalent app paths are removed");
        appURL = alias;
        items = @[standardized];
        NSCAssert(MOIsLoginItemEnabled(), @"Resolve the app path as well as the item path");
        [removed removeAllObjects];
        MOEnableLoginItem(NO);
        NSCAssert([removed isEqual:items], @"The existing preference API uses the same exact matching");
        removeStatus = permErr;
        NSCAssert(!MODisableLoginItem(&error) && error.code == permErr, @"Removal errors reach the caller");
        removeStatus = noErr;
        error = nil;
        failSnapshot = YES;
        NSCAssert(!MODisableLoginItem(&error) && error, @"Snapshot errors are not treated as an empty list");
        failSnapshot = NO;
        failCreate = YES;
        error = nil;
        NSCAssert(!MODisableLoginItem(&error) && error, @"List access errors reach the caller");
        failCreate = NO;
        items = @[];
        error = nil;
        NSCAssert(MODisableLoginItem(&error) && !error, @"No login item is already disabled");
    }
}
''')
    app = temporary / 'Itsycal.app'
    app.mkdir()
    (temporary / 'Alias.app').symlink_to(app, target_is_directory=True)
    executable = temporary / 'login-items'
    subprocess.run(['clang', '-fobjc-arc', '-fmodules', '-Wno-deprecated-declarations',
                    '-fmodules-cache-path=' + str(temporary / 'module-cache'),
                    '-I', str(installer.parent.parent / 'Itsycal' / 'MoCode'),
                    str(source), '-framework', 'Cocoa', '-o', str(executable)], check=True)
    subprocess.run([str(executable), str(temporary)], check=True)


# Verify PID handling without sending any real signal.
stop = runpy.run_path(str(installer))['stop']
with patch('subprocess.run', return_value=subprocess.CompletedProcess([], 0, '12345\n', '')), \
        patch('os.kill', side_effect=[None, ProcessLookupError]) as kill:
    stop('^synthetic-app$', 'Itsycal')
    assert kill.call_args_list == [call(12345, signal.SIGTERM), call(12345, 0)]
with patch('subprocess.run', return_value=subprocess.CompletedProcess([], 1, '12345\n', '')), \
        patch('os.kill') as kill:
    stop('^synthetic-app$', 'Itsycal')
    kill.assert_not_called()


with tempfile.TemporaryDirectory() as temporary:
    stub_bin = Path(temporary) / 'bin'
    stub_bin.mkdir()
    pgrep = stub_bin / 'pgrep'
    pgrep.write_text(r'''#!/usr/bin/env python3
import json, os, sys
if 'ITSYCAL_TEST_PGREP_LOG' in os.environ:
    with open(os.environ['ITSYCAL_TEST_PGREP_LOG'], 'a') as handle:
        handle.write(json.dumps(sys.argv[1:]) + '\n')
status = int(os.environ['ITSYCAL_TEST_PGREP_STATUS'])
if status not in (0, 1):
    sys.stderr.write('synthetic pgrep failure\n')
sys.exit(status)
''')
    pgrep.chmod(0o755)
    root = Path(temporary).resolve() / 'Applications'
    root.mkdir()
    backup = Path(temporary) / 'backup'
    backup.mkdir()
    app, stage = root / 'Itsycal.app', root / '.new.app'
    make_app(app, 'com.example.week', '1', 'old')
    make_app(stage, 'com.example.week', '2', 'new')
    result = run(app, stage, backup)
    assert result.returncode == 0, result.stderr
    assert (app / 'Contents' / 'Resources' / 'new').exists()
    assert (backup / 'Itsycal.app' / 'Contents' / 'Resources' / 'old').exists()
    assert not stage.exists()

    # The same build is rejected before anything is replaced.
    same = root / '.same.app'
    make_app(same, 'com.example.week', '2', 'same')
    same_backup = Path(temporary) / 'same-backup'
    same_backup.mkdir()
    result = run(app, same, same_backup)
    assert result.returncode != 0
    assert (app / 'Contents' / 'Resources' / 'new').exists(), 'installed bundle must be untouched'
    assert not same.exists() and not any(same_backup.iterdir()), 'rejected bundle is cleaned up'

    # Failed post-swap verification restores the old bundle and removes the new.
    bad = root / '.bad.app'
    make_app(bad, 'com.example.week', '3', 'bad')
    (bad / 'Contents' / 'Resources' / 'bad').write_text('tampered')  # breaks the signature seal
    bad_backup = Path(temporary) / 'bad-backup'
    bad_backup.mkdir()
    result = run(app, bad, bad_backup)
    assert result.returncode != 0 and 'Signature verification failed' in result.stderr, result.stderr
    assert (app / 'Contents' / 'Resources' / 'new').exists(), 'previous bundle must be restored'
    assert not (app / 'Contents' / 'Resources' / 'bad').exists()
    assert not bad.exists() and not any(bad_backup.iterdir()), 'failed bundle is removed'

    # First install has nothing to roll back to.
    first = root / '.first.app'
    first_app = root / 'First.app'
    make_app(first, 'com.example.first', '1', 'first')
    first_backup = Path(temporary) / 'first-backup'
    first_backup.mkdir()
    result = run(first_app, first, first_backup)
    assert result.returncode == 0, result.stderr
    assert (first_app / 'Contents' / 'Resources' / 'first').exists()

    # A process-query error must abort before replacing the installed bundle.
    query_stage = root / '.query-error.app'
    query_backup = Path(temporary) / 'query-backup'
    query_backup.mkdir()
    make_app(query_stage, 'com.example.week', '3', 'query-error')
    result = run(app, query_stage, query_backup, pgrep_status=2)
    assert result.returncode != 0 and 'pgrep exited 2' in result.stderr, result.stderr
    assert 'synthetic pgrep failure' in result.stderr, 'include the process-query error'
    assert (app / 'Contents' / 'Resources' / 'new').exists(), 'query errors must preserve the installed app'
    assert not query_stage.exists() and not any(query_backup.iterdir()), 'abort before the directory swap'

    # Relative arguments must become absolute before process matching and swapping.
    relative_stage = root / '.relative.app'
    relative_backup = Path(temporary) / 'relative-backup'
    relative_backup.mkdir()
    make_app(relative_stage, 'com.example.week', '3', 'relative')
    pgrep_log = Path(temporary) / 'pgrep.log'
    result = run(Path('Applications/Itsycal.app'), Path('Applications/.relative.app'),
                 Path('relative-backup'), cwd=Path(temporary), pgrep_log=pgrep_log)
    assert result.returncode == 0, result.stderr
    assert (app / 'Contents' / 'Resources' / 'relative').exists()
    assert (relative_backup / 'Itsycal.app' / 'Contents' / 'Resources' / 'new').exists()
    expected_patterns = [
        '^' + re.escape(str(app / 'Contents' / 'MacOS' / 'Itsycal')) + '( |$)',
        '^' + re.escape(str(app / 'Contents' / 'PlugIns') + '/'),
    ]
    queries = [json.loads(line) for line in pgrep_log.read_text().splitlines()]
    assert queries == [['-U', str(os.getuid()), '-f', pattern] for pattern in expected_patterns], queries
    assert f'Installed {app}' in result.stdout, 'the installed path is absolute'

    # Execute only shell initialization, before any build or real installation.
    shell = installer.with_suffix('.sh')
    initialization = shell.read_text().split('\nderived=', 1)[0]
    env = dict(os.environ, INSTALL_APP_PATH='Applications/../Applications/Itsycal.app')
    result = subprocess.run(['bash', '-c', initialization + '\nprintf "%s\\n" "$app"', str(shell)],
                            cwd=temporary, env=env, text=True, capture_output=True, check=True)
    assert result.stdout.strip() == str(app), 'resolve INSTALL_APP_PATH relative to the caller before changing directory'

    check_login_items(Path(temporary))

print('install-week check passed: swap, same-build rejection, rollback, first install, pgrep failures, absolute paths, synthetic login items')
