// Run with scripts/test-smc-helper.sh. Never links IOKit or launches pmset.
// Only the I/O boundaries are replaced.
// The helper's actual CLI, lease, retry, read-back and exit paths are exercised.
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <assert.h>
#include <signal.h>
#include <poll.h>
#include <spawn.h>
#include <sys/wait.h>
#include <stdio.h>
#include <unistd.h>
#include <string.h>

static int smc(void *request, void *response);
static CFTypeRef property(CFStringRef key);
static int pmset(char *const argv[]);
static int tick(void);
static const char *report;
static int overrideOK = 1;
#define IOServiceGetMatchingService(...) 1
#define IOServiceOpen(...) 0
#define IOServiceClose(...) ((void)0)
#define IOObjectRelease(...) ((void)0)
#define IOConnectCallStructMethod(c, i, req, n, res, size) smc(req, res)
#define IOConnectCallScalarMethod(c, i, val, ...) ((void)*(val), overrideOK ? 0 : -1)
#define IORegistryEntryCreateCFProperty(r, key, ...) property(key)
#define posix_spawn(pid, path, a, b, arguments, env) pmset(arguments)
#define waitpid(pid, status, opts) (*(status) = 0, 1)
#define setuid(uid) 0
#define getppid() 4321
#define poll(...) tick()
#define puts(line) (report = (line))
#define sleep(s) handleStopSignal(SIGTERM)
#define usleep(s) ((void)0)
#define main helper_main
#include "../AwakeSMCHelper/main.c"
#undef main

// Simulate two fans and optional failure restoring the first.
static int mode[2], target[2], releaseCount, failFan, failRelease;
static int smc(void *request, void *response) {
    SMCParam *req = request, *res = response;
    uint32_t key = req->key;
    int fan = (key >> 16 & 0xff) - '0';
    int suffix = key & 0xffff;
    bool rpm = suffix == ('M' << 8 | 'x') || suffix == ('T' << 8 | 'g');
    if (req->command == 9) {
        res->dataSize = rpm ? 4 : 1;
        res->dataType = fourCC("flt ");
    } else if (key == fourCC("FNum")) {
        res->bytes[0] = 2;
    } else if (key == fourCC("Ftst")) {
        assert(req->command == 6 && req->bytes[0] == 0);
        releaseCount++;
        return failRelease;
    } else {
        assert(fan >= 0 && fan < 2);
        if (rpm) {
            float value = 6000;
            if (req->command == 5) memcpy(res->bytes, &value, sizeof value);
            else {
                memcpy(&value, req->bytes, sizeof value);
                target[fan] = (int)value;
            }
        } else if (req->command == 5) {
            res->bytes[0] = mode[fan];
        } else if (fan == 0 && req->bytes[0] == 0 && failFan) {
            // Failure 2 acknowledges the command but leaves the mode manual.
            return failFan == 1;
        } else mode[fan] = req->bytes[0];
    }
    return 0;
}

static void checkFans(int failure, int releaseError, char *command) {
    char *args[] = {"test", command, "watch-parent", NULL};
    failFan = failure;
    failRelease = releaseError;
    mode[0] = mode[1] = 1;
    target[0] = target[1] = 4800;
    releaseCount = shouldStop = 0;
    abortOnStop = true;
    int result = helper_main(3, args);
    assert((result != 0) == (failure || releaseError));
    assert(mode[0] == !!failure);
    assert(target[0] == (failure ? (!strcmp(command, "auto") ? 4800 : 6000) : 0));
    assert(mode[1] == 0 && target[1] == 0 && releaseCount > 0);
}

enum Scenario {
    Lost, NoLidReading, NoFlagReading, Opened, External, RetryFailed,
    WrongValue, OverrideLost, StaleMarker, RestoreFailed, ScenarioCount
};
static enum Scenario scenario;
static int disabled, enables, restores, step;
static CFTypeRef property(CFStringRef key) {
    bool lid = CFEqual(key, CFSTR("AppleClamshellState"));
    if (step && ((lid && scenario == NoLidReading) || (!lid && scenario == NoFlagReading))) return NULL;
    bool opened = step && (scenario == Opened || scenario == RestoreFailed);
    bool flag = lid ? !opened : disabled;
    return CFRetain(flag ? kCFBooleanTrue : kCFBooleanFalse);
}
static int pmset(char *const argv[]) {
    assert(!strcmp(argv[1], "disablesleep"));
    if (argv[2][0] == '1') {
        enables++;
        if (scenario == RetryFailed && step) return 1;
        if (scenario != WrongValue) disabled = 1;
    } else {
        restores++;
        if ((scenario == StaleMarker && !step) || (scenario == RestoreFailed && step == 1)) return 1;
        disabled = 0;
    }
    return 0;
}
static int tick(void) {
    if (!step++) {
        if (scenario == Lost || scenario == RetryFailed) disabled = 0;
        if (scenario == OverrideLost) overrideOK = 0;
        return 0;
    }
    assert(step == 2);
    overrideOK = 1;
    if (scenario == Opened) {
        assert(!strcmp(report, "open") && !disabled && restores == 1);
    } else if (scenario == RestoreFailed) {
        assert(!strcmp(report, "restore-failed") && disabled && readSleepMarker() > 0);
    } else if (scenario == StaleMarker) {
        assert(!strcmp(report, "protected") && disabled && enables == 1 && restores == 1);
    } else if (scenario == Lost || scenario == External) {
        assert(!strcmp(report, "protected") && disabled);
        assert(enables == (scenario == External ? 0 : 2));
    } else {
        assert(!strcmp(report, "unprotected"));
        if (scenario == NoLidReading || scenario == NoFlagReading) assert(disabled && restores == 0);
    }
    return 1;
}

int main(void) {
    char marker[] = "/tmp/awake-control-tests.XXXXXX";
    assert(mkdtemp(marker));
    assert(chdir(marker) == 0);
    sleepMarkerPath = "test-marker";
    for (int failure = 0; failure < 3; ++failure) {
        checkFans(failure, 0, "100");
        checkFans(failure, 0, "auto");
    }
    checkFans(0, 1, "100");
    for (scenario = Lost; scenario < ScenarioCount; ++scenario) {
        shouldStop = enables = restores = step = 0;
        disabled = scenario == External;
        if (scenario == StaleMarker) assert(writeSleepMarker());
        report = NULL;
        assert(holdClamshellOverride() == 0);
        assert(disabled == (scenario == External));
        assert(!readSleepMarker());
    }
    assert(chdir("/") == 0);
    assert(rmdir(marker) == 0);
    return 0;
}
