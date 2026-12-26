#import "transport.h"

#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <mach/mach_time.h>
#import <objc/message.h>
#import <stdio.h>
#import <sys/sysctl.h>
#import <unistd.h>

static NSString *const KRWTransportErrorDomain = @"com.0xjohnny.krw.transport";
static const NSUInteger KRWLoadRetryLimit = 5;
static const NSUInteger KRWPendingUnloadHighWater = 4;
static const useconds_t KRWLoadRetryDelayUS = 400 * 1000;
static const int64_t KRWUnloadDelayNS = 1500 * NSEC_PER_MSEC;
static const NSTimeInterval KRWLoadAdmissionTimeout = 30.0;
static const NSTimeInterval KRWCloneLoadTimeout = 60.0;
static BOOL gKRWLoadJournalBuffered = NO;
// The socket bootstrap keeps load records in order and syncs them after each
// completed kernel read. Both fields are protected by KRWLoadJournalLock().
static BOOL gKRWLoadJournalBatched = NO;
static NSMutableData *gKRWLoadJournalBatch;
/*
 * This is the tiny compiler-service envelope used by the proven H14 clone
 * transport.  The only architecture-bearing payload is the single "h14g"
 * token; KRWH12CloneMLIR retargets it to "h12g" before giving the package to
 * ANECompilerService.  The compiler output is not used.  Compilation exists
 * only to make the service copy the sibling carrier into aned's trusted clone
 * directory, from which the carrier is loaded without a client sandbox token.
 */
static NSString *const KRWCloneMLIRBase64 =
    @"TUzvUg1NTElSMjIuMC4wZ2l0AAEfBQMHBwMHHQUJAQkLDxMXA7OVEwOVDw8PDwsLCwsLjwuPCw/zCwsPCwsPCw8LCwsLCwsL"
    @"GwsLEwsLCwsLCwsLCwsTCwsLDwsLHwsPCwcTCxsLEzMLMwsLDzMLCwsLFwsDEw8jCw8HEw8PGwLGBREFABEBBR2PkREBAQUN"
    @"DQkFDwURBRMlC0EBAAAAAAAAAEAAAAAAAAAAAQAAAAAAAAABAAAAAAAAAAUVJQtBABAAAAAAAABAAAAAAAAAAEAAAAAAAAAA"
    @"AgAAAAAAAAAFFxEFAQM7HwEhIyUZJykrLS8BMQEzNTc5Oz0/GUFDRQdHAUkbSwFNAU8bUQFTAVUDV1lbA10HX2FjB2VnaWtt"
    @"AQUZBRsRAR0FHQUfEQ0BBSERAQ0FIwUlBScFKQUrAQEFLREB6PE5BgUvBTERB4ICBTMFNQU3BTkFOwU9BT8FQQVDBUURASID"
    @"BUcFSQVLEQEJBU0FTxEBEIDABkAFUREPAQVTHwMDc3UFVQMFd3mDhQVXAQV7fwMLCQsNAw99ERMVFwVZAwsJCw0DD4ERExUX"
    @"BVsFXQEDhwMLCQsNAw+JERMVFwVfDREFYQVjF5OqAwEFZQEKBBsJBQICBQUJAQkBBgQJGwMRBwEKAgECBAUFAwMDAwRVBQFR"
    @"bx0BBwRDAwEFA1EFcQMHBC0DBwsFBwUHBQAFBgUDAwUBAwcEBQMFBgMBBQEAKhVn8gMFKTcPNTUNER8vGTspMS1PVys3MzVL"
    @"Qz0fLy8pHQoCJS81QTMZNT8LEQ0LFxkPCQsPEQltcHMAYnVpbHRpbgBtb2R1bGUAZnVuYwBhZGQAcmV0dXJuAGVsZW1lbnRU"
    @"eXBlAGludGVybGVhdmUAbmFtZQBzaGFwZQBzdHJpZGVzAGgxNGcAbXBzLmFkZFVuaXF1ZUlkVG9NTElSTG9jYXRpb25zAG1w"
    @"cy5hbGxvd2VkQ29tcHV0ZURldmljZXMAbXBzLmFuZUFyY2gAbXBzLmFuZUJvbmRlZENvbXBpbGVNb2RlAG1wcy5hbmVDb21w"
    @"aWxlclNwYXRpYWxTcGxpdHRpbmcAbXBzLmFuZUVuYWJsZUZXVG9GV1NpZ25hbABtcHMuYW5lRW5hYmxlTGF0ZUxhdGNoAG1w"
    @"cy5hbmVSZWdpb25zU0hBADdERjY4ODIyMjk5Q0NFRTRBNDgxOUMyNDc0Njc3OEFBMUZENDA2MENBMUNBQkEwNkQ1M0I0MzAw"
    @"NzQyMjNCQTJfRTNCMEM0NDI5OEZDMUMxNDlBRkJGNEM4OTk2RkI5MjQyN0FFNDFFNDY0OUI5MzRDQTQ5NTk5MUI3ODUyQjg1"
    @"NQBtcHMuY2FsbGFibGVzAG1wcy5jb21waWxlck9wdGlvbnMAbXBzLmRldmljZUFyY2hpdGVjdHVyZQBtcHMuZGV2aWNlR1BV"
    @"Q29yZUNvdW50AG1wcy5kZXZpY2VUeXBlAG1wcy5lbmFibGVBTkVDSFdSYW5rUHJvbW90aW9uAG1wcy5lbmFibGVBTkVDVmFs"
    @"aWRhdGlvbldvcmtmbG93AG1wcy5lbmFibGVDb21waWxlUmVzb3VyY2VzRm9yUGFja2FnZQBtcHMuZW5hYmxlTUxJUkRpYWdu"
    @"b3N0aWNzAG1wcy5lbmFibGVQYXJhbGxlbEVuY29kZQBtcHMuZW5hYmxlU2hhcGVFcXVpdmFsZW5jZQBtcHMuaW5jbHVkZURl"
    @"YnVnSW5mbwBtcHMubWF4aW11bU51bWJlck9mUGFyYWxsZWxFbmNvZGluZ1JlZ2lvbnMAbXBzLm1pbmltdW1OdW1iZXJPZk9w"
    @"c0luUGFyYWxsZWxSZWdpb24AbXBzLm9wdGltaXphdGlvbkxldmVsAG1wcy5vcHRpbWl6YXRpb25Qcm9maWxlAG1wcy5wcmVm"
    @"ZXJyZWREZXZpY2UAbXBzLnJlZHVjZWRQcmVjaXNpb25GYXN0TWF0aABtcHMuc2RrSW5mbwBtcHMuc2hhcGVGdW5jdGlvbkNv"
    @"dW50AG1wcy51c2VBTkVMTElSAGlvX2luZm8AaW5wdXQAbWFpbl9BTkVfcmVnaW9uXzBfMF9fYXJnMABtYWluX0FORV9yZWdp"
    @"b25fMF8wX19hcmcxAG91dHB1dABtYWluX0FORV9yZWdpb25fMF8wX19vdXQ6MABtYWluX0FORV9yZWdpb25fMF8wAHoAKG1w"
    @"c0ZpbGVMb2MpOiAvQXBwbGVJbnRlcm5hbC9MaWJyYXJ5L0J1aWxkUm9vdHMvNH5DYXg0dWdDckhmMWtCODVGS2hvMXRZbDhh"
    @"UURiVmJHZ2pudmNUMmcvTGlicmFyeS9DYWNoZXMvY29tLmFwcGxlLnhicy9UZW1wb3JhcnlEaXJlY3RvcnkuSDZKN2cwL1Nv"
    @"dXJjZXMvTWV0YWxQZXJmb3JtYW5jZVNoYWRlcnNHcmFwaC9tcHNncmFwaC9NZXRhbFBlcmZvcm1hbmNlU2hhZGVyc0dyYXBo"
    @"L0NvcmUvRmlsZXMvTVBTR3JhcGhVdGlsaXRpZXMubW0ACBUFBQEBCwGLAY0B";

static BOOL KRWNeedsLegacyMPSDialectVersion(void);

static NSData *KRWH12CloneMLIR(void) {
    static NSData *mlir;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSData *decoded = [[NSData alloc]
            initWithBase64EncodedString:KRWCloneMLIRBase64 options:0];
        NSMutableData *retargeted = [decoded mutableCopy];
        NSData *oldArchitecture = [@"h14g"
            dataUsingEncoding:NSASCIIStringEncoding];
        NSRange range = [retargeted rangeOfData:oldArchitecture options:0
                                          range:NSMakeRange(0,
                                              retargeted.length)];
        if (decoded.length == 1917 && range.location != NSNotFound) {
            const char replacement[] = "h12g";
            [retargeted replaceBytesInRange:range
                                  withBytes:replacement
                                     length:sizeof(replacement) - 1];
            if (KRWNeedsLegacyMPSDialectVersion() &&
                retargeted.length > 0x1b) {
                uint8_t *bytes = retargeted.mutableBytes;
                if (bytes[0x1b] == 0x1d) {
                    // MPS dialect 1.3.14 (patch varint 0x1d) -> 1.3.13
                    // (0x1b). The 24A446 compiler rejects newer versions.
                    bytes[0x1b] = 0x1b;
                }
            }
            mlir = [retargeted copy];
        }
    });
    return mlir;
}

static NSString *KRWSysctlString(const char *name) {
    size_t size = 0;
    if (sysctlbyname(name, NULL, &size, NULL, 0) != 0 || size == 0) {
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (sysctlbyname(name, data.mutableBytes, &size, NULL, 0) != 0) {
        return nil;
    }
    const char *bytes = data.bytes;
    if (!bytes || bytes[0] == '\0') return nil;
    return [NSString stringWithUTF8String:bytes];
}

static BOOL KRWNeedsH12CloneTransport(void) {
    NSString *machine = KRWSysctlString("hw.machine");
    NSString *build = KRWSysctlString("kern.osversion");
    // A13 H12 targets need the compiler-clone route: the direct precompiled
    // loader rejects their carrier at program create.
    return ([machine isEqualToString:@"iPhone12,1"] &&
            [build isEqualToString:@"24B156"]) ||
        ([machine isEqualToString:@"iPhone12,3"] &&
         [build isEqualToString:@"24B156"]) ||
        ([machine isEqualToString:@"iPhone12,8"] &&
         ([build isEqualToString:@"24A446"] ||
          [build isEqualToString:@"24B156"]));
}

static BOOL KRWNeedsLegacyMPSDialectVersion(void) {
    // 24A446's ANE compiler ships the MPS dialect at 1.3.13; the pinned
    // envelope was emitted against 1.3.14 and is rejected as too new.
    return [KRWSysctlString("hw.machine") isEqualToString:@"iPhone12,8"] &&
        [KRWSysctlString("kern.osversion") isEqualToString:@"24A446"];
}

static NSLock *KRWLoadJournalLock(void) {
    static NSLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSLock new];
        lock.name = @"com.0xjohnny.krw.load-journal";
    });
    return lock;
}

static NSURL *KRWLoadJournalURL(void) {
    NSURL *documents = [[[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask]
        firstObject];
    return [documents URLByAppendingPathComponent:@"krw-load-journal.txt"];
}

static void KRWFullSync(int fd) {
    if (fd < 0) return;
    fsync(fd);
    fcntl(fd, F_FULLFSYNC, 0);
}

static void KRWSyncJournalDirectory(NSURL *url) {
    int fd = open(url.URLByDeletingLastPathComponent.fileSystemRepresentation,
                  O_RDONLY);
    if (fd >= 0) {
        KRWFullSync(fd);
        close(fd);
    }
}

static void KRWResetLoadJournal(void) {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    NSURL *url = KRWLoadJournalURL();
    int fd = open(url.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd >= 0) {
        KRWFullSync(fd);
        close(fd);
        KRWSyncJournalDirectory(url);
    }
    [lock unlock];
}

static BOOL KRWWriteLoadJournalDataLocked(NSData *data, BOOL durable) {
    if (!data.length) return YES;
    NSURL *url = KRWLoadJournalURL();
    int fd = open(url.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return NO;
    const uint8_t *cursor = data.bytes;
    size_t remaining = data.length;
    while (remaining != 0) {
        ssize_t written = write(fd, cursor, remaining);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) break;
        cursor += written;
        remaining -= (size_t)written;
    }
    if (remaining == 0 && durable) KRWFullSync(fd);
    close(fd);
    if (remaining == 0 && durable) KRWSyncJournalDirectory(url);
    return remaining == 0;
}

static void KRWAppendLoadJournal(NSString *line) {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    NSString *record = [NSString stringWithFormat:@"%.6f %@\n",
        NSDate.date.timeIntervalSince1970, line ?: @""];
    NSData *data = [record dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) {
        [lock unlock];
        return;
    }
    if (gKRWLoadJournalBatched) {
        [gKRWLoadJournalBatch appendData:data];
    } else {
        KRWWriteLoadJournalDataLocked(data, !gKRWLoadJournalBuffered);
    }
    [lock unlock];
}


@interface KRWModelUnloadTicket : NSObject
@property(nonatomic, strong) id model;
@property(nonatomic, strong) NSDictionary *options;
@property(nonatomic, strong) NSData *data;
@property(nonatomic, strong) NSURL *url;
@property(nonatomic) NSUInteger sequence;
@property(nonatomic, copy) NSString *tag;
@property(nonatomic) BOOL claimed;
@end

@implementation KRWModelUnloadTicket
@end

@interface KRWModelLoadResult ()
@property(nonatomic, strong, nullable) KRWModelUnloadTicket *unloadTicket;
@end

@implementation KRWModelLoadResult
@end

static NSString *KRWErrorChain(NSError *error) {
    if (!error) return @"none";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];
    NSError *cursor = error;
    while (cursor &&
           ![seen containsObject:[NSValue valueWithNonretainedObject:cursor]]) {
        [seen addObject:[NSValue valueWithNonretainedObject:cursor]];
        [parts addObject:[NSString stringWithFormat:@"%@:%ld %@",
            cursor.domain, (long)cursor.code,
            cursor.localizedDescription ?: @"no-description"]];
        id next = cursor.userInfo[NSUnderlyingErrorKey];
        cursor = [next isKindOfClass:NSError.class] ? next : nil;
    }
    return [parts componentsJoinedByString:@" -> "];
}

static BOOL KRWIsTransientResourceError(NSError *error) {
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];
    NSError *cursor = error;
    while (cursor &&
           ![seen containsObject:[NSValue valueWithNonretainedObject:cursor]]) {
        [seen addObject:[NSValue valueWithNonretainedObject:cursor]];
        if ([cursor.domain isEqualToString:@"com.apple.appleneuralengine"] &&
            (cursor.code == 54 || cursor.code == 6)) {
            // 54 is the pinned transient resource error. 6 is the
            // createProgramInstance refusal observed on 24B156 when the
            // larger H12 read carrier arrives while zero-carrier programs
            // are still inside their post-load unload window.
            return YES;
        }
        id next = cursor.userInfo[NSUnderlyingErrorKey];
        cursor = [next isKindOfClass:NSError.class] ? next : nil;
    }
    return NO;
}

static BOOL KRWIsReadPostStoreReject(NSError *error) {
    // This exact ANE response follows a completed malformed read store on
    // 24B156. The caller still checks the copied value and relay change,
    // then restores the relay before accepting the kernel read.
    return [error.domain isEqualToString:@"com.apple.appleneuralengine"] &&
        error.code == 6 &&
        [error.userInfo[@"_ANEErrorUnderlyingStatus"] isKindOfClass:NSNumber.class] &&
        [error.userInfo[@"_ANEErrorUnderlyingStatus"] unsignedIntValue] == 2 &&
        [error.userInfo[@"_ANEErrorLoadStage"] isKindOfClass:NSNumber.class] &&
        [error.userInfo[@"_ANEErrorLoadStage"] unsignedIntValue] == 4;
}

static void KRWRemoveHeldObject(NSMutableArray *objects, id object) {
    NSUInteger index = [objects indexOfObjectIdenticalTo:object];
    if (index != NSNotFound) [objects removeObjectAtIndex:index];
}

static NSError *KRWTransportError(NSInteger code, NSString *description) {
    return [NSError errorWithDomain:KRWTransportErrorDomain code:code
        userInfo:@{NSLocalizedDescriptionKey: description ?: @"ANE transport error"}];
}

static id KRWSafeValue(id object, NSString *key) {
    if (!object || key.length == 0) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL KRWHydrateClonedModel(
    id model, NSDictionary *attributes, uint64_t programHandle,
    uint64_t intermediateHandle, char queueDepth, uint32_t numInputs,
    uint32_t numOutputs, NSString *cacheIdentifier) {
    Class controllerClass = NSClassFromString(@"_ANEDeviceController");
    Class programClass = NSClassFromString(@"_ANEProgramForEvaluation");
    Class mapperClass = NSClassFromString(@"_ANEProgramIOSurfacesMapper");
    SEL updateSelector = NSSelectorFromString(
        @"updateModelAttributes:state:programHandle:intermediateBufferHandle:queueDepth:numInputs:numOutputs:");
    SEL controllerSelector =
        NSSelectorFromString(@"controllerWithProgramHandle:");
    SEL programSelector = NSSelectorFromString(
        @"programWithController:intermediateBufferHandle:queueDepth:");
    SEL mapperSelector = NSSelectorFromString(@"mapperWithController:");
    SEL setProgramSelector = NSSelectorFromString(@"setProgram:");
    SEL setMapperSelector = NSSelectorFromString(@"setMapper:");
    SEL setCacheSelector =
        NSSelectorFromString(@"setCacheURLIdentifier:");
    if (!controllerClass || !programClass || !mapperClass ||
        ![model respondsToSelector:updateSelector] ||
        ![model respondsToSelector:setProgramSelector] ||
        ![model respondsToSelector:setMapperSelector]) {
        return NO;
    }

    void (*update)(id, SEL, id, uint64_t, uint64_t, uint64_t, char,
                   uint32_t, uint32_t) =
        (void (*)(id, SEL, id, uint64_t, uint64_t, uint64_t, char,
                  uint32_t, uint32_t))objc_msgSend;
    update(model, updateSelector, attributes ?: @{}, 3, programHandle,
           intermediateHandle, queueDepth, numInputs, numOutputs);
    if ([model respondsToSelector:setCacheSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            model, setCacheSelector, cacheIdentifier);
    }

    id controller = ((id (*)(id, SEL, uint64_t))objc_msgSend)(
        controllerClass, controllerSelector, programHandle);
    id program = ((id (*)(id, SEL, id, uint64_t, char))objc_msgSend)(
        programClass, programSelector, controller, intermediateHandle,
        queueDepth);
    id mapper = ((id (*)(id, SEL, id))objc_msgSend)(
        mapperClass, mapperSelector, controller);
    if (!controller || !program || !mapper) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(
        model, setProgramSelector, program);
    ((void (*)(id, SEL, id))objc_msgSend)(
        model, setMapperSelector, mapper);
    return YES;
}

static BOOL KRWDirectLoadClonedModel(
    id connection, id model, NSDictionary *options, unsigned int qos,
    NSError **resultError, NSException **resultException,
    uint64_t *resultHandle, uint32_t *resultNumInputs,
    uint32_t *resultNumOutputs) {
    SEL selector = NSSelectorFromString(
        @"loadModel:sandboxExtension:options:qos:withReply:");
    if (!connection || ![connection respondsToSelector:selector]) {
        if (resultError) {
            *resultError = KRWTransportError(
                21, @"aned clone connection lacks direct-load selector");
        }
        return NO;
    }

    __block BOOL success = NO;
    __block BOOL hydrated = NO;
    __block NSError *replyError = nil;
    __block uint64_t programHandle = 0;
    __block uint32_t numInputs = 0;
    __block uint32_t numOutputs = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    void (^reply)(BOOL, NSDictionary *, uint64_t, uint64_t, char,
                  unsigned int, unsigned int, NSString *, NSError *) =
        ^(BOOL ok, NSDictionary *attributes, uint64_t handle,
          uint64_t intermediateHandle, char queueDepth,
          unsigned int inputs, unsigned int outputs,
          NSString *cacheIdentifier, NSError *error) {
            success = ok;
            replyError = error;
            programHandle = handle;
            numInputs = inputs;
            numOutputs = outputs;
            if (ok) {
                hydrated = KRWHydrateClonedModel(
                    model, attributes, handle, intermediateHandle,
                    queueDepth, inputs, outputs, cacheIdentifier);
            }
            KRWAppendLoadJournal([NSString stringWithFormat:
                @"CLONE_REPLY ok=%d hydrated=%d handle=%llu inputs=%u outputs=%u error=%@",
                ok, hydrated, handle, inputs, outputs,
                KRWErrorChain(error)]);
            dispatch_semaphore_signal(done);
        };

    NSException *caught = nil;
    @try {
        ((void (*)(id, SEL, id, id, NSDictionary *, unsigned int, id))
            objc_msgSend)(connection, selector, model, nil, options, qos,
                          reply);
    } @catch (NSException *exception) {
        caught = exception;
    }
    long waitResult = caught ? 0 : dispatch_semaphore_wait(
        done, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(KRWCloneLoadTimeout * NSEC_PER_SEC)));
    if (caught) {
        if (resultException) *resultException = caught;
        return NO;
    }
    if (waitResult != 0) {
        replyError = KRWTransportError(22,
            @"timed out waiting for direct clone load reply");
        success = NO;
    } else if (success && !hydrated) {
        replyError = KRWTransportError(23,
            @"cloned ANE model loaded but runtime hydration failed");
        success = NO;
    }
    if (resultError) *resultError = replyError;
    if (resultHandle) *resultHandle = programHandle;
    if (resultNumInputs) *resultNumInputs = numInputs;
    if (resultNumOutputs) *resultNumOutputs = numOutputs;
    return success;
}

@interface KRWTransport () {
    void *_framework;
    id _client;
    Class _modelClass;
    SEL _modelSelector;
    SEL _loadSelector;
    SEL _unloadSelector;
    SEL _handleSelector;
    SEL _inputsSelector;
    SEL _outputsSelector;
    NSMutableArray *_heldObjects;
    dispatch_queue_t _cleanupQueue;
    NSLock *_loadAdmissionLock;
    NSCondition *_unloadCondition;
    NSUInteger _pendingUnloads;
    NSUInteger _unloadFailureCount;
    NSString *_lastUnloadFailure;
    NSURL *_modelDirectory;
    unsigned int _qos;
    NSUInteger _sequence;
    BOOL _useH12CloneTransport;
    BOOL _stopReadRetriesAfterObservedStore;
    BOOL _started;
}
@end

@implementation KRWTransport

- (unsigned int)qos {
    return _qos;
}

- (void)beginBufferedJournal {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    gKRWLoadJournalBuffered = YES;
    [lock unlock];
}

- (void)endBufferedJournal {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    BOOL wasBuffered = gKRWLoadJournalBuffered;
    gKRWLoadJournalBuffered = NO;
    if (wasBuffered) {
        NSURL *url = KRWLoadJournalURL();
        int fd = open(url.fileSystemRepresentation, O_WRONLY | O_APPEND);
        if (fd >= 0) {
            KRWFullSync(fd);
            close(fd);
        }
        KRWSyncJournalDirectory(url);
    }
    [lock unlock];
}

- (void)beginBatchedJournal {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    if (!gKRWLoadJournalBatched) {
        gKRWLoadJournalBatch = [NSMutableData data];
        gKRWLoadJournalBatched = gKRWLoadJournalBatch != nil;
    }
    [lock unlock];
}

- (void)checkpointBatchedJournal {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    if (gKRWLoadJournalBatched && gKRWLoadJournalBatch.length &&
        KRWWriteLoadJournalDataLocked(gKRWLoadJournalBatch, YES)) {
        [gKRWLoadJournalBatch setLength:0];
    }
    [lock unlock];
}

- (void)endBatchedJournal {
    NSLock *lock = KRWLoadJournalLock();
    [lock lock];
    if (gKRWLoadJournalBatched) {
        if (gKRWLoadJournalBatch.length) {
            KRWWriteLoadJournalDataLocked(gKRWLoadJournalBatch, YES);
        }
        gKRWLoadJournalBatch = nil;
        gKRWLoadJournalBatched = NO;
    }
    [lock unlock];
}

- (void)setStopReadRetriesAfterObservedStore:(BOOL)enabled {
    @synchronized (self) {
        _stopReadRetriesAfterObservedStore = enabled;
    }
}

- (BOOL)startWithError:(NSError **)error {
    @synchronized (self) {
        if (_started) return YES;

        if (!_framework) {
            _framework = dlopen(
                "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine",
                RTLD_NOW | RTLD_LOCAL);
        }
        Class clientClass = NSClassFromString(@"_ANEClient");
        Class qosClass = NSClassFromString(@"_ANEQoSMapper");
        _modelClass = NSClassFromString(@"_ANEModel");
        if (!_framework || !clientClass || !qosClass || !_modelClass) {
            if (error) *error = KRWTransportError(1, @"private ANE framework/classes unavailable");
            return NO;
        }

        SEL qosSelector = NSSelectorFromString(@"aneDefaultTaskQoS");
        SEL sharedSelector = NSSelectorFromString(@"sharedConnection");
        _modelSelector = NSSelectorFromString(@"modelAtURL:key:");
        _loadSelector = NSSelectorFromString(@"loadModel:options:qos:error:");
        _unloadSelector =
            NSSelectorFromString(@"unloadModel:options:qos:error:");
        _handleSelector = NSSelectorFromString(@"programHandle");
        _inputsSelector = NSSelectorFromString(@"numInputs");
        _outputsSelector = NSSelectorFromString(@"numOutputs");
        if (![(id)qosClass respondsToSelector:qosSelector] ||
            ![(id)clientClass respondsToSelector:sharedSelector] ||
            ![(id)_modelClass respondsToSelector:_modelSelector]) {
            if (error) *error = KRWTransportError(2, @"private ANE selectors unavailable");
            return NO;
        }

        _qos = ((unsigned int (*)(id, SEL))objc_msgSend)((id)qosClass,
                                                         qosSelector);
        _client = ((id (*)(id, SEL))objc_msgSend)((id)clientClass,
                                                  sharedSelector);
        if (!_client || _qos != 0x15U ||
            ![_client respondsToSelector:_loadSelector] ||
            ![_client respondsToSelector:_unloadSelector]) {
            if (error) *error = KRWTransportError(3,
                [NSString stringWithFormat:@"ANE client/qos mismatch (%u)", _qos]);
            return NO;
        }

        _useH12CloneTransport = KRWNeedsH12CloneTransport();
        if (_useH12CloneTransport) {
            SEL modelWithConstants =
                NSSelectorFromString(@"modelAtURL:key:mpsConstants:");
            SEL compileSelector =
                NSSelectorFromString(@"compileModel:options:qos:error:");
            SEL connectionSelector = NSSelectorFromString(
                @"connectionForLoadingModel:options:");
            if (![(id)_modelClass respondsToSelector:modelWithConstants] ||
                ![_client respondsToSelector:compileSelector] ||
                ![_client respondsToSelector:connectionSelector] ||
                !KRWH12CloneMLIR()) {
                if (error) *error = KRWTransportError(
                    20, @"H12 compiler-clone transport unavailable");
                return NO;
            }
        }

        NSURL *support = [[[NSFileManager defaultManager]
            URLsForDirectory:NSApplicationSupportDirectory
                   inDomains:NSUserDomainMask] firstObject];
        _modelDirectory = [support URLByAppendingPathComponent:@"krw-models"
                                                   isDirectory:YES];
        NSError *directoryError = nil;
        if (![[NSFileManager defaultManager]
                createDirectoryAtURL:_modelDirectory
          withIntermediateDirectories:YES attributes:nil
                               error:&directoryError]) {
            if (error) *error = directoryError;
            return NO;
        }
        _heldObjects = [NSMutableArray array];
        [_heldObjects addObject:_client];
        _cleanupQueue = dispatch_queue_create(
            "com.0xjohnny.krw.ane-cleanup", DISPATCH_QUEUE_SERIAL);
        _loadAdmissionLock = [NSLock new];
        _loadAdmissionLock.name = @"com.0xjohnny.krw.ane-load-admission";
        _unloadCondition = [NSCondition new];
        _unloadCondition.name = @"com.0xjohnny.krw.ane-unloads";
        _pendingUnloads = 0;
        _unloadFailureCount = 0;
        _lastUnloadFailure = nil;
        KRWResetLoadJournal();
        KRWAppendLoadJournal([NSString stringWithFormat:
            @"TRANSPORT_START qos=%u mode=%@", _qos,
            _useH12CloneTransport ? @"h12-compiler-clone" : @"direct"]);
        _started = YES;
        return YES;
    }
}

- (void)performUnloadTicket:(KRWModelUnloadTicket *)ticket
                     reason:(NSString *)reason {
    @synchronized (ticket) {
        if (ticket.claimed) return;
        ticket.claimed = YES;
    }

    NSCondition *condition = _unloadCondition;
    @autoreleasepool {
        NSError *unloadError = nil;
        BOOL unloaded = NO;
        uint64_t handleAfter = UINT64_MAX;
        NSString *failure = nil;
        NSString *journalLine = nil;
        @try {
            @synchronized (self) {
                unloaded = ((BOOL (*)(id, SEL, id, id, unsigned int,
                                      NSError **))objc_msgSend)(
                    _client, _unloadSelector, ticket.model, ticket.options,
                    _qos, &unloadError);
                handleAfter = ((uint64_t (*)(id, SEL))objc_msgSend)(
                    ticket.model, _handleSelector);
                journalLine = [NSString stringWithFormat:
                    @"UNLOAD seq=%lu tag=%@ reason=%@ success=%d handle_after=%llu error=%@",
                    (unsigned long)ticket.sequence, ticket.tag, reason,
                    unloaded, handleAfter, KRWErrorChain(unloadError)];
                if (handleAfter == 0) {
                    KRWRemoveHeldObject(_heldObjects, ticket.url);
                    KRWRemoveHeldObject(_heldObjects, ticket.model);
                    KRWRemoveHeldObject(_heldObjects, ticket.options);
                    KRWRemoveHeldObject(_heldObjects, ticket.data);
                    [[NSFileManager defaultManager] removeItemAtURL:ticket.url
                                                              error:nil];
                } else {
                    failure = [NSString stringWithFormat:
                        @"unload seq=%lu tag=%@ left handle %llu (%@)",
                        (unsigned long)ticket.sequence, ticket.tag, handleAfter,
                        KRWErrorChain(unloadError)];
                }
            }
        } @catch (NSException *exception) {
            failure = [NSString stringWithFormat:
                @"unload seq=%lu tag=%@ raised %@",
                (unsigned long)ticket.sequence, ticket.tag,
                exception.description ?: @"unknown exception"];
            journalLine = failure;
        } @finally {
            [condition lock];
            if (failure.length) {
                ++_unloadFailureCount;
                _lastUnloadFailure = [failure copy];
            }
            if (_pendingUnloads != 0) --_pendingUnloads;
            [condition broadcast];
            [condition unlock];
        }
        if (journalLine) KRWAppendLoadJournal(journalLine);
    }
}

- (KRWModelUnloadTicket *)scheduleUnloadModel:(id)model
                                      options:(NSDictionary *)options
                                         data:(NSData *)data
                                          url:(NSURL *)url
                                     sequence:(NSUInteger)sequence
                                          tag:(NSString *)tag {
    KRWModelUnloadTicket *ticket = [KRWModelUnloadTicket new];
    ticket.model = model;
    ticket.options = options;
    ticket.data = data;
    ticket.url = url;
    ticket.sequence = sequence;
    ticket.tag = tag;

    NSCondition *condition = _unloadCondition;
    [condition lock];
    ++_pendingUnloads;
    [condition unlock];

    // Unobserved callers keep the conservative, device-bounded fallback.
    // A caller that has synchronously observed its exact mapped store may ask
    // for immediate teardown through acknowledgeObservedLoadResult:error:.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, KRWUnloadDelayNS),
                   _cleanupQueue, ^{
        [self performUnloadTicket:ticket reason:@"visibility-timeout"];
    });
    return ticket;
}

- (BOOL)acknowledgeObservedLoadResult:(KRWModelLoadResult *)result
                                error:(NSError **)error {
    if (!result) {
        if (error) *error = KRWTransportError(13,
            @"cannot acknowledge a missing ANE load result");
        return NO;
    }
    if (result.programHandle == 0) return YES;
    KRWModelUnloadTicket *ticket = result.unloadTicket;
    if (!ticket) {
        if (error) *error = KRWTransportError(13,
            @"loaded ANE result has no unload ticket");
        return NO;
    }
    KRWAppendLoadJournal([NSString stringWithFormat:
        @"UNLOAD_REQUEST seq=%lu tag=%@ reason=observed-store",
        (unsigned long)ticket.sequence, ticket.tag]);
    dispatch_async(_cleanupQueue, ^{
        [self performUnloadTicket:ticket reason:@"observed-store"];
    });
    return YES;
}

- (BOOL)drainPendingUnloadsWithTimeout:(NSTimeInterval)timeout
                                 error:(NSError **)error {
    if (!(timeout > 0)) {
        if (error) *error = KRWTransportError(7,
            @"ANE unload drain timeout must be positive");
        return NO;
    }

    NSCondition *condition = nil;
    @synchronized (self) {
        if (!_started) {
            fprintf(stderr,
                "KRW TRANSPORT QUIESCE state=done started=0 pending=0 failures=0 drained=0\n");
            return YES;
        }
        condition = _unloadCondition;
    }
    if (!condition) {
        if (error) *error = KRWTransportError(7,
            @"ANE transport started without unload tracking");
        return NO;
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [condition lock];
    NSUInteger initialPending = _pendingUnloads;
    NSUInteger initialFailures = _unloadFailureCount;
    fprintf(stderr,
        "KRW TRANSPORT QUIESCE state=begin pending=%lu failures=%lu timeout_ms=%llu\n",
        (unsigned long)initialPending, (unsigned long)initialFailures,
        (unsigned long long)(timeout * 1000.0));
    while (_pendingUnloads != 0) {
        if (![condition waitUntilDate:deadline] && _pendingUnloads != 0) {
            NSUInteger pending = _pendingUnloads;
            NSUInteger failures = _unloadFailureCount;
            [condition unlock];
            NSString *message = [NSString stringWithFormat:
                @"ANE unload drain timed out with %lu pending and %lu failures",
                (unsigned long)pending, (unsigned long)failures];
            fprintf(stderr,
                "KRW TRANSPORT QUIESCE state=timeout pending=%lu failures=%lu\n",
                (unsigned long)pending, (unsigned long)failures);
            if (error) *error = KRWTransportError(8, message);
            return NO;
        }
    }
    NSUInteger failures = _unloadFailureCount;
    NSString *lastFailure = [_lastUnloadFailure copy];
    [condition unlock];

    if (failures != 0) {
        NSString *message = [NSString stringWithFormat:
            @"ANE unload drain found %lu failed unloads%@%@",
            (unsigned long)failures,
            lastFailure.length ? @": " : @"",
            lastFailure ?: @""];
        fprintf(stderr,
            "KRW TRANSPORT QUIESCE state=failed pending=0 failures=%lu error=%s\n",
            (unsigned long)failures, message.UTF8String ?: "unknown");
        if (error) *error = KRWTransportError(9, message);
        return NO;
    }
    fprintf(stderr,
        "KRW TRANSPORT QUIESCE state=done pending=0 failures=0 drained=%lu\n",
        (unsigned long)initialPending);
    return YES;
}

- (BOOL)waitForLoadCapacityWithTimeout:(NSTimeInterval)timeout
                                  error:(NSError **)error {
    NSCondition *condition = nil;
    @synchronized (self) {
        if (!_started) return YES;
        condition = _unloadCondition;
    }
    if (!condition || !(timeout > 0)) {
        if (error) *error = KRWTransportError(10,
            @"ANE load admission is unavailable");
        return NO;
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [condition lock];
    NSUInteger initialPending = _pendingUnloads;
    BOOL waited = initialPending >= KRWPendingUnloadHighWater;
    if (waited) {
        fprintf(stderr,
            "KRW TRANSPORT THROTTLE state=begin pending=%lu limit=%lu timeout_ms=%llu\n",
            (unsigned long)initialPending,
            (unsigned long)KRWPendingUnloadHighWater,
            (unsigned long long)(timeout * 1000.0));
    }
    while (_pendingUnloads >= KRWPendingUnloadHighWater &&
           _unloadFailureCount == 0) {
        if (![condition waitUntilDate:deadline] &&
            _pendingUnloads >= KRWPendingUnloadHighWater) {
            NSUInteger pending = _pendingUnloads;
            [condition unlock];
            if (error) *error = KRWTransportError(11,
                [NSString stringWithFormat:
                    @"ANE load admission timed out with %lu pending unloads",
                    (unsigned long)pending]);
            fprintf(stderr,
                "KRW TRANSPORT THROTTLE state=timeout pending=%lu limit=%lu\n",
                (unsigned long)pending,
                (unsigned long)KRWPendingUnloadHighWater);
            return NO;
        }
    }
    NSUInteger pending = _pendingUnloads;
    NSUInteger failures = _unloadFailureCount;
    NSString *lastFailure = [_lastUnloadFailure copy];
    [condition unlock];
    if (failures != 0) {
        if (error) *error = KRWTransportError(12,
            [NSString stringWithFormat:
                @"ANE load admission found %lu failed unloads%@%@",
                (unsigned long)failures,
                lastFailure.length ? @": " : @"", lastFailure ?: @""]);
        return NO;
    }
    if (waited) {
        fprintf(stderr,
            "KRW TRANSPORT THROTTLE state=done pending=%lu limit=%lu\n",
            (unsigned long)pending,
            (unsigned long)KRWPendingUnloadHighWater);
    }
    return YES;
}

- (KRWModelLoadResult *)loadH12ClonedModelData:(NSData *)data
                                            tag:(NSString *)tag
                                          error:(NSError **)error {
    NSString *safeTag = [[tag componentsSeparatedByCharactersInSet:
        [NSCharacterSet alphanumericCharacterSet].invertedSet]
        componentsJoinedByString:@"-"];
    NSString *uuid = NSUUID.UUID.UUIDString;
    NSUInteger sequence = ++_sequence;
    NSString *packageName = [NSString stringWithFormat:
        @"%04lu-%@-%@.anepackage", (unsigned long)sequence, safeTag, uuid];
    NSURL *packageURL = [_modelDirectory
        URLByAppendingPathComponent:packageName isDirectory:YES];
    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSError *setupError = nil;
    if (![fileManager createDirectoryAtURL:packageURL
                withIntermediateDirectories:NO attributes:nil
                                     error:&setupError]) {
        if (error) *error = setupError;
        return nil;
    }

    NSDictionary *architectureOptions = @{
        @"TargetArchitecture": @"h12",
        @"UseExtendedMachoFormat": @YES,
    };
    NSDictionary *compilerPlist = @{
        @"all": architectureOptions,
        @"h12": architectureOptions,
    };
    NSData *compilerData = [NSPropertyListSerialization
        dataWithPropertyList:compilerPlist
                      format:NSPropertyListXMLFormat_v1_0
                     options:0 error:&setupError];
    NSData *mlirData = KRWH12CloneMLIR();
    NSURL *compilerURL = [packageURL
        URLByAppendingPathComponent:@"compiler_options.plist"];
    NSURL *mlirURL = [packageURL
        URLByAppendingPathComponent:@"main_ANE_region_0_0.bc.mlir"];
    NSURL *carrierURL = [packageURL
        URLByAppendingPathComponent:@"carrier.H12.espresso.hwx"];
    BOOL packageReady = compilerData && mlirData &&
        [compilerData writeToURL:compilerURL
                         options:NSDataWritingAtomic error:&setupError] &&
        [mlirData writeToURL:mlirURL
                     options:NSDataWritingAtomic error:&setupError] &&
        [data writeToURL:carrierURL options:NSDataWritingAtomic
                   error:&setupError];
    if (!packageReady) {
        [fileManager removeItemAtURL:packageURL error:nil];
        if (error) *error = setupError ?: KRWTransportError(
            24, @"failed to construct H12 compiler-clone package");
        return nil;
    }

    SEL modelSelector =
        NSSelectorFromString(@"modelAtURL:key:mpsConstants:");
    NSString *compileKey = [NSString stringWithFormat:
        @"krw-h12-clone-compile-%@", uuid];
    id compileModel = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
        (id)_modelClass, modelSelector, packageURL, compileKey,
        @"krw-h12-clone-constants");
    if (!compileModel) {
        [fileManager removeItemAtURL:packageURL error:nil];
        if (error) *error = KRWTransportError(
            25, @"failed to create H12 compiler-clone model");
        return nil;
    }

    NSDictionary *compileOptions = @{
        @"kANEFModelType": @"kANEFModelANECIR",
        @"kANEFCompilerOptionsFilenameKey": @"compiler_options.plist",
        @"kANEFNetPlistFilenameKey": @"main_ANE_region_0_0.bc.mlir",
        @"kANEFTargetArchitectureKey": @"h12",
        @"kANEFRetainModelsWithoutSourceURLKey": @YES,
    };
    NSError *compileError = nil;
    SEL compileSelector =
        NSSelectorFromString(@"compileModel:options:qos:error:");
    BOOL compiled = ((BOOL (*)(id, SEL, id, NSDictionary *, unsigned int,
                               NSError **))objc_msgSend)(
        _client, compileSelector, compileModel, compileOptions, _qos,
        &compileError);
    NSDictionary *attributes = KRWSafeValue(compileModel, @"modelAttributes");
    id compiledInputObject = attributes[@"CompiledInputSourceFileName"];
    NSString *compiledInput =
        [compiledInputObject isKindOfClass:NSURL.class]
            ? [(NSURL *)compiledInputObject path]
            : ([compiledInputObject isKindOfClass:NSString.class]
                ? compiledInputObject : nil);
    KRWAppendLoadJournal([NSString stringWithFormat:
        @"CLONE_COMPILE seq=%lu tag=%@ ok=%d input=%@ error=%@",
        (unsigned long)sequence, tag, compiled,
        compiledInput ?: @"<nil>", KRWErrorChain(compileError)]);
    if (!compiled || compiledInput.length == 0) {
        [fileManager removeItemAtURL:packageURL error:nil];
        if (error) *error = compileError ?: KRWTransportError(
            26, @"H12 compiler service did not return a clone path");
        return nil;
    }

    NSString *cloneDirectory =
        [compiledInput stringByDeletingLastPathComponent];
    NSString *clonedCarrierPath = [cloneDirectory
        stringByAppendingPathComponent:@"carrier.H12.espresso.hwx"];
    NSURL *clonedCarrierURL =
        [NSURL fileURLWithPath:clonedCarrierPath isDirectory:NO];
    NSString *loadKey = [NSString stringWithFormat:
        @"krw-h12-clone-load-%@", uuid];
    id model = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
        (id)_modelClass, modelSelector, clonedCarrierURL, loadKey,
        @"krw-h12-clone-constants");
    if (!model || ![model respondsToSelector:_handleSelector]) {
        [fileManager removeItemAtURL:packageURL error:nil];
        if (error) *error = KRWTransportError(
            27, @"failed to construct cloned H12 carrier model");
        return nil;
    }

    NSDictionary *options = @{
        @"kANEFModelType": @"kANEFModelPreCompiled",
        @"kANEFPerformanceStatsMask": @2,
    };
    SEL connectionSelector = NSSelectorFromString(
        @"connectionForLoadingModel:options:");
    id loadConnection = ((id (*)(id, SEL, id, id))objc_msgSend)(
        _client, connectionSelector, model, options);
    if (!loadConnection) {
        [fileManager removeItemAtURL:packageURL error:nil];
        if (error) *error = KRWTransportError(
            28, @"failed to select aned connection for cloned H12 carrier");
        return nil;
    }

    [_heldObjects addObjectsFromArray:@[packageURL, model, options, data]];
    KRWAppendLoadJournal([NSString stringWithFormat:
        @"CLONE_BEGIN seq=%lu tag=%@ file=%@ clone=%@",
        (unsigned long)sequence, tag, packageName, clonedCarrierPath]);
    NSError *loadError = nil;
    NSException *caught = nil;
    uint64_t programHandle = 0;
    uint32_t numInputs = 0;
    uint32_t numOutputs = 0;
    uint64_t loadStarted = mach_continuous_time();
    BOOL loaded = NO;
    // The clone route used to load exactly once. The larger H12 read
    // carrier can be refused with an ANE createProgramInstance resource
    // error while zero-carrier programs are still inside their post-load
    // unload window, so retry the same clone after a short delay.
    for (NSUInteger attempt = 1;
         attempt <= KRWLoadRetryLimit; ++attempt) {
        loadError = nil;
        caught = nil;
        programHandle = 0;
        numInputs = 0;
        numOutputs = 0;
        loaded = KRWDirectLoadClonedModel(
            loadConnection, model, options, _qos, &loadError, &caught,
            &programHandle, &numInputs, &numOutputs);
        if (loaded || caught ||
            !KRWIsTransientResourceError(loadError) ||
            attempt == KRWLoadRetryLimit) {
            break;
        }
        KRWAppendLoadJournal([NSString stringWithFormat:
            @"CLONE_RETRY seq=%lu completed_attempt=%lu next_attempt=%lu delay_ms=%u tag=%@",
            (unsigned long)sequence, (unsigned long)attempt,
            (unsigned long)(attempt + 1),
            (unsigned int)(KRWLoadRetryDelayUS / 1000), tag]);
        usleep(KRWLoadRetryDelayUS);
    }
    uint64_t loadEnded = mach_continuous_time();
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t timebaseOnce;
    dispatch_once(&timebaseOnce, ^{ mach_timebase_info(&timebase); });

    KRWModelLoadResult *result = [KRWModelLoadResult new];
    result.tag = tag;
    result.modelFilename = packageName;
    result.loaded = loaded;
    result.exceptionRaised = caught != nil;
    result.loadError = loadError;
    result.errorChain = caught ? caught.description :
        KRWErrorChain(loadError);
    result.loadDurationNS = (loadEnded - loadStarted) *
        timebase.numer / timebase.denom;
    result.programHandle = programHandle;
    result.numInputs = numInputs;
    result.numOutputs = numOutputs;
    KRWAppendLoadJournal([NSString stringWithFormat:
        @"CLONE_END seq=%lu tag=%@ loaded=%d handle=%llu inputs=%u outputs=%u exception=%d error=%@",
        (unsigned long)sequence, tag, loaded, programHandle, numInputs,
        numOutputs, caught != nil, result.errorChain]);

    NSArray *loadObjects = @[packageURL, model, options, data];
    if (programHandle != 0) {
        result.unloadTicket = [self scheduleUnloadModel:model
            options:options data:data url:packageURL sequence:sequence
            tag:tag];
    } else {
        for (id object in loadObjects) {
            KRWRemoveHeldObject(_heldObjects, object);
        }
        [fileManager removeItemAtURL:packageURL error:nil];
    }
    return result;
}

- (KRWModelLoadResult *)loadModelData:(NSData *)data
                                  tag:(NSString *)tag
                                error:(NSError **)error {
    NSLock *admissionLock = nil;
    @synchronized (self) {
        if (!_started && ![self startWithError:error]) return nil;
        admissionLock = _loadAdmissionLock;
    }
    if (!admissionLock) {
        if (error) *error = KRWTransportError(10,
            @"ANE load admission lock is unavailable");
        return nil;
    }
    [admissionLock lock];
    @try {
        /* A read carrier can exhaust its retries (ANE error 6, 0x130004, five
         * attempts) when earlier setup stores are still waiting in the
         * delayed unload queue. That happens both during socket setup and on
         * the first bootstrap read, which follows the max freeze pair by a
         * few milliseconds while both programs are still pending unload.
         * Drain pending unloads before every read carrier load. */
        if ([tag hasPrefix:@"read-"]) {
            KRWAppendLoadJournal([NSString stringWithFormat:
                @"READ_ADMISSION_DRAIN state=begin tag=%@", tag]);
            BOOL drained = [self
                drainPendingUnloadsWithTimeout:KRWLoadAdmissionTimeout
                                         error:error];
            KRWAppendLoadJournal([NSString stringWithFormat:
                @"READ_ADMISSION_DRAIN state=done tag=%@ ok=%d error=%@",
                tag, drained,
                drained ? @"none" : KRWErrorChain(error ? *error : nil)]);
            if (!drained) return nil;
        }
        if (![self waitForLoadCapacityWithTimeout:KRWLoadAdmissionTimeout
                                             error:error]) return nil;
        @synchronized (self) {
            if (!data.length || !tag.length) {
                if (error) *error = KRWTransportError(4,
                    @"empty model or tag");
                return nil;
            }

            if (_useH12CloneTransport) {
                return [self loadH12ClonedModelData:data tag:tag
                                             error:error];
            }

            NSString *safeTag = [[tag componentsSeparatedByCharactersInSet:
                [NSCharacterSet alphanumericCharacterSet].invertedSet]
                componentsJoinedByString:@"-"];
            NSString *uuid = NSUUID.UUID.UUIDString;
            NSString *filename = [NSString stringWithFormat:
                @"%04lu-%@-%@.hwx", (unsigned long)++_sequence,
                safeTag, uuid];
            NSURL *url = [_modelDirectory
                URLByAppendingPathComponent:filename];
            NSError *writeError = nil;
            if (![data writeToURL:url options:0 error:&writeError]) {
                if (error) *error = writeError;
                return nil;
            }

            NSString *key = [NSString stringWithFormat:@"krw-%@", uuid];
            id model = ((id (*)(id, SEL, id, id))objc_msgSend)(
                (id)_modelClass, _modelSelector, url, key);
            if (!model || ![model respondsToSelector:_handleSelector]) {
                if (error) *error = KRWTransportError(
                    5, @"_ANEModel creation failed");
                return nil;
            }
            uint64_t preHandle = ((uint64_t (*)(id, SEL))objc_msgSend)(
                model, _handleSelector);
            if (preHandle != 0) {
                if (error) *error = KRWTransportError(
                    6, @"new model has a nonzero handle");
                return nil;
            }

            NSDictionary *options = @{
                @"kANEFModelType": @"kANEFModelPreCompiled",
                @"kANEFPerformanceStatsMask": @2,
            };

            // Retain every object through the private call and the delayed
            // unload. A completed malformed model is unloaded only after its
            // mapped-store visibility window; rejected models are released
            // immediately below.
            [_heldObjects addObjectsFromArray:@[url, model, options, data]];

            NSError *loadError = nil;
            BOOL loaded = NO;
            NSException *caught = nil;
            NSUInteger attempts = 0;
            uint64_t loadStarted = mach_continuous_time();
            for (NSUInteger attempt = 1;
                 attempt <= KRWLoadRetryLimit; ++attempt) {
                attempts = attempt;
                loadError = nil;
                caught = nil;
                KRWAppendLoadJournal([NSString stringWithFormat:
                    @"BEGIN seq=%lu attempt=%lu/%lu tag=%@ file=%@",
                    (unsigned long)_sequence, (unsigned long)attempt,
                    (unsigned long)KRWLoadRetryLimit, tag, filename]);
                @try {
                    loaded = ((BOOL (*)(id, SEL, id, id, unsigned int,
                                        NSError **))objc_msgSend)(
                        _client, _loadSelector, model, options, _qos,
                        &loadError);
                } @catch (NSException *exception) {
                    caught = exception;
                }
                KRWAppendLoadJournal([NSString stringWithFormat:
                    @"RETURN seq=%lu attempt=%lu tag=%@ loaded=%d exception=%d error=%@",
                    (unsigned long)_sequence, (unsigned long)attempt, tag,
                    loaded, caught != nil,
                    caught ? caught.description : KRWErrorChain(loadError)]);
                // Socket setup accepts this failure only after its own
                // copyout and exact relay-restore checks. A second ANE load
                // cannot improve a store that already reached the relay.
                if (_stopReadRetriesAfterObservedStore &&
                    [tag hasPrefix:@"read-"] &&
                    KRWIsReadPostStoreReject(loadError)) {
                    KRWAppendLoadJournal([NSString stringWithFormat:
                        @"READ_POST_STORE seq=%lu attempt=%lu tag=%@",
                        (unsigned long)_sequence, (unsigned long)attempt, tag]);
                    break;
                }
                if (loaded || caught ||
                    !KRWIsTransientResourceError(loadError) ||
                    attempt == KRWLoadRetryLimit) {
                    break;
                }
                KRWAppendLoadJournal([NSString stringWithFormat:
                    @"RETRY seq=%lu completed_attempt=%lu next_attempt=%lu delay_ms=%u reason=no-ane-resources",
                    (unsigned long)_sequence, (unsigned long)attempt,
                    (unsigned long)(attempt + 1),
                    (unsigned int)(KRWLoadRetryDelayUS / 1000)]);
                usleep(KRWLoadRetryDelayUS);
            }
            uint64_t loadEnded = mach_continuous_time();
            static mach_timebase_info_data_t timebase;
            static dispatch_once_t timebaseOnce;
            dispatch_once(&timebaseOnce,
                ^{ mach_timebase_info(&timebase); });

            KRWModelLoadResult *result = [KRWModelLoadResult new];
            result.tag = tag;
            result.modelFilename = filename;
            result.loaded = loaded;
            result.exceptionRaised = caught != nil;
            result.loadError = loadError;
            result.errorChain = caught ? caught.description :
                KRWErrorChain(loadError);
            result.loadDurationNS = (loadEnded - loadStarted) *
                timebase.numer / timebase.denom;
            if (!caught) {
                result.programHandle =
                    ((uint64_t (*)(id, SEL))objc_msgSend)(
                        model, _handleSelector);
                if ([model respondsToSelector:_inputsSelector]) {
                    result.numInputs =
                        ((uint32_t (*)(id, SEL))objc_msgSend)(
                            model, _inputsSelector);
                }
                if ([model respondsToSelector:_outputsSelector]) {
                    result.numOutputs =
                        ((uint32_t (*)(id, SEL))objc_msgSend)(
                            model, _outputsSelector);
                }
            }
            KRWAppendLoadJournal([NSString stringWithFormat:
                @"END seq=%lu attempts=%lu tag=%@ handle=%llu inputs=%u outputs=%u",
                (unsigned long)_sequence, (unsigned long)attempts, tag,
                result.programHandle, result.numInputs, result.numOutputs]);
            NSArray *loadObjects = @[url, model, options, data];
            if (result.programHandle != 0) {
                result.unloadTicket = [self scheduleUnloadModel:model
                    options:options data:data url:url sequence:_sequence
                    tag:tag];
            } else {
                for (id object in loadObjects) {
                    KRWRemoveHeldObject(_heldObjects, object);
                }
                [[NSFileManager defaultManager] removeItemAtURL:url
                                                           error:nil];
            }
            return result;
        }
    } @finally {
        [admissionLock unlock];
    }
}

#pragma mark - Native ANE compile dump (bring-up)

// MIL for the Terminus zero-carrier graph. Compiled on-device via
// ANECompilerService this yields a program in the host's native ANE
// architecture (H15 = arch 8 on iPhone15,4 / t8120), which the shipped
// H16 carriers (arch 17) cannot provide.
// The compiler service accepts the MPSGraph MLIR dialect (magic
// "MLIR22.0.0git"), not the ANEC-text "program(1.3)" seed. KRWCloneMLIRBase64
// is exactly such a valid MPSGraph module; the only architecture-bearing token
// is the single "h14g" string at a fixed offset. Retarget it to any family so
// the compiler emits a program in that family's architecture.
static NSData *KRWCloneMLIRRetargeted(NSString *architecture) {
    NSData *decoded = [[NSData alloc]
        initWithBase64EncodedString:KRWCloneMLIRBase64 options:0];
    if (!decoded.length) return nil;
    NSMutableData *retargeted = [decoded mutableCopy];
    NSData *oldToken = [@"h14g" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange range = [retargeted rangeOfData:oldToken options:0
                                      range:NSMakeRange(0, retargeted.length)];
    if (range.location == NSNotFound) return decoded;
    NSData *newToken = [architecture dataUsingEncoding:NSASCIIStringEncoding];
    [retargeted replaceBytesInRange:range withBytes:newToken.bytes
                             length:newToken.length];
    // The dump target's compiler may ship the ANE MPS dialect at 1.3.13 (e.g.
    // iPhone12,8/24A446 and iPhone15,4/24A5380h), while the pinned envelope is
    // 1.3.14. Downgrade the patch varint (byte 0x1b, 0x1d -> 0x1b) so the
    // on-device ANECompilerService accepts it. Older compilers accept 1.3.13.
    if (retargeted.length > 0x1b) {
        uint8_t *bytes = retargeted.mutableBytes;
        if (bytes[0x1b] == 0x1d) bytes[0x1b] = 0x1b;
    }
    return [retargeted copy];
}

- (BOOL)dumpNativeCompileWithTarget:(NSString *)target
                            label:(NSString *)label
                        directory:(NSURL *)outDir
                            error:(NSError **)error {
    if (!_started && ![self startWithError:error]) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *e = nil;
    NSString *uuid = NSUUID.UUID.UUIDString;
    NSString *packageName = [NSString stringWithFormat:@"dump-%@-%@.anepackage",
        label, uuid];
    NSURL *packageURL = [_modelDirectory URLByAppendingPathComponent:packageName
                                                        isDirectory:YES];
    if (![fm createDirectoryAtURL:packageURL withIntermediateDirectories:NO
                       attributes:nil error:&e]) {
        if (error) *error = e;
        return NO;
    }

    // The compiler_options plist and the compile option carry the base family
    // ("h15"), while the MLIR token carries the "g" variant ("h15g") - exactly
    // how the proven H12 clone path pairs "h12" with the "h12g" token.
    NSString *baseArch = [target hasSuffix:@"g"]
        ? [target substringToIndex:target.length - 1] : target;
    NSMutableDictionary *archOptions = [@{
        @"UseExtendedMachoFormat": @YES,
    } mutableCopy];
    if (baseArch.length) archOptions[@"TargetArchitecture"] = baseArch;
    NSDictionary *compilerPlist = baseArch.length ?
        @{ @"all": archOptions, baseArch: archOptions } :
        @{ @"all": archOptions };
    NSData *compilerData = [NSPropertyListSerialization
        dataWithPropertyList:compilerPlist
                      format:NSPropertyListXMLFormat_v1_0
                     options:0 error:&e];

    NSURL *compilerURL = [packageURL
        URLByAppendingPathComponent:@"compiler_options.plist"];
    NSURL *mlirURL = [packageURL
        URLByAppendingPathComponent:@"main_ANE_region_0_0.bc.mlir"];
    NSData *mlirData = KRWCloneMLIRRetargeted(
        target.length ? target : @"h14g");
    BOOL ready = compilerData && mlirData &&
        [compilerData writeToURL:compilerURL options:NSDataWritingAtomic
                           error:&e] &&
        [mlirData writeToURL:mlirURL options:NSDataWritingAtomic error:&e];
    if (!ready) {
        [fm removeItemAtURL:packageURL error:nil];
        if (error) *error = e ?: KRWTransportError(40,
            @"failed to construct native dump package");
        return NO;
    }

    SEL modelWithConstants =
        NSSelectorFromString(@"modelAtURL:key:mpsConstants:");
    id model = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
        (id)_modelClass, modelWithConstants, packageURL,
        [NSString stringWithFormat:@"krw-dump-%@", uuid],
        @"krw-dump-constants");
    if (!model) {
        [fm removeItemAtURL:packageURL error:nil];
        if (error) *error = KRWTransportError(41,
            @"failed to create dump model");
        return NO;
    }

    NSMutableDictionary *compileOptions = [@{
        @"kANEFModelType": @"kANEFModelANECIR",
        @"kANEFCompilerOptionsFilenameKey": @"compiler_options.plist",
        @"kANEFNetPlistFilenameKey": @"main_ANE_region_0_0.bc.mlir",
        @"kANEFRetainModelsWithoutSourceURLKey": @YES,
    } mutableCopy];
    if (baseArch.length) compileOptions[@"kANEFTargetArchitectureKey"] = baseArch;

    NSError *compileError = nil;
    SEL compileSelector =
        NSSelectorFromString(@"compileModel:options:qos:error:");
    BOOL compiled = ((BOOL (*)(id, SEL, id, NSDictionary *, unsigned int,
                               NSError **))objc_msgSend)(
        _client, compileSelector, model, compileOptions, _qos, &compileError);

    NSDictionary *attrs = KRWSafeValue(model, @"modelAttributes");
    id compiledInputObject = attrs[@"CompiledInputSourceFileName"];
    NSString *compiledInput =
        [compiledInputObject isKindOfClass:NSURL.class]
            ? [(NSURL *)compiledInputObject path]
            : ([compiledInputObject isKindOfClass:NSString.class]
                ? compiledInputObject : nil);

    NSMutableString *report = [NSMutableString string];
    [report appendFormat:@"label=%@ target=%@ compiled=%d\n",
        label, target ?: @"<default>", compiled];
    [report appendFormat:@"package=%@\n", packageURL.path];
    [report appendFormat:@"compiledInput=%@\n", compiledInput ?: @"<nil>"];
    [report appendFormat:@"error=%@\n", KRWErrorChain(compileError)];
    [report appendFormat:@"attributes=%@\n", attrs ?: @{}];

    NSString *cloneDirectory = compiledInput.length ?
        [compiledInput stringByDeletingLastPathComponent] : nil;
    if (cloneDirectory.length) {
        [report appendFormat:@"cloneDirectory=%@\n", cloneDirectory];
        NSArray<NSString *> *entries =
            [fm contentsOfDirectoryAtPath:cloneDirectory error:nil];
        [report appendFormat:@"cloneEntries=%@\n", entries];
        NSString *destRoot = [outDir.path stringByAppendingPathComponent:label];
        [fm createDirectoryAtPath:destRoot withIntermediateDirectories:YES
                       attributes:nil error:nil];
        for (NSString *entry in entries) {
            NSString *src = [cloneDirectory stringByAppendingPathComponent:entry];
            NSString *dst = [destRoot stringByAppendingPathComponent:entry];
            NSDictionary *fileAttrs = [fm attributesOfItemAtPath:src error:nil];
            if (fileAttrs.fileType == NSFileTypeDirectory) continue;
            [fm copyItemAtPath:src toPath:dst error:nil];
        }
    }

    [report writeToFile:[outDir.path
            stringByAppendingPathComponent:
                [NSString stringWithFormat:@"report-%@.txt", label]]
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [fm removeItemAtURL:packageURL error:nil];

    KRWAppendLoadJournal([NSString stringWithFormat:@"DUMP %@", report]);
    return compiled;
}

@end

@interface KRWTransport (NativeDump)
- (BOOL)dumpNativeCompileWithTarget:(NSString *)target
                              label:(NSString *)label
                          directory:(NSURL *)outDir
                              error:(NSError **)error;
@end

// Bring-up entry point: compile the seed MIL for a series of ANE target
// strings and copy every artifact the compiler service produced into
// `outDirPath` (app's Documents), for extraction over the USB tunnel.
int krw_dump_native_ane_seed(const char *outDirPath) {
    @autoreleasepool {
        if (!outDirPath) return 1;
        NSString *outDir = [NSString stringWithUTF8String:outDirPath];
        [[NSFileManager defaultManager] createDirectoryAtPath:outDir
            withIntermediateDirectories:YES attributes:nil error:nil];
        KRWTransport *transport = [KRWTransport new];
        NSError *startError = nil;
        if (![transport startWithError:&startError]) {
            NSLog(@"[Terminus] dump: transport start failed: %@", startError);
            [KRWErrorChain(startError) writeToFile:
                [outDir stringByAppendingPathComponent:@"report-start-failed.txt"]
                atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return 2;
        }
        NSArray<NSArray<NSString *> *> *attempts = @[
            @[@"h15g", @"h15g"],
            @[@"h15", @"h15"],
            @[@"h16g", @"h16g"],
            @[@"h16", @"h16"],
            @[@"h14g", @"h14g-control"],
            @[@"h18", @"h18"],
        ];
        NSURL *dirURL = [NSURL fileURLWithPath:outDir isDirectory:YES];
        for (NSArray<NSString *> *attempt in attempts) {
            NSError *error = nil;
            (void)[transport dumpNativeCompileWithTarget:attempt[0]
                label:attempt[1] directory:dirURL error:&error];
        }
        return 0;
    }
}

// The exact seed graph the shipped carriers were patched from
// (tools/model_building/h18_zero_seed.mil). Compiling it with the *host*
// compiler generation for a target family yields the native skeleton that
// build_h18_zero_template consumes.
static NSString *const KRWSeedMIL =
    @"program(1.3)\n"
    @"[buildInfo = dict<string, string>({})]\n"
    @"{\n"
    @"  func main<ios18>(\n"
    @"      tensor<fp16, [1, 1, 1, 1]> t0,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> m00,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> m01,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a00,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a01,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a02,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a03,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a04,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a05,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a06,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a07) {\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s00 = add(x = t0, y = m00)[name = string(\"s00\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s01 = add(x = s00, y = m01)[name = string(\"s01\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s02 = add(x = s01, y = a00)[name = string(\"s02\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s03 = add(x = s02, y = a01)[name = string(\"s03\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s04 = add(x = s03, y = a02)[name = string(\"s04\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s05 = add(x = s04, y = a03)[name = string(\"s05\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s06 = add(x = s05, y = a04)[name = string(\"s06\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s07 = add(x = s06, y = a05)[name = string(\"s07\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s08 = add(x = s07, y = a06)[name = string(\"s08\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> t1 = add(x = s08, y = a07)[name = string(\"t1\")];\n"
    @"  } -> (t1);\n"
    @"}\n";

// Bring-up entry point: compile the seed MIL directly with the on-device
// ANECompiler.framework (ANECCompile, resolved from the dyld shared cache),
// bypassing ANECompilerService's MLIR-only front end and using the host
// compiler generation (v10.205.4 on 24A5380h) that produced the shipped
// carriers. Writes every native artifact into `outDirPath`.
int krw_ane_compile_seed(const char *outDirPath) {
    @autoreleasepool {
        if (!outDirPath) return 1;
        NSString *outDir = [NSString stringWithUTF8String:outDirPath];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:outDir withIntermediateDirectories:YES
                       attributes:nil error:nil];

        NSString *seedPath = [outDir stringByAppendingPathComponent:@"seed.mil"];
        NSError *writeError = nil;
        if (![KRWSeedMIL writeToFile:seedPath atomically:YES
                            encoding:NSUTF8StringEncoding error:&writeError]) {
            [KRWErrorChain(writeError) writeToFile:
                [outDir stringByAppendingPathComponent:@"report-write-failed.txt"]
                atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return 2;
        }

        NSMutableString *report = [NSMutableString string];
        [report appendFormat:@"seed=%@\n", seedPath];

        void *lib = dlopen(
            "/System/Library/PrivateFrameworks/ANECompiler.framework/ANECompiler",
            RTLD_LAZY | RTLD_LOCAL);
        [report appendFormat:@"dlopen=%s\n",
            lib ? "ok" : (dlerror() ?: "(null)")];
        if (!lib) {
            [report writeToFile:[outDir stringByAppendingPathComponent:
                @"ane-compile-report.txt"] atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            return 3;
        }
        typedef unsigned int (*ANECCompileFn)(
            NSDictionary *, NSDictionary *,
            void (^)(unsigned int, NSDictionary *));
        ANECCompileFn anecCompile =
            (ANECCompileFn)dlsym(lib, "ANECCompile");
        [report appendFormat:@"dlsym=%s\n", anecCompile ? "ok" :
            (dlerror() ?: "(null)")];
        if (!anecCompile) {
            [report writeToFile:[outDir stringByAppendingPathComponent:
                @"ane-compile-report.txt"] atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            return 3;
        }

        NSArray<NSString *> *targets =
            @[@"h15g", @"h15", @"h16g", @"h16", @"h18", @"h14g", @"h13"];
        NSString *inDir = [seedPath stringByDeletingLastPathComponent];
        if (![inDir hasSuffix:@"/"]) inDir = [inDir stringByAppendingString:@"/"];
        NSString *outDirPrefix = outDir;
        if (![outDirPrefix hasSuffix:@"/"]) {
            outDirPrefix = [outDirPrefix stringByAppendingString:@"/"];
        }

        NSDictionary *network = @{
            @"NetworkSourceFileName": @"seed.mil",
            @"NetworkSourcePath": inDir,
        };

        // Compile one target with an extra compiler-option dictionary. The
        // shipped carriers were emitted by `zin_ane_compiler` with
        // `-t <arch> --fdisable-bonded-networks=false
        //  --enable-nonbonded-networks=true`, which produces the two-procedure
        // (bonded + nonbonded) object (0x14000); the default emission is a
        // single graph (0x10000). ANECCompile takes those knobs through its
        // options dictionary, so sweep candidate key spellings and read the
        // emitted __TEXT.__const invocation line back to confirm the match.
        unsigned long long (^compileTarget)(NSString *, NSDictionary *) =
            ^unsigned long long(NSString *target, NSDictionary *extra) {
            NSString *outName =
                [NSString stringWithFormat:@"seed-%@.hwx", target];
            NSString *outPath = [outDir stringByAppendingPathComponent:outName];
            [fm removeItemAtPath:outPath error:nil];
            NSDictionary *options = @{
                @"InputNetworks": @[ network ],
                @"OutputFilePath": outDirPrefix,
                @"OutputFileName": outName,
            };
            NSMutableDictionary *flags = [@{
                @"TargetArchitecture": target,
                @"UseExtendedMachoFormat": @YES,
            } mutableCopy];
            [flags addEntriesFromDictionary:extra];
            __block unsigned int callbackStatus = 0;
            __block BOOL callbackCalled = NO;
            __block NSString *callbackInfo = nil;
            unsigned int rc = anecCompile(options, flags,
                ^(unsigned int status, NSDictionary *info) {
                    callbackCalled = YES;
                    callbackStatus = status;
                    callbackInfo = info.description;
                });
            unsigned long long size = 0;
            for (int attempt = 0; attempt < 300; ++attempt) {
                size = [[fm attributesOfItemAtPath:outPath error:nil] fileSize];
                if (size > 0) break;
                usleep(100 * 1000);
            }
            NSData *blob = [NSData dataWithContentsOfFile:outPath];
            NSString *text = blob.length
                ? [[NSString alloc] initWithData:blob
                    encoding:NSISOLatin1StringEncoding]
                : @"";
            BOOL bonded = [text containsString:@"--fdisable-bonded-networks=false"];
            BOOL nonbonded =
                [text containsString:@"--enable-nonbonded-networks=true"];
            [report appendFormat:
                @"target=%@ extra=%@ rc=%u cb_called=%d cb_status=%u "
                 "size=%llu bonded=%@ nonbonded=%@ info=%@\n",
                target, extra.count ? extra : @{}, rc, callbackCalled,
                callbackStatus, size, bonded ? @"Y" : @"n",
                nonbonded ? @"Y" : @"n", callbackInfo ?: @"<none>"];
            return size;
        };

        // `h18g` is not a recognized target on-device (rc=22 "Invalid target
        // name"), and the in-process compiler reports
        // `supports_bonded_networks=false` for h15g/h16g/h18, so bonded
        // procedures cannot be emitted here at all. The shipped H16 exploit
        // carriers are themselves `--fdisable-bonded-networks=true`
        // (single-flavor), i.e. two procedures were never required. The only
        // remaining size lever is the documented debug flag, which grows the
        // program by exactly one 0x4000 page (0x10000 -> 0x14000).
        NSArray<NSDictionary *> *variants = @[
            @{},
            @{@"CompileANEProgramForDebugging": @YES},
            @{@"CompileANEProgramForDebugging": @YES, @"DebugMask": @0xffffffff},
            @{@"DisableBondedNetworks": @NO},
            @{@"EnableNonbondedNetworks": @YES},
            @{@"DisableBondedNetworks": @NO, @"EnableBondedNetworks": @YES,
              @"EnableNonbondedNetworks": @YES},
        ];
        NSDictionary *winner = nil;
        unsigned long long winSize = 0;
        for (NSDictionary *extra in variants) {
            unsigned long long sz = compileTarget(@"h18", extra);
            if (sz > 0x10000 && sz > winSize) {
                winner = extra;
                winSize = sz;
            }
        }
        [report appendFormat:@"winner=%@\n",
            winner ? winner : @"<none>"];

        NSDictionary *chosen = winner ?: @{};
        for (NSString *target in targets) {
            if ([target isEqualToString:@"h18g"]) continue;
            compileTarget(target, chosen);
        }
        [report writeToFile:[outDir stringByAppendingPathComponent:
            @"ane-compile-report.txt"] atomically:YES
            encoding:NSUTF8StringEncoding error:nil];
        return 0;
    }
}

// Bring-up only: compile the 27-input wide seed graph
// (tools/model_building/h15_wide_seed.mil) directly with the on-device
// ANECompiler.framework (ANECCompile). The graph is the one the H15 read
// carrier is patched from: its z00..z15 ladder becomes the promotion run.
// Writes wide-<target>.hwx for the H15/H16 families and
// wide-compile-report.txt into `outDirPath`.
static NSString *const KRWWideSeedMIL =
    @"program(1.3)\n"
    @"[buildInfo = dict<string, string>({})]\n"
    @"{\n"
    @"  func main<ios18>(\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z00,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z01,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z02,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z03,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z04,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z05,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z06,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z07,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z08,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z09,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z10,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z11,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z12,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z13,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z14,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> z15,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> t0,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> m00,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> m01,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a00,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a01,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a02,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a03,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a04,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a05,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a06,\n"
    @"      tensor<fp16, [1, 1, 1, 1]> a07) {\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s00 = add(x = z00, y = z01)[name = string(\"s00\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s01 = add(x = s00, y = z02)[name = string(\"s01\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s02 = add(x = s01, y = z03)[name = string(\"s02\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s03 = add(x = s02, y = z04)[name = string(\"s03\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s04 = add(x = s03, y = z05)[name = string(\"s04\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s05 = add(x = s04, y = z06)[name = string(\"s05\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s06 = add(x = s05, y = z07)[name = string(\"s06\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s07 = add(x = s06, y = z08)[name = string(\"s07\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s08 = add(x = s07, y = z09)[name = string(\"s08\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s09 = add(x = s08, y = z10)[name = string(\"s09\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s10 = add(x = s09, y = z11)[name = string(\"s10\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s11 = add(x = s10, y = z12)[name = string(\"s11\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s12 = add(x = s11, y = z13)[name = string(\"s12\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s13 = add(x = s12, y = z14)[name = string(\"s13\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s14 = add(x = s13, y = z15)[name = string(\"s14\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s15 = add(x = s14, y = t0)[name = string(\"s15\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s16 = add(x = s15, y = m00)[name = string(\"s16\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s17 = add(x = s16, y = m01)[name = string(\"s17\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s18 = add(x = s17, y = a00)[name = string(\"s18\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s19 = add(x = s18, y = a01)[name = string(\"s19\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s20 = add(x = s19, y = a02)[name = string(\"s20\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s21 = add(x = s20, y = a03)[name = string(\"s21\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s22 = add(x = s21, y = a04)[name = string(\"s22\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s23 = add(x = s22, y = a05)[name = string(\"s23\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> s24 = add(x = s23, y = a06)[name = string(\"s24\")];\n"
    @"    tensor<fp16, [1, 1, 1, 1]> t1 = add(x = s24, y = a07)[name = string(\"t1\")];\n"
    @"  } -> (t1);\n"
    @"}\n";

int krw_ane_compile_wide_seed(const char *outDirPath) {
    @autoreleasepool {
        if (!outDirPath) return 1;
        NSString *outDir = [NSString stringWithUTF8String:outDirPath];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:outDir withIntermediateDirectories:YES
                       attributes:nil error:nil];

        NSString *seedPath =
            [outDir stringByAppendingPathComponent:@"wide_seed.mil"];
        NSError *writeError = nil;
        if (![KRWWideSeedMIL writeToFile:seedPath atomically:YES
                                encoding:NSUTF8StringEncoding
                                   error:&writeError]) {
            return 2;
        }

        NSMutableString *report = [NSMutableString string];
        [report appendFormat:@"seed=%@\n", seedPath];
        void *lib = dlopen(
            "/System/Library/PrivateFrameworks/ANECompiler.framework/ANECompiler",
            RTLD_LAZY | RTLD_LOCAL);
        [report appendFormat:@"dlopen=%s\n",
            lib ? "ok" : (dlerror() ?: "(null)")];
        if (!lib) {
            [report writeToFile:[outDir stringByAppendingPathComponent:
                @"wide-compile-report.txt"] atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            return 3;
        }
        typedef unsigned int (*ANECCompileFn)(
            NSDictionary *, NSDictionary *,
            void (^)(unsigned int, NSDictionary *));
        ANECCompileFn anecCompile =
            (ANECCompileFn)dlsym(lib, "ANECCompile");
        if (!anecCompile) {
            [report appendFormat:@"dlsym=%s\n", dlerror() ?: "(null)"];
            [report writeToFile:[outDir stringByAppendingPathComponent:
                @"wide-compile-report.txt"] atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
            return 3;
        }
        [report appendFormat:@"dlsym=ok\n"];

        NSString *inDir = [seedPath stringByDeletingLastPathComponent];
        if (![inDir hasSuffix:@"/"]) inDir = [inDir stringByAppendingString:@"/"];
        NSString *outDirPrefix = outDir;
        if (![outDirPrefix hasSuffix:@"/"]) {
            outDirPrefix = [outDirPrefix stringByAppendingString:@"/"];
        }
        NSDictionary *network = @{
            @"NetworkSourceFileName": @"wide_seed.mil",
            @"NetworkSourcePath": inDir,
        };
        NSArray<NSString *> *targets = @[@"h15g", @"h15", @"h16g", @"h16"];
        for (NSString *target in targets) {
            NSString *outName =
                [NSString stringWithFormat:@"wide-%@.hwx", target];
            NSString *outPath = [outDir stringByAppendingPathComponent:outName];
            [fm removeItemAtPath:outPath error:nil];
            NSDictionary *options = @{
                @"InputNetworks": @[ network ],
                @"OutputFilePath": outDirPrefix,
                @"OutputFileName": outName,
            };
            NSDictionary *flags = @{
                @"TargetArchitecture": target,
                @"UseExtendedMachoFormat": @YES,
            };
            __block unsigned int callbackStatus = 0;
            __block BOOL callbackCalled = NO;
            __block NSString *callbackInfo = nil;
            unsigned int rc = anecCompile(options, flags,
                ^(unsigned int status, NSDictionary *info) {
                    callbackCalled = YES;
                    callbackStatus = status;
                    callbackInfo = info.description;
                });
            unsigned long long size = 0;
            for (int attempt = 0; attempt < 300; ++attempt) {
                size = [[fm attributesOfItemAtPath:outPath error:nil] fileSize];
                if (size > 0) break;
                usleep(100 * 1000);
            }
            [report appendFormat:
                @"target=%@ rc=%u cb_called=%d cb_status=%u size=%llu\n",
                target, rc, callbackCalled, callbackStatus, size];
        }
        [report writeToFile:[outDir stringByAppendingPathComponent:
            @"wide-compile-report.txt"] atomically:YES
            encoding:NSUTF8StringEncoding error:nil];
        return 0;
    }
}
