// Keeps what Blood prints when it has to stop, so a sudden end can be explained afterwards.
// Those lines name places in the code. They never hold what the person said or what was on the screen.
#import "shared.h"
#include <unistd.h>

static NSString *const RUNNING = @"running";

static NSString *file(NSString *name) {
    NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Rakta"];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return [folder stringByAppendingPathComponent:name];
}

void rk_log_clean_end(void) { [NSUserDefaults.standardUserDefaults removeObjectForKey:RUNNING]; }

uint64_t rk_log_start(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL ended_badly = [d boolForKey:RUNNING];
    [d setBool:YES forKey:RUNNING];
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) { rk_log_clean_end(); }];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceWillPowerOffNotification object:nil queue:nil
                                                            usingBlock:^(NSNotification *n) { rk_log_clean_end(); }];
    NSString *log = file(@"last run.log"), *kept = file(@"last crash.log");
    if (ended_badly) {
        [NSFileManager.defaultManager removeItemAtPath:kept error:nil];
        [NSFileManager.defaultManager moveItemAtPath:log toPath:kept error:nil];
    }
    // Someone who starts Rakta in a terminal wants to read it there.
    if (!isatty(STDERR_FILENO)) freopen(log.fileSystemRepresentation, "w", stderr);
    setvbuf(stderr, NULL, _IONBF, 0);
    return ended_badly;
}
