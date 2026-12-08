#import "RLVirtualAccessoryTransport.h"
#import <dlfcn.h>
#import <errno.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <time.h>
#import <unistd.h>

static inline double RLVirtualMonotonicNow(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

@protocol RLACCTransportClient
- (NSString *)createConnectionWithType:(int)type andIdentifier:(NSString *)identifier;
- (NSString *)createEndpointWithTransportType:(int)type andProtocol:(int)protocol
                               andIdentifier:(NSString *)identifier
                           andDataOutHandler:(void (^)(NSString *, NSString *, NSData *))handler
                       forConnectionWithUUID:(NSString *)connection publishConnection:(BOOL)publish;
- (BOOL)publishConnectionWithUUID:(NSString *)connection;
- (BOOL)processIncomingData:(NSData *)data forEndpointWithUUID:(NSString *)endpoint;
- (BOOL)destroyEndpointWithUUID:(NSString *)endpoint;
- (BOOL)destroyConnectionWithUUID:(NSString *)connection;
@end

/// Which argument shape this OS build exposes for endpoint creation. CoreAccessories has
/// grown and shrunk this selector across releases; iOS 15 predates the trailing
/// `publishConnection:` flag on several builds.
typedef NS_ENUM(NSInteger, RLEndpointInvocation) {
    RLEndpointInvocationSixArguments = 0, // transport, protocol, id, handler, connectionUUID, publish
    RLEndpointInvocationFiveArguments,    // transport, protocol, id, handler, connectionUUID
    RLEndpointInvocationFourArguments,    // transport, protocol, id, handler
};

/// Candidate (ACCTransportType, ACCEndpointProtocol) pairs, ordered by likelihood. The raw
/// enum values are not stable across iOS releases, so instead of trusting one table we probe
/// and keep whichever pair actually round-trips a detection frame through accessoryd.
typedef struct {
    int transport;
    int protocol;
} RLTransportPair;

static const RLTransportPair kRLTransportPairs[] = {
    {5, 4}, // iOS 16+ generic transport / iAP2 (the values this app shipped against)
    {5, 0},
    {0, 4}, // USB transport / iAP2
    {0, 0},
    {1, 4}, // Bluetooth / iAP2
    {4, 4}, // virtual / iAP2
    {5, 3},
    {0, 3},
    {3, 4}, // wireless
    {2, 4}, // BLE
    {4, 0},
    {1, 0},
};
static const NSUInteger kRLTransportPairCount = sizeof(kRLTransportPairs) / sizeof(kRLTransportPairs[0]);

static NSString *const kRLCandidateDefaultsKey = @"dev.reloc.virtual.accessory.candidate.v2";

static dispatch_queue_t RLVirtualAccessoryLifecycleQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("dev.reloc.virtual-accessory.lifecycle", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

@interface RLVirtualAccessoryTransport () {
    id<RLACCTransportClient> _client;
    NSLock *_writeLock;
    atomic_int _bridgeFD;
    atomic_bool _closed;
    dispatch_group_t _pump;
    void (^_eventHandler)(NSString *, NSDictionary *);
    RLEndpointInvocation _endpointInvocation;
    BOOL _hasEndpointSelector;
    BOOL _hasPublishSelector;
    BOOL _hasProcessIncomingSelector;
    BOOL _hasDestroyEndpointSelector;
    BOOL _hasDestroyConnectionSelector;
    BOOL _hasCreateConnectionSelector;
}
@property(nonatomic, strong, readwrite) RLStreamSocket *socket;
@property(nonatomic, copy, readwrite) NSString *connectionUUID;
@property(nonatomic, copy, readwrite) NSString *endpointUUID;
@end

static NSString *RLVirtualLocalized(NSString *key) {
    NSString *pref = [[NSUserDefaults standardUserDefaults] stringForKey:@"reloc.language"];
    NSString *code = nil;
    if ([pref isEqualToString:@"en"]) {
        code = @"en";
    } else if ([pref isEqualToString:@"zh-Hans"]) {
        code = @"zh-Hans";
    } else if ([pref isEqualToString:@"zh-Hant"]) {
        code = @"zh-Hant";
    } else if ([pref isEqualToString:@"ja"]) {
        code = @"ja";
    } else if ([pref isEqualToString:@"ko"]) {
        code = @"ko";
    } else if ([pref isEqualToString:@"ar"]) {
        code = @"ar";
    } else {
        NSString *sys = NSBundle.mainBundle.preferredLocalizations.firstObject ?: NSLocale.preferredLanguages.firstObject ?: @"en";
        NSString *lower = sys.lowercaseString;
        if ([lower hasPrefix:@"zh"]) {
            if ([lower containsString:@"hant"] || [lower containsString:@"tw"] || [lower containsString:@"hk"] || [lower containsString:@"mo"]) {
                code = @"zh-Hant";
            } else {
                code = @"zh-Hans";
            }
        } else if ([lower hasPrefix:@"ja"]) {
            code = @"ja";
        } else if ([lower hasPrefix:@"ko"]) {
            code = @"ko";
        } else if ([lower hasPrefix:@"ar"]) {
            code = @"ar";
        } else {
            code = @"en";
        }
    }
    NSString *path = [NSBundle.mainBundle pathForResource:code ofType:@"lproj"];
    NSBundle *bundle = path ? [NSBundle bundleWithPath:path] : NSBundle.mainBundle;
    return [bundle localizedStringForKey:key value:nil table:nil];
}

static const NSInteger RLVirtualErrorCodeTransient = 1;
static const NSInteger RLVirtualErrorCodeIncompatible = 2;

static NSError *VirtualErrorWithCode(NSInteger code, NSString *detail) {
    return [NSError errorWithDomain:@"dev.reloc.virtual-accessory" code:code
                          userInfo:@{NSLocalizedDescriptionKey: detail}];
}

static NSError *VirtualError(NSString *detail) {
    return VirtualErrorWithCode(RLVirtualErrorCodeTransient, detail);
}

/// Validate each ABI before making calls into a version-specific private interface.
static BOOL HasSignature(id receiver, NSString *name, NSString *result, NSArray<NSString *> *arguments) {
    NSMethodSignature *signature = [receiver methodSignatureForSelector:NSSelectorFromString(name)];
    if (!signature || strcmp(signature.methodReturnType, result.UTF8String) ||
        signature.numberOfArguments != arguments.count + 2) return NO;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i].UTF8String)) return NO;
    }
    return YES;
}

/// Human-readable selector dump for the diagnostics log when no ABI variant matches.
static NSString *RLSelectorDump(id receiver) {
    if (!receiver) return @"<nil>";
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    Class cls = object_getClass(receiver);
    for (Class cursor = cls; cursor && cursor != [NSObject class]; cursor = class_getSuperclass(cursor)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        if (!methods) continue;
        for (unsigned int i = 0; i < count; i++) {
            [names addObject:NSStringFromSelector(method_getName(methods[i]))];
        }
        free(methods);
    }
    [names sortUsingSelector:@selector(compare:)];
    return [names componentsJoinedByString:@", "];
}

@implementation RLVirtualAccessoryTransport

- (instancetype)initWithEventHandler:(void (^ _Nullable)(NSString *, NSDictionary<NSString *, id> *))handler error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    atomic_init(&_bridgeFD, -1);
    atomic_init(&_closed, false);
    _writeLock = [NSLock new];
    _pump = dispatch_group_create();
    _eventHandler = [handler copy];
    _endpointInvocation = RLEndpointInvocationSixArguments;
    BOOL initialized = NO;
    if (error) *error = nil;
    @try {
        if (![self loadCoreAccessoriesWithError:error]) {
            return nil;
        }
        if (![self resolveClientABIWithError:error]) {
            return nil;
        }

        NSArray<NSValue *> *pairs = [self orderedTransportPairs];
        NSString *lastDetail = nil;
        NSError *lastError = nil;

        for (NSUInteger index = 0; index < pairs.count; index++) {
            RLTransportPair pair;
            [pairs[index] getValue:&pair];
            // First pass uses the shipped detection timeout; later passes are shorter so a
            // full discovery sweep on an unknown OS build still finishes in a few seconds.
            NSTimeInterval detectionTimeout = (index < 4) ? 1.2 : 0.55;
            NSString *detail = nil;
            if ([self attemptPair:pair detectionTimeout:detectionTimeout detail:&detail error:&lastError]) {
                [self rememberWinningPair:pair];
                [self emit:@"virtual_accessory_published" fields:@{
                    @"connection": self->_connectionUUID ?: @"",
                    @"endpoint": self->_endpointUUID ?: @"",
                    @"transport": @(pair.transport),
                    @"protocol": @(pair.protocol),
                    @"os": [[NSProcessInfo processInfo] operatingSystemVersionString] ?: @"",
                }];
                [self startPump];
                [self emit:@"virtual_accessory_detection_confirmed" fields:@{}];
                initialized = YES;
                return self;
            }
            lastDetail = detail ?: lastDetail;
            [self emit:@"virtual_accessory_probe_failed" fields:@{
                @"transport": @(pair.transport),
                @"protocol": @(pair.protocol),
                @"detail": detail ?: @"unknown",
            }];
        }

        if (error) {
            *error = lastError ?: VirtualErrorWithCode(RLVirtualErrorCodeIncompatible,
                [NSString stringWithFormat:RLVirtualLocalized(@"error.virtual.incompatible_abi"), lastDetail ?: @"createEndpoint"]);
        }
        return nil;
    } @catch (NSException *exception) {
        if (error) *error = VirtualError(exception.reason ?: exception.name);
        return nil;
    } @finally {
        // A failed initializer still releases every endpoint and descriptor it acquired.
        // Successful instances retain an open socket until close/dealloc.
        if (!initialized) [self close];
    }
}

// MARK: - Framework + ABI resolution

- (BOOL)loadCoreAccessoriesWithError:(NSError **)error {
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *paths = @[
            @"/System/Library/PrivateFrameworks/CoreAccessories.framework/CoreAccessories",
            @"/System/Library/PrivateFrameworks/AccessoryTransport.framework/AccessoryTransport",
            @"/System/Library/PrivateFrameworks/AccessoryNavigation.framework/AccessoryNavigation",
        ];
        for (NSString *path in paths) {
            framework = dlopen(path.UTF8String, RTLD_NOW | RTLD_LOCAL);
            if (framework) break;
        }
    });
    if (!framework) {
        if (error) *error = VirtualErrorWithCode(RLVirtualErrorCodeIncompatible, RLVirtualLocalized(@"error.virtual.no_framework"));
        return NO;
    }
    Class cls = NSClassFromString(@"ACCTransportClient");
    if (!HasSignature(cls, @"sharedClient", @"@", @[])) {
        if (error) *error = VirtualErrorWithCode(RLVirtualErrorCodeIncompatible, RLVirtualLocalized(@"error.virtual.no_client"));
        return NO;
    }
    _client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
    if (!_client) {
        if (error) *error = VirtualErrorWithCode(RLVirtualErrorCodeIncompatible, RLVirtualLocalized(@"error.virtual.no_client"));
        return NO;
    }
    return YES;
}

/// Resolves every selector once, recording which endpoint-creation shape this OS speaks.
- (BOOL)resolveClientABIWithError:(NSError **)error {
    _hasCreateConnectionSelector = HasSignature(_client, @"createConnectionWithType:andIdentifier:", @"@", @[@"i", @"@"]);
    if (!_hasCreateConnectionSelector) {
        NSString *dump = RLSelectorDump(_client);
        if (error) {
            *error = VirtualErrorWithCode(RLVirtualErrorCodeIncompatible,
                [NSString stringWithFormat:@"%@ %@", RLVirtualLocalized(@"error.virtual.incompatible_abi"), dump]);
        }
        return NO;
    }

    _hasPublishSelector = HasSignature(_client, @"publishConnectionWithUUID:", @"B", @[@"@"]);
    _hasProcessIncomingSelector = HasSignature(_client, @"processIncomingData:forEndpointWithUUID:", @"B", @[@"@", @"@"]);
    _hasDestroyEndpointSelector = HasSignature(_client, @"destroyEndpointWithUUID:", @"B", @[@"@"]);
    _hasDestroyConnectionSelector = HasSignature(_client, @"destroyConnectionWithUUID:", @"B", @[@"@"]);

    if (HasSignature(_client,
                     @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:",
                     @"@", @[@"i", @"i", @"@", @"@?", @"@", @"B"])) {
        _endpointInvocation = RLEndpointInvocationSixArguments;
        _hasEndpointSelector = YES;
    } else if (HasSignature(_client,
                            @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:",
                            @"@", @[@"i", @"i", @"@", @"@?", @"@"])) {
        _endpointInvocation = RLEndpointInvocationFiveArguments;
        _hasEndpointSelector = YES;
    } else if (HasSignature(_client,
                            @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:",
                            @"@", @[@"i", @"i", @"@", @"@?"])) {
        _endpointInvocation = RLEndpointInvocationFourArguments;
        _hasEndpointSelector = YES;
    } else {
        _hasEndpointSelector = NO;
        NSString *dump = RLSelectorDump(_client);
        if (error) {
            *error = VirtualErrorWithCode(RLVirtualErrorCodeIncompatible,
                [NSString stringWithFormat:RLVirtualLocalized(@"error.virtual.incompatible_abi"), dump]);
        }
        return NO;
    }

    if (!_hasProcessIncomingSelector) {
        NSString *dump = RLSelectorDump(_client);
        if (error) {
            *error = VirtualErrorWithCode(RLVirtualErrorCodeIncompatible,
                [NSString stringWithFormat:RLVirtualLocalized(@"error.virtual.incompatible_abi"), dump]);
        }
        return NO;
    }
    return YES;
}

- (NSString *)candidateCacheKey {
    NSString *os = [[NSProcessInfo processInfo] operatingSystemVersionString] ?: @"";
    return [kRLCandidateDefaultsKey stringByAppendingFormat:@".%@", os];
}

- (void)rememberWinningPair:(RLTransportPair)pair {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:@[@(pair.transport), @(pair.protocol)] forKey:[self candidateCacheKey]];
    [defaults synchronize];
}

/// Cached winner first (instant start on subsequent launches), then the built-in matrix.
- (NSArray<NSValue *> *)orderedTransportPairs {
    NSMutableArray<NSValue *> *ordered = [NSMutableArray arrayWithCapacity:kRLTransportPairCount];
    NSArray *cached = [[NSUserDefaults standardUserDefaults] arrayForKey:[self candidateCacheKey]];
    BOOL haveCached = NO;
    if (cached.count == 2) {
        RLTransportPair pair = {[cached[0] intValue], [cached[1] intValue]};
        [ordered addObject:[NSValue valueWithBytes:&pair objCType:@encode(RLTransportPair)]];
        haveCached = YES;
    }
    for (NSUInteger i = 0; i < kRLTransportPairCount; i++) {
        RLTransportPair pair = kRLTransportPairs[i];
        if (haveCached) {
            NSValue *first = ordered.firstObject;
            RLTransportPair cachedPair;
            [first getValue:&cachedPair];
            if (cachedPair.transport == pair.transport && cachedPair.protocol == pair.protocol) {
                continue;
            }
        }
        [ordered addObject:[NSValue valueWithBytes:&pair objCType:@encode(RLTransportPair)]];
    }
    return ordered;
}

// MARK: - Candidate probing

- (BOOL)attemptPair:(RLTransportPair)pair
   detectionTimeout:(NSTimeInterval)detectionTimeout
             detail:(NSString **)detail
              error:(NSError **)error {
    if (!_hasCreateConnectionSelector || !_hasEndpointSelector) {
        if (detail) *detail = @"missing endpoint selector";
        return NO;
    }
    NSString *identifier = [@"dev.reloc.virtual." stringByAppendingString:NSUUID.UUID.UUIDString];
    __block NSString *connectionUUID = nil;
    __block NSString *endpointUUID = nil;
    __block BOOL confirmed = NO;
    __block NSString *failureDetail = nil;

    __weak typeof(self) weakSelf = self;
    // Serialize CoreAccessories create/publish strictly behind any previous transport teardown.
    dispatch_sync(RLVirtualAccessoryLifecycleQueue(), ^{
        @try {
            connectionUUID = [self->_client createConnectionWithType:pair.transport andIdentifier:identifier];
            if (!connectionUUID) {
                failureDetail = [NSString stringWithFormat:@"createConnection(type=%d) returned nil", pair.transport];
                return;
            }

            int fds[2];
            if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
                failureDetail = [NSString stringWithFormat:@"socketpair failed: %s", strerror(errno)];
                [self destroyConnectionUUID:connectionUUID];
                connectionUUID = nil;
                return;
            }
            int noSigPipe = 1;
            int sockBufSize = 65536;
            struct timeval timeout = {.tv_sec = 1, .tv_usec = 500000};
            setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
            setsockopt(fds[1], SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
            setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &sockBufSize, sizeof(sockBufSize));
            setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &sockBufSize, sizeof(sockBufSize));
            setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &sockBufSize, sizeof(sockBufSize));
            setsockopt(fds[0], SOL_SOCKET, SO_RCVBUF, &sockBufSize, sizeof(sockBufSize));

            // Route accessoryd's output into this candidate's bridge descriptor.
            atomic_store(&self->_bridgeFD, fds[1]);

            void (^dataOut)(NSString *, NSString *, NSData *) = ^(NSString *connection, NSString *endpoint, NSData *data) {
                [weakSelf receiveData:data];
            };

            switch (self->_endpointInvocation) {
                case RLEndpointInvocationSixArguments:
                    endpointUUID = ((id (*)(id, SEL, int, int, NSString *, void (^)(NSString *, NSString *, NSData *), NSString *, BOOL))objc_msgSend)(
                        self->_client,
                        NSSelectorFromString(@"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:"),
                        pair.transport, pair.protocol, identifier, dataOut, connectionUUID, YES);
                    break;
                case RLEndpointInvocationFiveArguments:
                    endpointUUID = ((id (*)(id, SEL, int, int, NSString *, void (^)(NSString *, NSString *, NSData *), NSString *))objc_msgSend)(
                        self->_client,
                        NSSelectorFromString(@"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:"),
                        pair.transport, pair.protocol, identifier, dataOut, connectionUUID);
                    break;
                case RLEndpointInvocationFourArguments:
                    endpointUUID = ((id (*)(id, SEL, int, int, NSString *, void (^)(NSString *, NSString *, NSData *)))objc_msgSend)(
                        self->_client,
                        NSSelectorFromString(@"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:"),
                        pair.transport, pair.protocol, identifier, dataOut);
                    break;
            }

            if (!endpointUUID) {
                failureDetail = [NSString stringWithFormat:@"createEndpoint(transport=%d, protocol=%d) returned nil", pair.transport, pair.protocol];
                atomic_store(&self->_bridgeFD, -1);
                close(fds[0]);
                close(fds[1]);
                [self destroyConnectionUUID:connectionUUID];
                connectionUUID = nil;
                return;
            }

            BOOL published = YES;
            if (self->_hasPublishSelector) {
                published = [self->_client publishConnectionWithUUID:connectionUUID];
            }

            RLStreamSocket *probeSocket = [[RLStreamSocket alloc] initWithFileDescriptor:fds[0]];
            confirmed = [self performDetectionOnSocket:probeSocket timeout:detectionTimeout];
            if (confirmed) {
                self.socket = probeSocket;
                self.connectionUUID = connectionUUID;
                self.endpointUUID = endpointUUID;
                return;
            }

            failureDetail = published
                ? @"detection frame not echoed"
                : @"publishConnection returned NO and detection frame not echoed";
            atomic_store(&self->_bridgeFD, -1);
            [probeSocket close];
            close(fds[1]);
            [self destroyEndpointUUID:endpointUUID];
            [self destroyConnectionUUID:connectionUUID];
            endpointUUID = nil;
            connectionUUID = nil;
        } @catch (NSException *exception) {
            failureDetail = exception.reason ?: exception.name;
        }
    });

    if (!confirmed) {
        if (detail) *detail = failureDetail ?: @"unknown";
        if (error) *error = VirtualError(failureDetail ?: @"unknown");
        return NO;
    }
    return YES;
}

- (BOOL)performDetectionOnSocket:(RLStreamSocket *)probeSocket timeout:(NSTimeInterval)timeout {
    const uint8_t detectionBytes[] = {0xff, 0x55, 0x02, 0x00, 0xee, 0x10};
    NSData *detection = [NSData dataWithBytes:detectionBytes length:sizeof(detectionBytes)];
    NSError *writeError = nil;
    if (![probeSocket writeData:detection timeout:1.0 error:&writeError]) {
        return NO;
    }
    BOOL timedOut = NO;
    NSError *readError = nil;
    NSData *echo = [probeSocket readExactLength:detection.length timeout:timeout timedOut:&timedOut error:&readError];
    return [echo isEqualToData:detection];
}

- (void)destroyEndpointUUID:(NSString *)endpoint {
    if (!endpoint || !_hasDestroyEndpointSelector) return;
    @try {
        [_client destroyEndpointWithUUID:endpoint];
    } @catch (NSException *exception) {
        [self emit:@"virtual_accessory_cleanup_error" fields:@{@"detail": exception.reason ?: exception.name}];
    }
}

- (void)destroyConnectionUUID:(NSString *)connection {
    if (!connection || !_hasDestroyConnectionSelector) return;
    @try {
        [_client destroyConnectionWithUUID:connection];
    } @catch (NSException *exception) {
        [self emit:@"virtual_accessory_cleanup_error" fields:@{@"detail": exception.reason ?: exception.name}];
    }
}

- (void)startPump {
    int pumpFD = atomic_load(&_bridgeFD);
    if (pumpFD < 0) return;
    __weak typeof(self) weakSelf = self;
    dispatch_group_async(_pump, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint8_t bytes[8192];
        for (;;) {
            RLVirtualAccessoryTransport *precheck = weakSelf;
            if (!precheck || atomic_load(&precheck->_closed)) break;
            ssize_t count = recv(pumpFD, bytes, sizeof(bytes), 0);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            @autoreleasepool {
                RLVirtualAccessoryTransport *transport = weakSelf;
                if (!transport || atomic_load(&transport->_closed)) break;
                if (![transport forwardData:[NSData dataWithBytes:bytes length:(NSUInteger)count]]) break;
            }
        }
    });
}

// MARK: - Data path

- (void)emit:(NSString *)event fields:(NSDictionary *)fields {
    if (_eventHandler) _eventHandler(event, fields);
}

- (BOOL)forwardData:(NSData *)data {
    if (atomic_load(&_closed)) return NO;
    BOOL accepted = [_client processIncomingData:data forEndpointWithUUID:_endpointUUID];
    if (!accepted) {
        [self emit:@"virtual_accessory_input_rejected" fields:@{}];
        [_socket close];
    }
    return accepted;
}

- (void)receiveData:(NSData *)data {
    if (![data isKindOfClass:NSData.class] || data.length == 0) return;
    if (atomic_load(&_closed)) return;
    [_writeLock lock];
    BOOL failed = NO;
    int fd = atomic_load(&_bridgeFD);
    if (!atomic_load(&_closed) && fd >= 0) {
        const uint8_t *bytes = data.bytes;
        NSUInteger offset = 0;
        double deadline = RLVirtualMonotonicNow() + 1.5;
        while (offset < data.length && !atomic_load(&_closed)) {
            ssize_t count = send(fd, bytes + offset, data.length - offset, 0);
            if (count > 0) {
                offset += (NSUInteger)count;
                continue;
            }
            if (count < 0 && errno == EINTR) continue;
            if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                if (RLVirtualMonotonicNow() < deadline) continue;
            }
            failed = YES;
            break;
        }
    }
    [_writeLock unlock];
    if (failed && !atomic_load(&_closed)) {
        [self emit:@"virtual_accessory_output_failed" fields:@{}];
        [_socket close];
    }
}

- (void)close {
    bool expected = false;
    if (!atomic_compare_exchange_strong(&_closed, &expected, true)) {
        return;
    }
    int fd = atomic_exchange(&_bridgeFD, -1);
    [_socket close];
    if (fd >= 0) shutdown(fd, SHUT_RDWR);

    // Serialize teardown on the shared CoreAccessories lifecycle queue so any subsequent
    // reconnect waits until this endpoint & connection are fully removed. Defer close(fd)
    // to dispatch_group_notify so pumpFD is never closed while the pump block can still touch it.
    id<RLACCTransportClient> client = _client;
    NSString *endpoint = _endpointUUID;
    NSString *connection = _connectionUUID;
    dispatch_group_t pump = _pump;
    NSLock *writeLock = _writeLock;
    void (^handler)(NSString *, NSDictionary *) = _eventHandler;
    BOOL hasCoreAccessoriesResources = (endpoint != nil || connection != nil);
    dispatch_async(RLVirtualAccessoryLifecycleQueue(), ^{
        if (hasCoreAccessoriesResources) {
            @try {
                BOOL endpointRemoved = NO;
                @try {
                    endpointRemoved = !endpoint || [client destroyEndpointWithUUID:endpoint];
                } @finally {
                    BOOL connectionRemoved = !connection || [client destroyConnectionWithUUID:connection];
                    if (handler) handler(@"virtual_accessory_closed", @{@"endpoint_removed": @(endpointRemoved), @"connection_removed": @(connectionRemoved)});
                }
            } @catch (NSException *exception) {
                if (handler) handler(@"virtual_accessory_cleanup_error", @{@"detail": exception.reason ?: exception.name});
            }
        }
        if (fd >= 0) {
            dispatch_group_notify(pump, RLVirtualAccessoryLifecycleQueue(), ^{
                // Ensure any in-flight receiveData: write has exited before closing fd.
                [writeLock lock];
                [writeLock unlock];
                close(fd);
            });
        }
    });
}

- (void)dealloc { [self close]; }
@end
