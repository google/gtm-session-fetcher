/* Copyright 2014 Google Inc. All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import <TargetConditionals.h>

#if !TARGET_OS_WATCH

#if !defined(__has_feature) || !__has_feature(objc_arc)
#error "This file requires ARC support."
#endif

#import "FetcherNotificationsCounter.h"
#import "GTMSessionFetcherFetchingTest.h"
#import "SubstituteUIApplication.h"

static bool IsCurrentProcessBeingDebugged(void);

static NSString *const kGoodBearerValue = @"Bearer good";
static NSString *const kExpiredBearerValue = @"Bearer expired";

// The test file available in the Tests/Data folder.
NSString *const kGTMGettysburgFileName = @"gettysburgaddress.txt";

// Helper macro to create fetcher start/stop notification expectations. These use alloc/init
// directly to prevent them being waited for by wait helper methods on XCTestCase.
#define CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(START_COUNT, STOP_COUNT)                     \
  XCTestExpectation *fetcherStartedExpectation__ =                                               \
      [[XCTNSNotificationExpectation alloc] initWithName:kGTMSessionFetcherStartedNotification]; \
  XCTestExpectation *fetcherStoppedExpectation__ =                                               \
      [[XCTNSNotificationExpectation alloc] initWithName:kGTMSessionFetcherStoppedNotification]; \
  fetcherStartedExpectation__.expectedFulfillmentCount = (START_COUNT);                          \
  fetcherStartedExpectation__.assertForOverFulfill = YES;                                        \
  fetcherStoppedExpectation__.expectedFulfillmentCount = (STOP_COUNT);                           \
  fetcherStoppedExpectation__.assertForOverFulfill = YES;

// Helper macro to wait on the notification expectations created by the CREATE_START_STOP macro.
// Using -[XCTestCase waitForExpectations...] methods will NOT wait for them.
#define WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS()                                   \
  [self waitForExpectations:@[ fetcherStartedExpectation__, fetcherStoppedExpectation__ ] \
                    timeout:10.0];

@interface GTMSessionFetcher (ExposedForTesting)
+ (nullable NSURL *)redirectURLWithOriginalRequestURL:(nullable NSURL *)originalRequestURL
                                   redirectRequestURL:(nullable NSURL *)redirectRequestURL;
+ (BOOL)isSameOriginWithOriginalURL:(nullable NSURL *)originalURL
                        redirectURL:(nullable NSURL *)redirectURL;
- (NSString *)createSessionIdentifierWithMetadata:(NSDictionary *)metadata;
- (BOOL)userStoppedFetching;
- (void)setDownloadedData:(nullable NSData *)data;
@end

@interface TestIdentifierMetadataFecher : GTMSessionFetcher
@property(strong, nullable) NSDictionary *testIdentifierMetadata;
@end

@implementation TestIdentifierMetadataFecher
- (nullable NSDictionary *)sessionIdentifierMetadataUnsynchronized {
  return self.testIdentifierMetadata;
}
@end

// NSMutableData subclass that throws NSMallocException on appendData: after a configurable number
// of successful appends, simulating Foundation buffer-growth failure under memory pressure.
@interface TestThrowingMutableData : NSMutableData
@property(nonatomic, assign) NSUInteger successfulAppendsBeforeThrow;
@end

@implementation TestThrowingMutableData {
  NSMutableData *_backingData;
  NSUInteger _appendCount;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _backingData = [[NSMutableData alloc] init];
  }
  return self;
}

- (NSUInteger)length {
  return _backingData.length;
}

- (const void *)bytes {
  return _backingData.bytes;
}

- (void *)mutableBytes {
  return _backingData.mutableBytes;
}

- (void)setLength:(NSUInteger)length {
  [_backingData setLength:length];
}

- (void)appendData:(NSData *)other {
  if (_appendCount >= _successfulAppendsBeforeThrow) {
    [NSException raise:NSMallocException format:@"Failed to grow buffer"];
  }
  _appendCount++;
  [_backingData appendData:other];
}

- (id)mutableCopyWithZone:(nullable NSZone *)zone {
  TestThrowingMutableData *copy = [[[self class] allocWithZone:zone] init];
  if (copy) {
    [copy->_backingData setData:_backingData];
    copy->_successfulAppendsBeforeThrow = _successfulAppendsBeforeThrow;
    copy->_appendCount = _appendCount;
  }
  return copy;
}

@end

// NSProxy wrapping a real NSURLSessionDataTask so unoverridden NSURLSessionTask /
// NSURLSessionDataTask selectors and class checks forward to a real Foundation task.
@interface TestCancellableDataTaskProxy : NSProxy
@property(nonatomic, strong, nullable) NSURLResponse *overrideResponse;
@property(nonatomic, assign) BOOL simulateCompletedState;
@property(nonatomic, assign, readonly) NSUInteger cancelCount;
@property(nonatomic, copy, nullable) void (^onCancel)(void);
+ (instancetype)proxyForDataTask:(NSURLSessionDataTask *)dataTask;
@end

@implementation TestCancellableDataTaskProxy {
  NSURLSessionDataTask *_dataTask;
}

+ (instancetype)proxyForDataTask:(NSURLSessionDataTask *)dataTask {
  TestCancellableDataTaskProxy *proxy = [self alloc];
  proxy->_dataTask = dataTask;
  return proxy;
}

- (nullable NSURLResponse *)response {
  return _overrideResponse ?: _dataTask.response;
}

- (NSURLSessionTaskState)state {
  return _simulateCompletedState ? NSURLSessionTaskStateCompleted : _dataTask.state;
}

- (void)cancel {
  _cancelCount++;
  if (_onCancel) {
    _onCancel();
  }
  [_dataTask cancel];
}

- (BOOL)isKindOfClass:(Class)aClass {
  return [_dataTask isKindOfClass:aClass];
}

- (BOOL)respondsToSelector:(SEL)aSelector {
  return [_dataTask respondsToSelector:aSelector];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
  [invocation invokeWithTarget:_dataTask];
}

- (nullable NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
  return [_dataTask methodSignatureForSelector:sel];
}

@end

// Base class for fetcher and chunked upload tests.
@implementation GTMSessionFetcherBaseTest

#if GTM_BACKGROUND_TASK_FETCHING

+ (void)setUp {
  SubstituteUIApplication *app = [[SubstituteUIApplication alloc] init];
  [GTMSessionFetcher setSubstituteUIApplication:app];

  [super setUp];
}

+ (void)tearDown {
  [GTMSessionFetcher setSubstituteUIApplication:nil];

  [super tearDown];
}

#endif  // GTM_BACKGROUND_TASK_FETCHING

- (void)setUp {
  // The wrong-fetch test can take >10s to pass.
  //
  // During debugging of the unit tests, we want to avoid timeouts.
  _timeoutInterval = IsCurrentProcessBeingDebugged() ? 3600.0 : 30.0;

  // For tests that create fetchers without a fetcher service, _fetcherService will
  // be set to nil by the test.
  _fetcherService = [[GTMSessionFetcherService alloc] init];
  _fetcherService.userAgentProvider =
      [[GTMUserAgentStringProvider alloc] initWithUserAgentString:@"GTMSessionFetcher"];

  _testServer = [[GTMSessionFetcherTestServer alloc] init];
  _isServerRunning = (_testServer != nil);
  XCTAssertTrue(_isServerRunning,
                @">>> http test server failed to launch; skipping fetcher tests\n");

  [super setUp];
}

- (void)tearDown {
  _testServer = nil;
  _isServerRunning = NO;

  [_fetcherService stopAllFetchers];
  _fetcherService = nil;

  [[GTMSessionFetcher staticCookieStorage] removeAllCookies];

  [super tearDown];
}

#pragma mark -

- (NSData *)gettysburgAddress {
  return [_testServer documentDataAtPath:kGTMGettysburgFileName];
}

- (NSURL *)temporaryFileURLWithBaseName:(NSString *)baseName {
  static int counter = 0;
  NSString *fileName =
      [NSString stringWithFormat:@"GTMFetcherTest_%@_%@_%d", baseName, [NSDate date], ++counter];
  NSURL *tempURL = [NSURL fileURLWithPath:NSTemporaryDirectory()];
  NSURL *fileURL = [tempURL URLByAppendingPathComponent:fileName];
  return fileURL;
}

- (void)removeTemporaryFileURL:(NSURL *)url {
  NSError *fileError;
  [[NSFileManager defaultManager] removeItemAtURL:url error:&fileError];
  XCTAssertNil(fileError);
}

- (NSString *)localURLStringToTestFileName:(NSString *)name {
  NSString *localURLString = [[_testServer localURLForFile:name] absoluteString];
  return localURLString;
}

- (NSString *)localURLStringToTestFileName:(NSString *)name parameters:(NSDictionary *)params {
  NSString *localURLString = [[_testServer localURLForFile:name parameters:params] absoluteString];
  return localURLString;
}

- (NSMutableURLRequest *)requestWithURLString:(NSString *)urlString {
  NSURL *url = [NSURL URLWithString:urlString];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                     cachePolicy:NSURLRequestReloadIgnoringCacheData
                                                 timeoutInterval:_timeoutInterval];
  XCTAssertNotNil(req);
  return req;
}

- (void)assertCallbacksReleasedForFetcher:(GTMSessionFetcher *)fetcher {
  // Because the sessionDelegateQueue no longer defaults to the main queue, there is a race
  // condition when asserting the release of all fetcher callback blocks, which will usually
  // occur on the sessionDelegateQueue and may not have finished running. Bounce through the
  // delegate queue to ensure any operation currently running there has had a chance to release
  // the callbacks before making the test assertions.
  //
  // This is not a race condition for production, only the tests, which are asserting they are
  // nil after the fetch has completed.
  NSOperationQueue *queue = fetcher.sessionDelegateQueue;
  if (queue) {
    XCTestExpectation *expectation = [self expectationWithDescription:@"delegate queue op"];
    [queue addOperationWithBlock:^{
      // With the execution of this block, the session delegate queue will have completed the
      // post-dispatch operation that might trigger arriving at these assertions.
      [expectation fulfill];
    }];
    // The expectation should complete almost immediately.
    [self waitForExpectations:@[ expectation ] timeout:1.0];
  }

  XCTAssertNil(fetcher.completionHandler);
  XCTAssertNil(fetcher.configurationBlock);
  XCTAssertNil(fetcher.didReceiveResponseBlock);
  XCTAssertNil(fetcher.willRedirectBlock);
  XCTAssertNil(fetcher.accumulateDataBlock);
  XCTAssertNil(fetcher.sendProgressBlock);
  XCTAssertNil(fetcher.receivedProgressBlock);
  XCTAssertNil(fetcher.downloadProgressBlock);
  XCTAssertNil(fetcher.willCacheURLResponseBlock);
  XCTAssertNil(fetcher.retryBlock);
  XCTAssertNil(fetcher.metricsCollectionBlock);
  XCTAssertNil(fetcher.testBlock);

  if ([fetcher isKindOfClass:[GTMSessionUploadFetcher class]]) {
    XCTAssertNil(((GTMSessionUploadFetcher *)fetcher).delegateCallbackQueue);
    XCTAssertNil(((GTMSessionUploadFetcher *)fetcher).delegateCompletionHandler);
    XCTAssertNil(((GTMSessionUploadFetcher *)fetcher).uploadDataProvider);
  }
}

- (NSString *)currentTestName {
  NSInvocation *currentTestInvocation = self.invocation;
  NSString *testCaseName = NSStringFromSelector(currentTestInvocation.selector);
  return testCaseName;
}

- (GTMSessionFetcher *)fetcherWithURLString:(NSString *)urlString {
  NSURLRequest *request = [self requestWithURLString:urlString];
  GTMSessionFetcher *fetcher;
  if (_fetcherService) {
    fetcher = [_fetcherService fetcherWithRequest:request];
  } else {
    fetcher = [GTMSessionFetcher fetcherWithRequest:request];
  }
  XCTAssertNotNil(fetcher);
  fetcher.allowLocalhostRequest = YES;
  fetcher.allowedInsecureSchemes = @[ @"http" ];
  fetcher.comment = [self currentTestName];
  return fetcher;
}

- (GTMSessionFetcher *)fetcherWithURL:(NSURL *)url {
  return [self fetcherWithURLString:url.absoluteString];
}

// Utility method for making a fetcher to test for retries.
- (GTMSessionFetcher *)fetcherForRetryWithURLString:(NSString *)urlString
                                         retryBlock:(GTMSessionFetcherRetryBlock)retryBlock
                                   maxRetryInterval:(NSTimeInterval)maxRetryInterval
                                           userData:(id)userData {
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:urlString];

  fetcher.retryEnabled = YES;
  fetcher.retryBlock = retryBlock;
  fetcher.maxRetryInterval = maxRetryInterval;
  fetcher.userData = userData;

  // We force a minimum retry interval for unit testing; otherwise,
  // we'd have no idea how many retries will occur before the max
  // retry interval occurs, since the minimum would be random
  [fetcher setMinRetryInterval:1.0];
  return fetcher;
}

- (void)waitForBackgroundTaskEndedNotifications:(FetcherNotificationsCounter *)fnctr {
#if GTM_BACKGROUND_TASK_FETCHING
  // The callback group does not include the main thread dispatch of notifications, so
  // we need to explicitly wait for those.
  NSMutableArray *remainingNotificationObjects = [fnctr.backgroundTasksStarted mutableCopy];
  [remainingNotificationObjects removeObjectsInArray:fnctr.backgroundTasksEnded];
  if (remainingNotificationObjects.count == 0) return;

  NSMutableArray *expectations NS_VALID_UNTIL_END_OF_SCOPE = [NSMutableArray array];
  for (id obj in remainingNotificationObjects) {
    [expectations addObject:[self expectationForNotification:kSubUIAppBackgroundTaskEnded
                                                      object:obj
                                                     handler:nil]];
  }
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
#endif
}

@end

@interface GTMSessionFetcherFetchingTest : GTMSessionFetcherBaseTest
@end

@implementation GTMSessionFetcherFetchingTest

#pragma mark - SessionUserInfo Tests

- (void)testSetSessionUserInfo {
  GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURLString:@"file://not_needed"];

  @try {
    NSDictionary *dict = @{@1 : @"invalid non string key"};
    fetcher.sessionUserInfo = dict;
    XCTFail(@"Shouldn't get here");
  } @catch (NSException *exception) {
    XCTAssertEqualObjects(exception.name, NSInvalidArgumentException);
    XCTAssertEqualObjects(exception.reason, @"sessionUserInfo keys must be NSStrings: 1");
  }
  XCTAssertNil(fetcher.sessionUserInfo);

  // Key with a leading underscore
  @try {
    fetcher.sessionUserInfo = @{@"_invalidUnderscore" : @"value"};
    XCTFail(@"Shouldn't get here");
  } @catch (NSException *exception) {
    XCTAssertEqualObjects(exception.name, NSInvalidArgumentException);
    XCTAssertEqualObjects(exception.reason, @"sessionUserInfo keys starting with an underscore are "
                                            @"reserved for the library: _invalidUnderscore");
  }
  XCTAssertNil(fetcher.sessionUserInfo);

  @try {
    NSDictionary *dict = @{@"InvalidNonStringValue" : @1};
    fetcher.sessionUserInfo = dict;
    XCTFail(@"Shouldn't get here");
  } @catch (NSException *exception) {
    XCTAssertEqualObjects(exception.name, NSInvalidArgumentException);
    XCTAssertEqualObjects(exception.reason,
                          @"Values in sessionUserInfo must be NSStrings: InvalidNonStringValue: 1");
  }
  XCTAssertNil(fetcher.sessionUserInfo);

  NSDictionary *validDict = @{@"key" : @"value"};
  @try {
    fetcher.sessionUserInfo = validDict;
  } @catch (NSException *exception) {
    XCTFail(@"Shouldn't have gotten here: %@", exception);
  }
  XCTAssertEqualObjects(fetcher.sessionUserInfo, validDict);
  XCTAssertTrue(fetcher.sessionUserInfo == validDict);  // Ptr equality, property is strong.
}

- (void)testCreateSessionIdentifierWithMetadata {
  // Since `sessionUserInfo` is a `strong` property, the value can be modified after being set
  // and thus `createSessionIdentifierWithMetadata:` has to deal with late arriving invalide
  // values. Everything else should get encoded into the identifier.

  GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURLString:@"file://not_needed"];
  NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithObject:@"GoodValue"
                                                                 forKey:@"GoodKey"];
  fetcher.sessionUserInfo = dict;

  // Values that make it through end up in the identifier
  NSString *identifier = [fetcher createSessionIdentifierWithMetadata:nil];
  XCTAssertTrue([identifier containsString:@"{\"GoodKey\":\"GoodValue\"}"], @"%@", identifier);

  [dict removeAllObjects];
  fetcher = [GTMSessionFetcher fetcherWithURLString:@"file://not_needed"];
  fetcher.sessionUserInfo = dict;
  [dict setObject:@"NonStringKey" forKey:@2];
  identifier = [fetcher createSessionIdentifierWithMetadata:nil];
  XCTAssertFalse([identifier containsString:@"NonStringKey"], @"%@", identifier);
  XCTAssertTrue(fetcher.sessionUserInfo == dict);  // Ptr compared, dict still set.

  [dict removeAllObjects];
  fetcher = [GTMSessionFetcher fetcherWithURLString:@"file://not_needed"];
  fetcher.sessionUserInfo = dict;
  [dict setObject:@"KeysCantHaveLeadingUnderscore" forKey:@"_InvalidKey"];
  identifier = [fetcher createSessionIdentifierWithMetadata:nil];
  XCTAssertFalse([identifier containsString:@"InvalidKey"], @"%@", identifier);
  XCTAssertFalse([identifier containsString:@"KeysCantHaveLeadingUnderscore"], @"%@", identifier);
  XCTAssertTrue(fetcher.sessionUserInfo == dict);  // Ptr compared, dict still set.

  [dict removeAllObjects];
  fetcher = [GTMSessionFetcher fetcherWithURLString:@"file://not_needed"];
  fetcher.sessionUserInfo = dict;
  [dict setObject:@1 forKey:@"ValuesMustBeStrings"];
  identifier = [fetcher createSessionIdentifierWithMetadata:nil];
  XCTAssertFalse([identifier containsString:@"ValuesMustBeStrings"], @"%@", identifier);
  XCTAssertTrue(fetcher.sessionUserInfo == dict);  // Ptr compared, dict still set.
}

- (void)testSessionUserInfoFromSessionIdentifierMetadata {
  NSDictionary *expected = @{@"GoodKey" : @"GoodValue"};
  NSMutableDictionary *dict = [expected mutableCopy];

  TestIdentifierMetadataFecher *fetcher =
      [TestIdentifierMetadataFecher fetcherWithURLString:@"file://not_needed"];
  fetcher.testIdentifierMetadata = dict;
  XCTAssertEqualObjects(fetcher.sessionUserInfo, expected);

  // Add these additions will get dropped

  [dict setObject:@"NonStringKey" forKey:@1];
  fetcher = [TestIdentifierMetadataFecher fetcherWithURLString:@"file://not_needed"];
  fetcher.testIdentifierMetadata = dict;
  XCTAssertEqualObjects(fetcher.sessionUserInfo, expected);

  [dict setObject:@"InvalidKey" forKey:@"_UnderscorePrefixedKey"];
  fetcher = [TestIdentifierMetadataFecher fetcherWithURLString:@"file://not_needed"];
  fetcher.testIdentifierMetadata = dict;
  XCTAssertEqualObjects(fetcher.sessionUserInfo, expected);

  [dict setObject:@5 forKey:@"NonStringValue"];
  fetcher = [TestIdentifierMetadataFecher fetcherWithURLString:@"file://not_needed"];
  fetcher.testIdentifierMetadata = dict;
  XCTAssertEqualObjects(fetcher.sessionUserInfo, expected);
}

#pragma mark - Fetcher Tests

- (void)assertSuccessfulGettysburgFetchWithFetcher:(GTMSessionFetcher *)fetcher
                                              data:(NSData *)data
                                             error:(NSError *)error {
  XCTAssertNil(error);
  if (error) return;

  NSData *gettysburgAddress = [self gettysburgAddress];
  XCTAssertEqualObjects(data, gettysburgAddress,
                        @"Failed to retrieve Gettysburg Address."
                        @"  %d bytes, status:%d request:%@ error:%@",
                        (int)data.length, (int)fetcher.statusCode, fetcher.request, error);
  XCTAssertNotNil(fetcher.response);
  XCTAssertNotNil(fetcher.request, @"Missing request");
  XCTAssertEqual(fetcher.statusCode, (NSInteger)200, @"%@", fetcher.request);
}

- (void)testFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(2, 2);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch our test file.
  //
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  __block NSHTTPCookieStorage *cookieStorage;

  // Prior to 10.11, our delegate method URLSession:dataTask:willCacheResponse:completionHandler:
  // would be invoked during tests. Perhaps it no longer is invoked because the tests are to
  // localhost, and the system is optimizing.
  __block NSCachedURLResponse *proposedResponseToCache;
  fetcher.willCacheURLResponseBlock = ^(NSCachedURLResponse *responseProposed,
                                        GTMSessionFetcherWillCacheURLResponseResponse response) {
    proposedResponseToCache = responseProposed;
    response(responseProposed);
  };

  __block NSURLResponse *initialResponse;
  fetcher.didReceiveResponseBlock =
      ^(NSURLResponse *response,
        GTMSessionFetcherDidReceiveResponseDispositionBlock dispositionBlock) {
        XCTAssertNil(initialResponse);
        initialResponse = response;
        dispositionBlock(NSURLSessionResponseAllow);
      };

  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTFail(@"redirect not expected");
  };

  __block BOOL wasConfigBlockCalled = NO;
  fetcher.configurationBlock =
      ^(GTMSessionFetcher *configFetcher, NSURLSessionConfiguration *config) {
        wasConfigBlockCalled = YES;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-retain-cycles"
        XCTAssertEqual(configFetcher, fetcher);
#pragma clang diagnostic pop
      };

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  NSString *cookieExpected = [NSString stringWithFormat:@"TestCookie=%@", kGTMGettysburgFileName];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];

    // No cookies should be sent with our first request.  Check what cookies the server found.
    NSDictionary *responseHeaders = [(NSHTTPURLResponse *)fetcher.response allHeaderFields];
    NSString *cookiesSent = [responseHeaders objectForKey:@"FoundCookies"];
    XCTAssertNil(cookiesSent, @"Cookies sent unexpectedly: %@", cookiesSent);

    // Cookies should have been set by the response; specifically, TestCookie
    // should be set to the name of the file requested.
    NSString *cookiesSetString = [responseHeaders objectForKey:@"Set-Cookie"];
    XCTAssertEqualObjects(cookiesSetString, cookieExpected);

    // A cookie should've been set.
    cookieStorage = fetcher.configuration.HTTPCookieStorage;
    NSURL *localhostURL = [NSURL URLWithString:@"http://localhost/"];
    NSArray *cookies = [cookieStorage cookiesForURL:localhostURL];
    XCTAssertEqual(cookies.count, (NSUInteger)1);
    NSHTTPCookie *firstCookie = cookies.firstObject;
    XCTAssertEqualObjects([firstCookie value], @"gettysburgaddress.txt");

    // The initial response should be the final response;
    XCTAssertEqualObjects(initialResponse, fetcher.response);

    // The response should've been cached.  See the comment above at the declaration of
    // proposedResponseToCache
    if (proposedResponseToCache) {
      XCTAssertEqualObjects(proposedResponseToCache.response.URL, fetcher.response.URL);
      XCTAssertEqualObjects([(NSHTTPURLResponse *)proposedResponseToCache.response allHeaderFields],
                            [(NSHTTPURLResponse *)fetcher.response allHeaderFields]);
    }
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  XCTAssert(wasConfigBlockCalled);

  //
  // Repeat the fetch, reusing the session's cookie storage.
  //
  NSURLSessionConfiguration *priorConfig = fetcher.configuration;
  wasConfigBlockCalled = NO;

  fetcher = [self fetcherWithURLString:localURLString];
  fetcher.configuration = priorConfig;
  // TODO(seh): Shouldn't be needed; without it the cookie isn't being received by the test server.
  // b/17646646
  [fetcher setRequestValue:cookieExpected forHTTPHeaderField:@"Cookie"];
  fetcher.configurationBlock =
      ^(GTMSessionFetcher *configFetcher, NSURLSessionConfiguration *config) {
        wasConfigBlockCalled = YES;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-retain-cycles"
        XCTAssertEqual(configFetcher, fetcher);
#pragma clang diagnostic pop
        XCTAssertEqualObjects(config.HTTPCookieStorage, cookieStorage);
      };

  expectation = [self expectationWithDescription:@"Cookies found"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertEqualObjects(data, [self gettysburgAddress], @"Unexpected data.");

    // The cookie set previously should be sent with this request.  See what cookies the
    // http server found.
    NSDictionary *allHeaderFields = [(NSHTTPURLResponse *)fetcher.response allHeaderFields];
    NSString *cookiesSent = [allHeaderFields objectForKey:@"FoundCookies"];
    XCTAssertEqualObjects(cookiesSent, cookieExpected);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];

  if (!_fetcherService) {
    XCTAssert(wasConfigBlockCalled);
  } else {
    // Since this fetcher has a reused session from the service, the config block will not
    // be invoked.
    XCTAssertFalse(wasConfigBlockCalled);
  }

  // Wait for all expected fetchers to stop before asserting other counters.
  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 2, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 2, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 2);
  XCTAssertEqual(fnctr.uploadChunkFetchStarted, 0, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.uploadChunkFetchStopped, 0, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)2);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetch];
}

- (void)testFetchExpiringBackgroundTask {
  // Xcode test UI is happier if the method exists for both OS X and iOS builds.
#if GTM_BACKGROUND_TASK_FETCHING
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];

  // Soon after the background task begins, invoke its expiration handler.
  XCTestExpectation *expirationExp = [self expectationWithDescription:@"expired"];

  NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
  id notification =
      [nc addObserverForName:kSubUIAppBackgroundTaskBegan
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification *note) {
                    SubstituteUIApplication *app = [GTMSessionFetcher substituteUIApplication];
                    dispatch_async(dispatch_get_main_queue(), ^{
                      [app expireAllBackgroundTasksWithCallback:^(
                               NSUInteger numberOfBackgroundTasksToExpire,
                               NSArray<SubstituteUIApplicationTaskInfo *> *tasksFailingToExpire) {
                        XCTAssertEqual(numberOfBackgroundTasksToExpire, (NSUInteger)1);
                        XCTAssertEqual(tasksFailingToExpire.count, (NSUInteger)0, @"%@",
                                       tasksFailingToExpire);
                        [expirationExp fulfill];
                      }];
                    });
                  }];

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.uploadChunkFetchStarted, 0, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.uploadChunkFetchStopped, 0, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);

  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);

  [nc removeObserver:notification];
#endif  // GTM_BACKGROUND_TASK_FETCHING
}

- (void)testFetchExpiringBackgroundTask_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetchExpiringBackgroundTask];
}

- (void)testAccumulatingFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch our test file.
  //
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  __block NSMutableData *accumulatedData = [NSMutableData data];
  fetcher.accumulateDataBlock = ^(NSData *downloadChunk) {
    if (downloadChunk) {
      [accumulatedData appendData:downloadChunk];
    } else {
      [accumulatedData setLength:0];
    }
  };

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:accumulatedData error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testAccumulatingFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testAccumulatingFetch];
}

- (void)testWrongFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(2, 2);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch a live, invalid URL
  //
  NSString *badURLString = @"http://localhost:86/";

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:badURLString];
  XCTestExpectation *expectation = [self expectationWithDescription:badURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    if (data) {
      NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
      XCTAssertNil(data, @"Unexpected data: %@", str);
    }
    XCTAssertNotNil(error);
    XCTAssertEqual(fetcher.statusCode, (NSInteger)0);

    NSNumber *retriesDone = error.userInfo[kGTMSessionFetcherNumberOfRetriesDoneKey];
    NSNumber *elapsedInterval = error.userInfo[kGTMSessionFetcherElapsedIntervalWithRetriesKey];
    XCTAssertNil(retriesDone);
    XCTAssertNil(elapsedInterval);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Fetch requesting a specific status code from our http server.
  //
  NSString *statusURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                      parameters:@{@"status" : @"400"}];

  fetcher = [self fetcherWithURLString:statusURLString];
  expectation = [self expectationWithDescription:statusURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *statusStr = [[self->_testServer class] JSONBodyStringForStatus:400];
    NSData *errorBodyData = [statusStr dataUsingEncoding:NSUTF8StringEncoding];
    XCTAssertEqualObjects(data, errorBodyData);

    XCTAssertNotNil(error);
    XCTAssertEqual(fetcher.statusCode, (NSInteger)400, @"%@", error);

    NSString *statusDataContentType =
        [error.userInfo objectForKey:kGTMSessionFetcherStatusDataContentTypeKey];
    XCTAssertEqualObjects(statusDataContentType, @"application/json");

    NSData *statusData = [error.userInfo objectForKey:kGTMSessionFetcherStatusDataKey];
    XCTAssertNotNil(statusData, @"Missing data in error");
    if (statusData) {
      NSString *dataStr = [[NSString alloc] initWithData:statusData encoding:NSUTF8StringEncoding];
      NSString *expectedStr = [[self->_testServer class] JSONBodyStringForStatus:400];
      XCTAssertEqualObjects(dataStr, expectedStr, @"Expected JSON status data");
    }
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 2, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 2, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 2);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)2);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testWrongFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testWrongFetch];
}

- (void)testInvalidBodyFile {
  if (!_isServerRunning) return;

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch with a bad bodyFileURL
  //
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.bodyFileURL = [NSURL fileURLWithPath:@"/bad/path/here.txt"];

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertEqual(error.code, NSFileReadNoSuchFileError);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 0, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 0, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
}

- (void)testInvalidBodyFile_WithoutFetcherService {
  _fetcherService = nil;
  [self testInvalidBodyFile];
}

- (void)testDataBodyFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch our test file with an NSData body in the request.
  //
  const int kBodyLength = 133;
  NSString *localURLString =
      [self localURLStringToTestFileName:kGTMGettysburgFileName
                              parameters:@{@"requestBodyLength" : [@(kBodyLength) stringValue]}];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];

  fetcher.bodyData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:kBodyLength];

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // We'll verify we fetched from the server the actual data on disk.
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testDataBodyFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testDataBodyFetch];
}

- (void)testCallbackQueue {
  // We should improve this to test the queue of all callback blocks.
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(2, 2);

  const int kBodyLength = 133;
  NSData *bodyData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:kBodyLength];
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  //
  // Default fetcher callback behavior is to call back on the main queue.
  //
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.bodyData = bodyData;

  XCTestExpectation *finishExpectation =
      [self expectationWithDescription:@"testCallbackQueue main"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    XCTAssertTrue([NSThread isMainThread], @"Unexpected queue %s",
                  dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL));
    [finishExpectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Setting a specific queue should call back on that queue.
  //
  fetcher = [self fetcherWithURLString:localURLString];
  fetcher.bodyData = bodyData;

  dispatch_queue_t bgQueue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0);
  fetcher.callbackQueue = bgQueue;

  finishExpectation = [self expectationWithDescription:@"testCallbackQueue specific"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    BOOL areSame = (strcmp(dispatch_queue_get_label(bgQueue),
                           dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL)) == 0);
    XCTAssert(areSame, @"Unexpected queue: %s ≠ %s",
              dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL),
              dispatch_queue_get_label(bgQueue));
    [finishExpectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();
}

- (void)testCallbackQueue_WithoutFetcherService {
  _fetcherService = nil;
  [self testCallbackQueue];
}

- (void)testStreamProviderFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch our test file with an NSInputStream provider block.
  //
  const int kBodyLength = 1024 * 1024;
  NSString *localURLString =
      [self localURLStringToTestFileName:kGTMGettysburgFileName
                              parameters:@{@"requestBodyLength" : @(kBodyLength)}];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];

  fetcher.bodyStreamProvider = ^(GTMSessionFetcherBodyStreamProviderResponse response) {
    NSData *bodyData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:kBodyLength];
    NSInputStream *stream = [NSInputStream inputStreamWithData:bodyData];
    response(stream);
  };

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // We'll verify we fetched from the server the actual data on disk.
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testStreamProviderFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testStreamProviderFetch];
}

- (void)testHTTPBodyStreamFetch {
  // NOTE: This test is not compatible with redirects, while testStreamProviderFetch is.
  // Setting HTTPBodyStream and redirecting the initial request causes NSURLSession to hang after
  // notifying the delegate of the redirect. This occurs with our test server and Google.org.
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch our test file with an NSInputStream provider block.
  //
  const int kBodyLength = 1024 * 1024;
  NSString *localURLString =
      [self localURLStringToTestFileName:kGTMGettysburgFileName
                              parameters:@{@"requestBodyLength" : @(kBodyLength)}];

  NSMutableURLRequest *request = [self requestWithURLString:localURLString];
  NSData *bodyData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:kBodyLength];
  NSInputStream *stream = [NSInputStream inputStreamWithData:bodyData];
  [request setHTTPBodyStream:stream];
  GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithRequest:request];
  fetcher.allowLocalhostRequest = YES;
  XCTAssertNotNil(fetcher);

  XCTestExpectation *expectation = [self expectationWithDescription:localURLString];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // We'll verify we fetched from the server the actual data on disk.
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testHTTPBodyStreamFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testHTTPBodyStreamFetch];
}

- (void)testHTTPAuthentication {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(3, 3);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  NSURLCredential *goodCredential =
      [NSURLCredential credentialWithUser:@"user"
                                 password:@"password"
                              persistence:NSURLCredentialPersistenceNone];
  //
  // Fetch our test file from a server with HTTP Authentication.
  //
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.credential = goodCredential;

  // Verify Basic Authentication.
  [_testServer setHTTPAuthenticationType:kGTMHTTPAuthenticationTypeBasic
                                username:@"user"
                                password:@"password"];
  XCTestExpectation *expectation = [self expectationWithDescription:@"basic authentication"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // We'll verify we fetched from the server the actual data on disk.
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    XCTAssertEqual(self->_testServer.lastHTTPAuthenticationType, kGTMHTTPAuthenticationTypeBasic);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Verify Digest Authentication.
  fetcher = [self fetcherWithURLString:localURLString];
  fetcher.credential = goodCredential;
  [_testServer setHTTPAuthenticationType:kGTMHTTPAuthenticationTypeDigest
                                username:@"user"
                                password:@"password"];
  expectation = [self expectationWithDescription:@"digest authentication"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // We'll verify we fetched from the server the actual data on disk.
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    XCTAssertEqual(self->_testServer.lastHTTPAuthenticationType, kGTMHTTPAuthenticationTypeDigest);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Try a failed Basic authentication.
  //
  NSURLCredential *badCredential =
      [NSURLCredential credentialWithUser:@"nonuser"
                                 password:@"nonpassword"
                              persistence:NSURLCredentialPersistenceNone];

  fetcher = [self fetcherWithURLString:localURLString];
  fetcher.credential = badCredential;

  [_testServer setHTTPAuthenticationType:kGTMHTTPAuthenticationTypeBasic
                                username:@"user"
                                password:@"password"];
  expectation = [self expectationWithDescription:@"bad credential"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertEqual(error.code, (NSInteger)NSURLErrorCancelled, @"%@", error);
    XCTAssertEqual(self->_testServer.lastHTTPAuthenticationType, kGTMHTTPAuthenticationTypeInvalid);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Check the notifications.
  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 3, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 3, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 3);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, 3U);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testHTTPAuthentication_WithoutFetcherService {
  _fetcherService = nil;
  [self testHTTPAuthentication];
}

- (void)testHTTPAuthentication_ChallengeBlock {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  // Basic Authentication.
  NSURLCredential *goodCredential =
      [NSURLCredential credentialWithUser:@"frogman"
                                 password:@"padhopper"
                              persistence:NSURLCredentialPersistenceNone];

  [_testServer setHTTPAuthenticationType:kGTMHTTPAuthenticationTypeBasic
                                username:goodCredential.user
                                password:goodCredential.password];

  //
  // Fetch our test file from a server with HTTP Authentication.
  //
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];

  XCTestExpectation *calledChallengeDisposition = [self expectationWithDescription:@"challenged"];

  // All we're testing is that the code path for use of the challenge block is exercised;
  // actual behavior of the disposition is up to NSURLSession and the test server.
  fetcher.challengeBlock =
      ^(GTMSessionFetcher *blockFetcher, NSURLAuthenticationChallenge *challenge,
        GTMSessionFetcherChallengeDispositionBlock dispositionBlock) {
        dispositionBlock(NSURLSessionAuthChallengeUseCredential, goodCredential);

        [calledChallengeDisposition fulfill];
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    XCTAssertEqual(self->_testServer.lastHTTPAuthenticationType, kGTMHTTPAuthenticationTypeBasic);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testHTTPAuthentication_ChallengeBlock_WithoutFetcherService {
  _fetcherService = nil;
  [self testHTTPAuthentication_ChallengeBlock];
}

- (void)testAuthorizerFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(8, 8);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Fetch a live, authorized URL.
  //
  NSString *authedURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                      parameters:@{@"oauth2" : @"good"}];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer syncAuthorizer];
  XCTestExpectation *expectation = [self expectationWithDescription:@"synchronous authorizer"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertEqualObjects(authHdr, kGoodBearerValue);
    XCTAssertEqualObjects(data, [self gettysburgAddress]);
    XCTAssertNil(error, @"unexpected error");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Repeat with an async authorization.
  //
  fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer asyncAuthorizer];
  expectation = [self expectationWithDescription:@"asynchronous authorizer"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertEqualObjects(authHdr, kGoodBearerValue);
    XCTAssertEqualObjects(data, [self gettysburgAddress]);
    XCTAssertNil(error, @"unexpected error");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Repeat with an async authorization that returns an auth error.
  //
  fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer asyncAuthorizer];
  ((TestAuthorizer *)fetcher.authorizer).willFailWithError = YES;
  expectation = [self expectationWithDescription:@"asynchronous authorizer error"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertNil(authHdr);
    XCTAssertNil(data);
    XCTAssertNotNil(error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Fetch with an expired sync authorizer, no retry allowed.
  //
  authedURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                            parameters:@{@"oauth2" : @"good"}];

  fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer expiredSyncAuthorizer];
  fetcher.retryBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        XCTAssertEqual(error.code, (NSInteger)401, @"%@", error);
        response(NO);
      };

  expectation = [self expectationWithDescription:@"expired synchronous authorizer no retry"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertNil(authHdr);
    XCTAssertEqual(error.code, (NSInteger)401, @"%@", error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Fetch with an expired async authorizer, no retry allowed.
  //
  authedURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                            parameters:@{@"oauth2" : @"good"}];

  fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer expiredAsyncAuthorizer];
  fetcher.retryBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        XCTAssertEqual(error.code, (NSInteger)401, @"%@", error);
        response(NO);
      };

  expectation = [self expectationWithDescription:@"expired asynchronous authorizer no retry"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertNil(authHdr);
    XCTAssertEqual(error.code, (NSInteger)401, @"%@", error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Fetch with an expired sync authorizer, with automatic refresh.
  //
  fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer expiredSyncAuthorizer];
  fetcher.retryBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        XCTAssertEqual(error.code, (NSInteger)401, @"%@", error);
        response(YES);
      };

  expectation = [self expectationWithDescription:@"expired synchronous authorizer auto refresh"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertEqualObjects(authHdr, kGoodBearerValue);
    XCTAssertEqualObjects(data, [self gettysburgAddress]);
    XCTAssertNil(error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Fetch with an expired async authorizer, with automatic refresh.
  //
  fetcher = [self fetcherWithURLString:authedURLString];
  fetcher.authorizer = [TestAuthorizer expiredAsyncAuthorizer];
  fetcher.retryBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        XCTAssertEqual(error.code, (NSInteger)401, @"%@", error);
        response(YES);
      };

  expectation = [self expectationWithDescription:@"expired asynchronous authorizer auto refresh"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    NSString *authHdr = [fetcher.request.allHTTPHeaderFields objectForKey:@"Authorization"];
    XCTAssertEqualObjects(authHdr, kGoodBearerValue);
    XCTAssertEqualObjects(data, [self gettysburgAddress]);
    XCTAssertNil(error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check notifications.
  XCTAssertEqual(fnctr.fetchStarted, 8, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 8, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 7);
  XCTAssertEqual(fnctr.retryDelayStarted, 2);
  XCTAssertEqual(fnctr.retryDelayStopped, 2);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)8);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testAuthorizerFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testAuthorizerFetch];
}

- (void)testRedirectFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectEnabled:YES];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  //
  // Fetch our test file.  Ensure the body survives the redirection.
  //
  const int kBodyLength = 137;
  NSDictionary *params = @{@"requestBodyLength" : [@(kBodyLength) stringValue]};
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                     parameters:params];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.bodyData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:kBodyLength];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssert(![redirectResponse.URL.host isEqual:redirectRequest.URL.host] ||
              ![redirectResponse.URL.port isEqual:redirectRequest.URL.port]);
    response(redirectRequest);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    // Check that a redirect was performed
    NSURL *requestURL = [NSURL URLWithString:localURLString];
    NSURL *responseURL = fetcher.response.URL;
    XCTAssertTrue(
        ![requestURL.host isEqual:responseURL.host] || ![requestURL.port isEqual:responseURL.port],
        @"failed to redirect");

    // Cookies should have been set by the response; specifically, TestCookie
    // should be set to the name of the file requested.
    NSDictionary *responseHeaders = [(NSHTTPURLResponse *)fetcher.response allHeaderFields];
    NSString *cookiesSetString = [responseHeaders objectForKey:@"Set-Cookie"];
    NSString *cookieExpected = [NSString stringWithFormat:@"TestCookie=%@", kGTMGettysburgFileName];
    XCTAssertEqualObjects(cookiesSetString, cookieExpected);

    // A cookie should've been set.
    NSHTTPCookieStorage *cookieStorage = fetcher.configuration.HTTPCookieStorage;
    NSURL *localhostURL = [NSURL URLWithString:@"http://localhost/"];
    NSArray *cookies = [cookieStorage cookiesForURL:localhostURL];
    XCTAssertEqual(cookies.count, (NSUInteger)1);
    NSHTTPCookie *firstCookie = cookies.firstObject;
    XCTAssertEqualObjects([firstCookie value], @"gettysburgaddress.txt");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testRedirectFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch];
}

- (void)testCancelRedirectFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectEnabled:YES];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  //
  // Fetch our test file.  Ensure the body survives the redirection.
  //
  const int kBodyLength = 137;
  NSDictionary *params = @{@"requestBodyLength" : [@(kBodyLength) stringValue]};
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                     parameters:params];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.bodyData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:kBodyLength];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect block"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssert(![redirectResponse.URL.host isEqual:redirectRequest.URL.host] ||
              ![redirectResponse.URL.port isEqual:redirectRequest.URL.port]);
    response(NULL);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // Check that a redirect was performed
    NSURL *requestURL = [NSURL URLWithString:localURLString];
    NSURL *responseURL = fetcher.response.URL;
    XCTAssertFalse(
        ![requestURL.host isEqual:responseURL.host] || ![requestURL.port isEqual:responseURL.port],
        @"did not receive redirect");

    XCTAssertEqualObjects(error.domain, kGTMSessionFetcherStatusDomain);
    XCTAssertEqual(error.code, 302, @"expect HTTP 302 status code error when cancelling redirect.");

    // Cookies should have been set by the response; specifically, TestCookie
    // should be set to the name of the file requested.
    NSDictionary *responseHeaders = [(NSHTTPURLResponse *)fetcher.response allHeaderFields];
    NSString *cookiesSetString = [responseHeaders objectForKey:@"Set-Cookie"];
    NSString *cookieExpected = [NSString stringWithFormat:@"TestCookie=%@", kGTMGettysburgFileName];
    XCTAssertEqualObjects(cookiesSetString, cookieExpected);

    // A cookie should've been set.
    NSHTTPCookieStorage *cookieStorage = fetcher.configuration.HTTPCookieStorage;
    NSURL *localhostURL = [NSURL URLWithString:@"http://localhost/"];
    NSArray *cookies = [cookieStorage cookiesForURL:localhostURL];
    XCTAssertEqual(cookies.count, (NSUInteger)1);
    NSHTTPCookie *firstCookie = cookies.firstObject;
    XCTAssertEqualObjects([firstCookie value], @"gettysburgaddress.txt");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testCancelRedirectFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testCancelRedirectFetch];
}

- (void)testRedirectFetch_StripsSensitiveHeadersOnCrossOriginRedirect {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectURL:[NSURL URLWithString:@"http://example.com/"]];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  // Verify that the redirect request had sensitive headers stripped because the redirect target is
  // on a different host. This is a very limited subset of what you will see in the
  // source for redirect, this is all we want to rely on NSURLSession always stripping.
  [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
  [fetcher setRequestValue:@"Proxy-Bearer test_token" forHTTPHeaderField:@"Proxy-Authorization"];
  // Non-sensitive headers that should NOT be stripped across redirects.
  [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"X-Custom-App-Header"];
  [fetcher setRequestValue:@"en-US,en;q=0.9" forHTTPHeaderField:@"Accept-Language"];
  [fetcher setRequestValue:@"v1.2.3" forHTTPHeaderField:@"X-Client-Version"];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssertNil([redirectRequest.allHTTPHeaderFields objectForKey:@"Authorization"]);
    XCTAssertNil([redirectRequest.allHTTPHeaderFields objectForKey:@"Proxy-Authorization"]);
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Custom-App-Header"],
                          @"CustomAppValue");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"Accept-Language"],
                          @"en-US,en;q=0.9");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Client-Version"],
                          @"v1.2.3");
    // Cancel the redirect, don't really want to reach the external site.
    response(nil);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // Since the test fails the redirect, we just want to make sure the fetch failed.
    XCTAssertNil(data);
    XCTAssertEqual(error.code, 302);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testRedirectFetch_StripsSensitiveHeadersOnCrossOriginRedirect_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch_StripsSensitiveHeadersOnCrossOriginRedirect];
}

- (void)testRedirectFetch_PreservesSensitiveHeadersOnSameOriginRedirect {
  if (!_isServerRunning) return;

  NSString *sameOriginURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                          parameters:@{@"redirected" : @"1"}];
  [self runCancelledRedirectFetchToURL:[NSURL URLWithString:sameOriginURLString]
      configureFetcher:^(GTMSessionFetcher *fetcher) {
        [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
        [fetcher setRequestValue:@"SecretKey" forHTTPHeaderField:@"X-Server-Key"];
      }
      checkRedirectRequest:^(NSURLRequest *redirectRequest) {
        XCTAssertEqualObjects([redirectRequest valueForHTTPHeaderField:@"Authorization"],
                              @"Bearer test_token");
        XCTAssertEqualObjects([redirectRequest valueForHTTPHeaderField:@"X-Server-Key"],
                              @"SecretKey");
      }];
}

- (void)testRedirectFetch_PreservesSensitiveHeadersOnSameOriginRedirect_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch_PreservesSensitiveHeadersOnSameOriginRedirect];
}

// The test server's redirect target is the same host on a different port, which is a different
// origin.
- (void)testRedirectFetch_StripsSensitiveHeadersOnSameHostDifferentPortRedirect {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectEnabled:YES];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
  [fetcher setRequestValue:@"Proxy-Bearer test_token" forHTTPHeaderField:@"Proxy-Authorization"];
  [fetcher setRequestValue:@"SecretKey" forHTTPHeaderField:@"X-Server-Key"];
  // Non-sensitive headers that should NOT be stripped across redirects.
  [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"X-Custom-App-Header"];
  [fetcher setRequestValue:@"en-US,en;q=0.9" forHTTPHeaderField:@"Accept-Language"];
  [fetcher setRequestValue:@"v1.2.3" forHTTPHeaderField:@"X-Client-Version"];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssertEqualObjects(redirectResponse.URL.host, redirectRequest.URL.host);
    XCTAssertNotEqualObjects(redirectResponse.URL.port, redirectRequest.URL.port);
    XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Authorization"]);
    XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Proxy-Authorization"]);
    XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Server-Key"]);
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Custom-App-Header"],
                          @"CustomAppValue");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"Accept-Language"],
                          @"en-US,en;q=0.9");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Client-Version"],
                          @"v1.2.3");
    // Cancel the redirect, don't really want to reach the redirect server.
    response(nil);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // Since the test fails the redirect, we just want to make sure the fetch failed.
    XCTAssertNil(data);
    XCTAssertEqual(error.code, 302);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)
    testRedirectFetch_StripsSensitiveHeadersOnSameHostDifferentPortRedirect_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch_StripsSensitiveHeadersOnSameHostDifferentPortRedirect];
}

- (void)testRedirectFetch_PreservesSensitiveHeadersOnTrustedDomainRedirect {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectURL:[NSURL URLWithString:@"https://example.com/"]];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.trustedRedirectHostDomains = @[ @"example.com" ];
  [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
  [fetcher setRequestValue:@"Proxy-Bearer test_token" forHTTPHeaderField:@"Proxy-Authorization"];
  [fetcher setRequestValue:@"SecretKey" forHTTPHeaderField:@"X-Server-Key"];
  [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"X-Custom-App-Header"];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"Authorization"],
                          @"Bearer test_token");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"Proxy-Authorization"],
                          @"Proxy-Bearer test_token");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Server-Key"],
                          @"SecretKey");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Custom-App-Header"],
                          @"CustomAppValue");
    // Cancel the redirect, don't really want to reach the external site.
    response(nil);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertEqual(error.code, 302);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testRedirectFetch_PreservesSensitiveHeadersOnTrustedSubdomainRedirect {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectURL:[NSURL URLWithString:@"https://sub.example.com/"]];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.trustedRedirectHostDomains = @[ @"example.com" ];
  [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
  [fetcher setRequestValue:@"Proxy-Bearer test_token" forHTTPHeaderField:@"Proxy-Authorization"];
  [fetcher setRequestValue:@"SecretKey" forHTTPHeaderField:@"X-Server-Key"];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"Authorization"],
                          @"Bearer test_token");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"Proxy-Authorization"],
                          @"Proxy-Bearer test_token");
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Server-Key"],
                          @"SecretKey");
    response(nil);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertEqual(error.code, 302);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testRedirectFetch_StripsSensitiveHeadersOnPartialDomainRedirect {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectURL:[NSURL URLWithString:@"https://notexample.com/"]];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.trustedRedirectHostDomains = @[ @"example.com" ];
  [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
  [fetcher setRequestValue:@"Proxy-Bearer test_token" forHTTPHeaderField:@"Proxy-Authorization"];
  [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"X-Custom-App-Header"];

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    XCTAssertNil([redirectRequest.allHTTPHeaderFields objectForKey:@"Authorization"]);
    XCTAssertNil([redirectRequest.allHTTPHeaderFields objectForKey:@"Proxy-Authorization"]);
    XCTAssertEqualObjects([redirectRequest.allHTTPHeaderFields objectForKey:@"X-Custom-App-Header"],
                          @"CustomAppValue");
    response(nil);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertEqual(error.code, 302);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

// Fetches the Gettysburg file from the test server, which redirects to `redirectURL`. Calls
// `checkRedirectRequest` with the request the fetcher proposes for the redirect, then cancels the
// redirect so nothing is sent to `redirectURL`.
- (void)runCancelledRedirectFetchToURL:(NSURL *)redirectURL
                      configureFetcher:(void (^)(GTMSessionFetcher *fetcher))configureFetcher
                  checkRedirectRequest:
                      (void (^)(NSURLRequest *redirectRequest))checkRedirectRequest {
  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  [_testServer setRedirectURL:redirectURL];

  if (![_testServer isRedirectEnabled]) {
    XCTFail(@"RedirectServer failed to start");
    return;
  }

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  configureFetcher(fetcher);

  XCTestExpectation *redirectExpectation = [self expectationWithDescription:@"redirect called"];
  fetcher.willRedirectBlock = ^(NSHTTPURLResponse *redirectResponse, NSURLRequest *redirectRequest,
                                GTMSessionFetcherWillRedirectResponse response) {
    checkRedirectRequest(redirectRequest);
    response(nil);
    [redirectExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertEqual(error.code, 302);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
}

// NSURLSession only strips Authorization/Cookie style headers from its proposed redirect request,
// so other sensitive headers must be stripped after its headers are merged in.
- (void)testRedirectFetch_StripsCustomSensitiveHeadersOnCrossOriginRedirect {
  if (!_isServerRunning) return;

  [self runCancelledRedirectFetchToURL:[NSURL URLWithString:@"http://example.com/"]
      configureFetcher:^(GTMSessionFetcher *fetcher) {
        [fetcher setRequestValue:@"test_api_key" forHTTPHeaderField:@"X-Goog-Api-Key"];
        [fetcher setRequestValue:@"server_secret_key" forHTTPHeaderField:@"X-Server-Key"];
        [fetcher setRequestValue:@"0" forHTTPHeaderField:@"X-Goog-AuthUser"];
        [fetcher setRequestValue:@"rollout_secret_token"
              forHTTPHeaderField:@"X-Client-Rollout-Token"];
        [fetcher setRequestValue:@"binding_val" forHTTPHeaderField:@"Sec-Token-Binding"];
        [fetcher setRequestValue:@"provided_id"
              forHTTPHeaderField:@"Sec-Provided-Token-Binding-ID"];
        [fetcher setRequestValue:@"referred_id"
              forHTTPHeaderField:@"Sec-Referred-Token-Binding-ID"];
        [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"X-Custom-App-Header"];
      }
      checkRedirectRequest:^(NSURLRequest *redirectRequest) {
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Goog-Api-Key"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Server-Key"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Goog-AuthUser"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Client-Rollout-Token"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Sec-Token-Binding"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Sec-Provided-Token-Binding-ID"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Sec-Referred-Token-Binding-ID"]);
        XCTAssertEqualObjects([redirectRequest valueForHTTPHeaderField:@"X-Custom-App-Header"],
                              @"CustomAppValue");
      }];
}

- (void)testRedirectFetch_StripsCustomSensitiveHeadersOnCrossOriginRedirect_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch_StripsCustomSensitiveHeadersOnCrossOriginRedirect];
}

- (void)testRedirectFetch_StripsSensitiveHeadersCaseInsensitivelyOnCrossOriginRedirect {
  if (!_isServerRunning) return;

  [self runCancelledRedirectFetchToURL:[NSURL URLWithString:@"http://example.com/"]
      configureFetcher:^(GTMSessionFetcher *fetcher) {
        [fetcher setRequestValue:@"0" forHTTPHeaderField:@"X-Goog-Authuser"];
        [fetcher setRequestValue:@"test_api_key" forHTTPHeaderField:@"x-goog-api-key"];
        [fetcher setRequestValue:@"secret_token" forHTTPHeaderField:@"x-access-token"];
        [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"authorization"];
        [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"x-custom-app-header"];
      }
      checkRedirectRequest:^(NSURLRequest *redirectRequest) {
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Goog-Authuser"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"x-goog-api-key"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"x-access-token"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"authorization"]);
        XCTAssertEqualObjects([redirectRequest valueForHTTPHeaderField:@"x-custom-app-header"],
                              @"CustomAppValue");
      }];
}

- (void)
    testRedirectFetch_StripsSensitiveHeadersCaseInsensitivelyOnCrossOriginRedirect_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch_StripsSensitiveHeadersCaseInsensitivelyOnCrossOriginRedirect];
}

// Credentials must not be forwarded over plain http, even to a trusted domain.
- (void)testRedirectFetch_StripsSensitiveHeadersOnCleartextTrustedDomainRedirect {
  if (!_isServerRunning) return;

  [self runCancelledRedirectFetchToURL:[NSURL URLWithString:@"http://example.com/"]
      configureFetcher:^(GTMSessionFetcher *fetcher) {
        fetcher.trustedRedirectHostDomains = @[ @"example.com" ];
        [fetcher setRequestValue:@"Bearer test_token" forHTTPHeaderField:@"Authorization"];
        [fetcher setRequestValue:@"SID=secret_session" forHTTPHeaderField:@"Cookie"];
        [fetcher setRequestValue:@"SecretKey" forHTTPHeaderField:@"X-Server-Key"];
        [fetcher setRequestValue:@"CustomAppValue" forHTTPHeaderField:@"X-Custom-App-Header"];
      }
      checkRedirectRequest:^(NSURLRequest *redirectRequest) {
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Authorization"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"Cookie"]);
        XCTAssertNil([redirectRequest valueForHTTPHeaderField:@"X-Server-Key"]);
        XCTAssertEqualObjects([redirectRequest valueForHTTPHeaderField:@"X-Custom-App-Header"],
                              @"CustomAppValue");
      }];
}

- (void)
    testRedirectFetch_StripsSensitiveHeadersOnCleartextTrustedDomainRedirect_WithoutFetcherService {
  _fetcherService = nil;
  [self testRedirectFetch_StripsSensitiveHeadersOnCleartextTrustedDomainRedirect];
}

- (void)testRetryFetches {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(11, 11);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  NSString *invalidFileURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                           parameters:@{@"status" : @"503"}];

  __block GTMSessionFetcher *fetcher;

  // Block for allowing up to N retries, where N is an NSNumber in the fetcher's userData.
  GTMSessionFetcherRetryBlock countRetriesBlock = ^(BOOL suggestedWillRetry, NSError *error,
                                                    GTMSessionFetcherRetryResponse response) {
    int count = (int)fetcher.retryCount;
    int allowedRetryCount = [[fetcher userData] intValue];

    BOOL shouldRetry = (count < allowedRetryCount);

    XCTAssertEqualWithAccuracy([fetcher nextRetryInterval], pow(2.0, fetcher.retryCount), 0.001,
                               @"Unexpected next retry interval (expected %f, was %f)",
                               pow(2.0, fetcher.retryCount), fetcher.nextRetryInterval);

    NSData *statusData = [error.userInfo objectForKey:kGTMSessionFetcherStatusDataKey];
    NSString *dataStr = [[NSString alloc] initWithData:statusData encoding:NSUTF8StringEncoding];
    NSInteger code = error.code;
    if (code == 503) {
      NSString *statusDataContentType =
          [error.userInfo objectForKey:kGTMSessionFetcherStatusDataContentTypeKey];
      XCTAssertEqualObjects(statusDataContentType, @"application/json");
      NSString *expectedStr = [[self->_testServer class] JSONBodyStringForStatus:503];
      XCTAssertEqualObjects(dataStr, expectedStr);
    }
    response(shouldRetry);
  };

  // Block for retrying and changing the request to one that will succeed.
  GTMSessionFetcherRetryBlock fixRequestBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        XCTAssertEqualWithAccuracy(fetcher.nextRetryInterval, pow(2.0, fetcher.retryCount), 0.001,
                                   @"Unexpected next retry interval (expected %f, was %f)",
                                   pow(2.0, fetcher.retryCount), fetcher.nextRetryInterval);

        // Fix it - change the request to a URL which does not have a status value
        NSString *urlString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
        NSMutableURLRequest *mutableRequest = [fetcher mutableRequestForTesting];
        mutableRequest.URL = [NSURL URLWithString:urlString];

        response(YES);  // Do the retry fetch; it should succeed now.
      };

  //
  // Test: retry until timeout, then expect failure with status code.
  //
  fetcher = [self fetcherForRetryWithURLString:invalidFileURLString
                                    retryBlock:countRetriesBlock
                              maxRetryInterval:5.0  // retry intervals of 1, 2, 4
                                      userData:@1000];
  XCTestExpectation *expectation = [self expectationWithDescription:@"retry timeout completion"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNotNil(data, @"error data is expected");
    XCTAssertEqual(fetcher.statusCode, (NSInteger)503);
    XCTAssertEqual(fetcher.retryCount, (NSUInteger)3);

    NSNumber *retriesDone = error.userInfo[kGTMSessionFetcherNumberOfRetriesDoneKey];
    NSNumber *elapsedInterval = error.userInfo[kGTMSessionFetcherElapsedIntervalWithRetriesKey];
    XCTAssertEqual(retriesDone.integerValue, 3);
    XCTAssertGreaterThan(elapsedInterval.doubleValue, 0);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Test: retry with server sleep to force timeout, then expect failure with status 408
  // after first retry
  //
  NSString *timeoutFileURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                           parameters:@{@"sleep" : @"10"}];
  fetcher = [self fetcherForRetryWithURLString:timeoutFileURLString
                                    retryBlock:countRetriesBlock
                              maxRetryInterval:5.0  // retry interval of 1, then exceed 3*max timout
                                      userData:@1000];
  expectation = [self expectationWithDescription:@"retry server sleep completion"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data, @"error data unexpected");
    XCTAssertEqual(fetcher.statusCode, (NSInteger)408, @"%@", error);
    XCTAssertEqual(fetcher.retryCount, (NSUInteger)1);

    NSNumber *retriesDone = error.userInfo[kGTMSessionFetcherNumberOfRetriesDoneKey];
    NSNumber *elapsedInterval = error.userInfo[kGTMSessionFetcherElapsedIntervalWithRetriesKey];
    XCTAssertEqual(retriesDone.integerValue, 1);
    XCTAssertGreaterThan(elapsedInterval.doubleValue, 0);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Test:  retry twice, then give up.
  //
  fetcher = [self fetcherForRetryWithURLString:invalidFileURLString
                                    retryBlock:countRetriesBlock
                              maxRetryInterval:10.0  // retry intervals of 1, 2, 4, 8
                                      userData:@2];
  expectation = [self expectationWithDescription:@"retry twice completion"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNotNil(data);
    XCTAssertEqual(fetcher.statusCode, (NSInteger)503, @"%@", error);
    XCTAssertEqual(fetcher.retryCount, (NSUInteger)2);

    NSNumber *retriesDone = error.userInfo[kGTMSessionFetcherNumberOfRetriesDoneKey];
    NSNumber *elapsedInterval = error.userInfo[kGTMSessionFetcherElapsedIntervalWithRetriesKey];
    XCTAssertEqual(retriesDone.integerValue, 2);
    XCTAssertGreaterThan(elapsedInterval.doubleValue, 0);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Test:  Retry, making the request succeed on the first retry
  //        by fixing the URL
  //
  fetcher = [self fetcherForRetryWithURLString:invalidFileURLString
                                    retryBlock:fixRequestBlock
                              maxRetryInterval:30.0
                                      userData:@1000];
  expectation = [self expectationWithDescription:@"retry fix URL"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNotNil(data);
    XCTAssertEqual(fetcher.statusCode, (NSInteger)200);
    XCTAssertEqual(fetcher.retryCount, (NSUInteger)1);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 11, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 11, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 4);
  XCTAssertEqual(fnctr.retryDelayStarted, 7);
  XCTAssertEqual(fnctr.retryDelayStopped, 7);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)11);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testRetryFetches_WithoutFetcherService {
  _fetcherService = nil;
  [self testRetryFetches];
}

- (void)testCancelFetchWithoutCallback {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  __block GTMSessionFetcher *fetcher;

  NSString *timeoutFileURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                           parameters:@{@"sleep" : @"10"}];
  fetcher = [self fetcherWithURLString:timeoutFileURLString];
  fetcher.stopFetchingTriggersCompletionHandler = NO;  // default
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTFail("Callback should not be called after stopFetching");
  }];
  sleep(1);
  [fetcher stopFetching];

  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetchToFile {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  // Make the destination URL for downloading.
  NSURL *destFileURL = [self temporaryFileURLWithBaseName:NSStringFromSelector(_cmd)];

  // Get the original file's contents.
  NSString *origContents = [[NSString alloc] initWithData:[self gettysburgAddress]
                                                 encoding:NSUTF8StringEncoding];
  int64_t origLength = (int64_t)origContents.length;
  XCTAssert(origLength > 0, @"Could not read original file");

  //
  // Test the downloading.
  //
  __block int64_t totalWritten = 0;

  NSString *validURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:validURLString];
  fetcher.destinationFileURL = destFileURL;
  GTMSessionFetcher *__weak weakFetcher = fetcher;
  fetcher.downloadProgressBlock =
      ^(int64_t bytesWritten, int64_t totalBytesWritten, int64_t totalBytesExpectedToWrite) {
        // Verify the parameters are reasonable.
        XCTAssertTrue(bytesWritten > 0 && bytesWritten <= origLength, @"%lld", bytesWritten);
        XCTAssertTrue(totalBytesWritten > 0 && totalBytesWritten <= origLength, @"%lld",
                      totalBytesWritten);
        XCTAssertEqual(totalBytesExpectedToWrite, origLength);

        // Total bytes written should increase monotonically.
        XCTAssertTrue(totalBytesWritten > totalWritten, @"%lld !> %lld", totalBytesWritten,
                      totalWritten);
        totalWritten = totalBytesWritten;
        XCTAssertEqual(weakFetcher.downloadedLength, totalBytesWritten);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertNil(error);

    NSString *fetchedContents = [NSString stringWithContentsOfURL:destFileURL
                                                         encoding:NSUTF8StringEncoding
                                                            error:NULL];
    XCTAssertEqualObjects(fetchedContents, origContents);
    XCTAssertEqual(totalWritten, origLength, @"downloadProgressBlock not called");
    XCTAssertEqual(weakFetcher.downloadedLength, origLength);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  [self removeTemporaryFileURL:destFileURL];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetchToFile_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetchToFile];
}

- (void)testFetchDataSchemeToFile {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  // Make the destination URL for downloading.
  NSURL *destFileURL = [self temporaryFileURLWithBaseName:NSStringFromSelector(_cmd)];

  // Get the original file's contents.
  NSString *origContents = [[NSString alloc] initWithData:[self gettysburgAddress]
                                                 encoding:NSUTF8StringEncoding];
  NSString *escapedContents = [origContents
      stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet
                                                             URLQueryAllowedCharacterSet]];
  NSString *validDataURLString = [NSString stringWithFormat:@"data:,%@", escapedContents];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:validDataURLString];
  fetcher.destinationFileURL = destFileURL;
  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertNil(error);

    NSString *fetchedContents = [NSString stringWithContentsOfURL:destFileURL
                                                         encoding:NSUTF8StringEncoding
                                                            error:NULL];
    XCTAssertEqualObjects(fetchedContents, origContents);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  [self removeTemporaryFileURL:destFileURL];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetchDataSchemeToFile_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetchDataSchemeToFile];
}

- (void)testUnsuccessfulFetchToFile {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  __block int64_t totalWritten = 0;
  NSString *invalidURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                       parameters:@{@"status" : @"400"}];
  NSString *statusStr = [[_testServer class] JSONBodyStringForStatus:400];
  NSURL *destFileURL = [self temporaryFileURLWithBaseName:NSStringFromSelector(_cmd)];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:invalidURLString];
  fetcher.destinationFileURL = destFileURL;
  fetcher.downloadProgressBlock =
      ^(int64_t bytesWritten, int64_t totalBytesWritten, int64_t totalBytesExpectedToWrite) {
        // Verify the parameters are reasonable.
        XCTAssertTrue(totalBytesWritten > 0 && totalBytesWritten <= (int64_t)statusStr.length,
                      @"%lld", totalBytesWritten);

        // Total bytes written should increase monotonically.
        XCTAssertTrue(totalBytesWritten > totalWritten, @"%lld !> %lld", totalBytesWritten,
                      totalWritten);
        totalWritten = totalBytesWritten;
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);

    // errorData gets set with http status error only when the client error is nil.
    // on iOS 8, client error gets returned with URLSession:task:didCompleteWithError:
    // on iOS 9 and up, client error is nil and the http status error with errorData
    // gets set in finishWithError:shouldRetry:
    if (error.domain == kGTMSessionFetcherStatusDomain) {
      NSData *errorData = error.userInfo[kGTMSessionFetcherStatusDataKey];
      XCTAssertNotNil(errorData);
      XCTAssertEqual(errorData.length, (NSUInteger)totalWritten,
                     @"The length of error data should match the size of totalBytesWritten.");
      XCTAssertNotNil(error.userInfo[kGTMSessionFetcherStatusDataContentTypeKey]);
    }

    // Check for two error codes because of the discrepancy between iOS 8 and iOS 9 plus
    // described above
    BOOL isExpectedCode = (error.code == NSURLErrorFileDoesNotExist || error.code == 400);
    XCTAssertTrue(isExpectedCode, @"%@", error);

    // The file should not be copied to the destination URL on status 400 and higher.
    BOOL fileExists = [destFileURL checkResourceIsReachableAndReturnError:NULL];
    XCTAssertFalse(fileExists, @"%@ -- %@", error, destFileURL.path);

    if (error.code == 400) {
      // Check the body JSON of the status code response.
      XCTAssertEqual(totalWritten, (int64_t)statusStr.length, @"downloadProgressBlock not called");
    } else {
      // If the error was NSURLErrorFileDoesNotExist sometimes downloadProgressBlock was
      // called so totalWritten > 0, sometimes not.
    }
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  // There should be no file to delete.
  XCTAssertFalse([destFileURL checkResourceIsReachableAndReturnError:NULL]);

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testUnsuccessfulFetchToFile_WithoutFetcherService {
  _fetcherService = nil;
  [self testUnsuccessfulFetchToFile];
}

- (void)testQuickBeginStopFetching {
  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  // This test exercises the workaround for Radar 18471901. See comments in GTMSessionFetcher.m
  int const kFetcherCreationCount = 1000;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(kFetcherCreationCount, kFetcherCreationCount);

  for (int i = 0; i < kFetcherCreationCount; ++i) {
    GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURLString:@"http://example.com/tst"];
    fetcher.useBackgroundSession = NO;
    fetcher.allowedInsecureSchemes = @[ @"http" ];
    [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
      XCTFail(@"Download not canceled");
    }];
    [fetcher stopFetching];
  }

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, kFetcherCreationCount, @"%@",
                 fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, kFetcherCreationCount, @"%@",
                 fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1000);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testQuickBeginStopFetching_WithoutFetcherService {
  _fetcherService = nil;
  [self testQuickBeginStopFetching];
}

- (void)testCancelAndResumeFetchToFile {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(2, 2);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  NSURL *destFileURL = [self temporaryFileURLWithBaseName:NSStringFromSelector(_cmd)];

  const int64_t kExpectedResponseLen = 5 * 1024 * 1024;
  NSData *expectedResponseData =
      [GTMSessionFetcherTestServer generatedBodyDataWithLength:kExpectedResponseLen];

  //
  // Test the downloading.
  //
  __block int64_t totalWritten = 0;

  NSString *validURLString =
      [self localURLStringToTestFileName:kGTMGettysburgFileName
                              parameters:@{
                                @"responseBodyLength" : [@(kExpectedResponseLen) stringValue]
                              }];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:validURLString];
  fetcher.destinationFileURL = destFileURL;
  GTMSessionFetcher *__weak weakFetcher = fetcher;
  XCTestExpectation *stopExpectation = [self expectationWithDescription:@"stop fetching"];
  fetcher.downloadProgressBlock = ^(int64_t bytesWritten, int64_t totalBytesWritten,
                                    int64_t totalBytesExpectedToWrite) {
    // Verify the parameters are reasonable.
    XCTAssertTrue(bytesWritten > 0 && bytesWritten <= kExpectedResponseLen, @"%lld", bytesWritten);
    XCTAssertTrue(totalBytesWritten > 0 && totalBytesWritten <= kExpectedResponseLen, @"%lld",
                  totalBytesWritten);
    XCTAssertEqual(totalBytesExpectedToWrite, kExpectedResponseLen);

    // Total bytes written should increase monotonically.
    XCTAssertTrue(totalBytesWritten > totalWritten, @"%lld !> %lld", totalBytesWritten,
                  totalWritten);

    if (totalWritten ==
        0) {  // Ensure stopFetching and fulfilling the expectation happens only once
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakFetcher stopFetching];
        [stopExpectation fulfill];
      });
    }
    totalWritten = totalBytesWritten;
  };

  // NSURLSession's invoking of the resume data block is too unreliable to create an
  // expectation for use in continuous testing.
  __block NSData *resumeData = nil;
  XCTestExpectation *resumeDataExpectation =
      [[XCTestExpectation alloc] initWithDescription:@"resume data"];
  fetcher.resumeDataBlock = ^(NSData *data) {
    resumeData = data;
    [resumeDataExpectation fulfill];
  };

  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTFail(@"initial download not canceled");
  }];

  [self waitForExpectations:@[ stopExpectation ] timeout:_timeoutInterval];

  // NSURLSession's invoking of the resume data block has proven too unreliable to use the
  // XCTestCase expectation waiting methods in continuious testing, so instead use an explicit
  // XCTWaiter to wait on the resume data, and examine the result code.
  //
  // Once stopFetching has been called, give NSURLSession a second to provide resume data or
  // bail on this test.
  XCTWaiter *waiter = [[XCTWaiter alloc] initWithDelegate:nil];
  XCTWaiterResult waiterResult = [waiter waitForExpectations:@[ resumeDataExpectation ]
                                                     timeout:1.0];
  [self assertCallbacksReleasedForFetcher:fetcher];

  if (resumeData == nil) {
    // Sometimes NSURLSession decides it cannot resume; bail on the test.
    if (waiterResult == XCTWaiterResultTimedOut) {
      NSLog(@"*** %@ did not have its resumeDataBlock called; skipping test",
            [self currentTestName]);
    } else {
      NSLog(@"*** %@ received nil resumeData; skipping test", [self currentTestName]);
    }
    return;
  }

  fetcher = [GTMSessionFetcher fetcherWithDownloadResumeData:resumeData];
  fetcher.destinationFileURL = destFileURL;
  fetcher.downloadProgressBlock = ^(int64_t bytesWritten, int64_t totalBytesWritten,
                                    int64_t totalBytesExpectedToWrite) {
    // Verify the parameters are reasonable.
    XCTAssertTrue(bytesWritten > 0 && bytesWritten <= kExpectedResponseLen, @"%lld", bytesWritten);
    XCTAssertTrue(totalBytesWritten > 0 && totalBytesWritten <= kExpectedResponseLen, @"%lld",
                  totalBytesWritten);
    XCTAssertEqual(totalBytesExpectedToWrite, kExpectedResponseLen);

    // Total bytes written should increase monotonically.
    XCTAssertTrue(totalBytesWritten > totalWritten, @"%lld !> %lld", totalBytesWritten,
                  totalWritten);
    totalWritten = totalBytesWritten;
  };
  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertEqual(data.length, (NSUInteger)0);
    XCTAssertNil(error);

    NSData *written = [NSData dataWithContentsOfURL:destFileURL];
    XCTAssertEqual((int64_t)written.length, kExpectedResponseLen,
                   @"Incorrect file size downloaded");
    XCTAssertTrue([written isEqual:expectedResponseData], @"downloaded data not expected");
    XCTAssertEqual(totalWritten, kExpectedResponseLen, @"downloadProgressBlock not called");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  [self removeTemporaryFileURL:destFileURL];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchStarted, 2, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 2, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)2);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testCancelAndResumeFetchToFile_WithoutFetcherService {
  _fetcherService = nil;
  [self testCancelAndResumeFetchToFile];
}

- (void)testInsecureRequests {
  if (![GTMSessionFetcher appAllowsInsecureRequests]) return;

  // file:///var/folders/...
  NSString *fileURLString = [[NSURL fileURLWithPath:NSTemporaryDirectory()] absoluteString];

  // http://localhost:59757/gettysburgaddress.txt
  NSString *localhostURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  struct TestRecord {
    __unsafe_unretained NSString *urlString;
    NSUInteger flags;
    NSInteger errorCode;
  };

  const NSInteger kInsecureError = GTMSessionFetcherErrorInsecureRequest;
  const NSUInteger kAllowLocalhostFlag = 1UL << 0;
  const NSUInteger kAllowHTTPSchemeFlag = 1UL << 1;
  const NSUInteger kAllowFileSchemeFlag = 1UL << 2;

  struct TestRecord records[] = {
      {@"http://example.com/", 0, kInsecureError},
      {@"https://example.com/", 0, 0},
      {@"http://example.com/", kAllowHTTPSchemeFlag, 0},
      {@"https://example.com/", kAllowHTTPSchemeFlag, 0},
      {localhostURLString, 0, kInsecureError},
      {localhostURLString, kAllowLocalhostFlag, 0},
      {fileURLString, 0, kInsecureError},
      {fileURLString, kAllowHTTPSchemeFlag, kInsecureError},
      {fileURLString, kAllowFileSchemeFlag, 0},  // file URL allowed by scheme
      {fileURLString, kAllowLocalhostFlag, 0},   // file URL allowed as localhost
      {NULL, 0, 0},
  };

  GTMSessionFetcherTestBlock testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        testResponse(nil, [NSData data], nil);
      };

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(6, 6);

  for (int i = 0; records[i].urlString; i++) {
    NSString *urlString = records[i].urlString;
    GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURLString:urlString];
    fetcher.testBlock = testBlock;
    if (records[i].flags & kAllowHTTPSchemeFlag) {
      fetcher.allowedInsecureSchemes = @[ @"http" ];
    };
    if (records[i].flags & kAllowFileSchemeFlag) {
      fetcher.allowedInsecureSchemes = @[ @"file" ];
    };
    if (records[i].flags & kAllowLocalhostFlag) {
      fetcher.allowLocalhostRequest = YES;
    }
    NSInteger expectedErrorCode = records[i].errorCode;
    XCTestExpectation *expectation = [self
        expectationWithDescription:[NSString stringWithFormat:@"completion handler: index %d", i]];
    [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
      if (expectedErrorCode == 0) {
        XCTAssertNotNil(data, @"index %i -- %@", i, urlString);
      } else {
        XCTAssertEqual(error.code, expectedErrorCode, @"index %i -- %@ -- %@", i, urlString, error);
      }
      [expectation fulfill];
    }];
  }
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();
}

- (void)testInsecureRequests_WithoutFetcherService {
  _fetcherService = nil;
  [self testInsecureRequests];
}

// Verify that when a fetch fails in failToBeginFetchWithError: after a session has been created,
// the session is properly invalidated and released. Without session invalidation in
// failToBeginFetchWithError:, the NSURLSession created during beginFetch would leak because
// NSURLSession retains its delegate (the fetcher) until the session is invalidated.
//
// This test uses authorization failure as the trigger because it occurs AFTER session creation
// and calls failToBeginFetchWithError:.
// The fetcher is created without a service so it creates its own session with delegate == self,
// which sets _shouldInvalidateSession = YES.
- (void)testFailToBeginFetchCleansUpSession {
  if (!_isServerRunning) return;

  // Create a fetcher WITHOUT a service so the fetcher creates its own non-shared session.
  // When delegate == self in createSessionWithDelegate:, _shouldInvalidateSession is set to YES.
  _fetcherService = nil;
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];

  // Set an authorizer that will fail, triggering failToBeginFetchWithError: after the session
  // has already been created.
  TestAuthorizer *authorizer = [TestAuthorizer syncAuthorizer];
  authorizer.willFailWithError = YES;
  fetcher.authorizer = authorizer;

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    // The fetch should fail with an authorization error.
    XCTAssertNil(data);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects(error.domain, NSURLErrorDomain);
    XCTAssertEqual(error.code, NSURLErrorNotConnectedToInternet);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];

  XCTAssertNil(fetcher.session, @"The session should be nil after failToBeginFetchWithError:; "
                                @"a non-nil session indicates the session was not invalidated, "
                                @"which would cause a retain cycle leak.");
}

- (void)testCollectingMetrics_WithSuccessfulFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  __block NSURLSessionTaskMetrics *collectedMetrics = nil;

  fetcher.metricsCollectionBlock = ^(NSURLSessionTaskMetrics *_Nonnull metrics) {
    collectedMetrics = metrics;
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertNotNil(collectedMetrics);
  XCTAssertEqual(collectedMetrics.transactionMetrics.count, 1);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].fetchStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].connectStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].connectEndDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].requestStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].requestEndDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].responseStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].responseEndDate);
}

- (void)testCollectingMetrics_WithSuccessfulFetch_WithoutFetcherService {
  _fetcherService = nil;
  [self testCollectingMetrics_WithSuccessfulFetch];
}

- (void)testCollectingMetrics_WithWrongFetch_FaildToConnect {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  // Fetch a live, invalid URL
  NSString *badURLString = @"http://localhost:86/";

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:badURLString];

  __block NSURLSessionTaskMetrics *collectedMetrics = nil;
  fetcher.metricsCollectionBlock = ^(NSURLSessionTaskMetrics *_Nonnull metrics) {
    collectedMetrics = metrics;
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNotNil(error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertNotNil(collectedMetrics);
  XCTAssertEqual(collectedMetrics.transactionMetrics.count, 1);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].fetchStartDate);

  // Connetion not established, and therefore the following metrics do not exist.
  XCTAssertNil(collectedMetrics.transactionMetrics[0].connectStartDate);
  XCTAssertNil(collectedMetrics.transactionMetrics[0].connectEndDate);
  XCTAssertNil(collectedMetrics.transactionMetrics[0].requestStartDate);
  XCTAssertNil(collectedMetrics.transactionMetrics[0].requestEndDate);
  XCTAssertNil(collectedMetrics.transactionMetrics[0].responseStartDate);
  XCTAssertNil(collectedMetrics.transactionMetrics[0].responseEndDate);
}

- (void)testCollectingMetrics_WithWrongFetch_FaildToConnect_WithoutFetcherService {
  _fetcherService = nil;
  [self testCollectingMetrics_WithWrongFetch_FaildToConnect];
}

- (void)testCollectingMetrics_WithWrongFetch_BadStatusCode {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  NSString *statusURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                      parameters:@{@"status" : @"400"}];

  GTMSessionFetcher *fetcher = [self fetcherWithURLString:statusURLString];

  __block NSURLSessionTaskMetrics *collectedMetrics = nil;
  XCTestExpectation *metricsExpectation = [self expectationWithDescription:@"metrics collection"];
  fetcher.metricsCollectionBlock = ^(NSURLSessionTaskMetrics *_Nonnull metrics) {
    collectedMetrics = metrics;
    [metricsExpectation fulfill];
  };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNotNil(error);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertNotNil(collectedMetrics);
  XCTAssertEqual(collectedMetrics.transactionMetrics.count, 1);

  // A 400 HTTP response is still a complete response, and therefore these metrics exist.
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].fetchStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].connectStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].connectEndDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].requestStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].requestEndDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].responseStartDate);
  XCTAssertNotNil(collectedMetrics.transactionMetrics[0].responseEndDate);
}

- (void)testCollectingMetrics_WithWrongFetch_BadStatusCode_WithoutFetcherService {
  _fetcherService = nil;
  [self testCollectingMetrics_WithWrongFetch_BadStatusCode];
}

#pragma mark - Test StopFetching Triggers Callbacks (or not)
// -----------------------------------------------------------------------------------------------
// This is a suite of tests that try to ensure that canceling at different points during the
// starting flow of `-beginFetch...` all properly get caught and trigger the callback.
//
// NOTE: There is no need to test Authorizer and UAProvider *together*, instead the tests target
// using `-stopFetching` around the handling of each thing to ensure all cases are covered. If
// combined, handling the inbetween states becomes a race to trying to get calls perfectly timed,
// which is basically impossible.

// Shorthand to run a block on the main queue a little in the future.
static void AsyncOnMainQueueDelayed(dispatch_block_t block) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), block);
}

// Helper that reused a notification test expectation to trigger the fetcher stop call.
- (nonnull XCTestExpectation *)expectationForStartFetchThatStopsFetching:
    (nonnull GTMSessionFetcher *)fetcher {
  GTMSessionFetcher *__weak weakFetcher = fetcher;
  XCTestExpectation *expectation =
      [self expectationForNotification:kGTMSessionFetcherStartedNotification
                                object:fetcher
                               handler:^BOOL(NSNotification *_Nonnull notification) {
                                 XCTAssert(notification.object == weakFetcher);
                                 dispatch_async(dispatch_get_main_queue(), ^{
                                   [weakFetcher stopFetching];
                                 });
                                 return YES;
                               }];
  return expectation;
}

typedef void (^StopFetchingCallbackTestBlock)(GTMSessionFetcher *fetcher);

// Helper that runs the tests that test `-stopFetching` at different points in the fetcher internal
// startup. This is to remove some of the boilerplate from the test cases and hopefully make those
// more clear.
//
// @note At least `preBegin` or `postBegin` _must_ be provided (both can also be), and _one_ of them
//       is expected to call `-stopFetching` on the fetcher for the helper to work.
//
// @param triggersNotifications  If the test should trigger the start/stop notifications.
// @param preBegin               An optional block to run before the `-beginFetch...` call to do
//                               extra work/configuration.
// @param postBegin              An optional block to run right after the `-beginFetch...` call.
//
- (void)
    runStopFetchingCallbackTestWithNotifications:(BOOL)triggersNotifications
                                        preBegin:(nullable StopFetchingCallbackTestBlock)preBegin
                                       postBegin:(nullable StopFetchingCallbackTestBlock)postBegin {
  if (!_isServerRunning) return;

  // Sanity check the usage of this helper.
  XCTAssertTrue(preBegin != nil || postBegin != nil,
                @"preBegin and postBegin can't both be nil, you must provide at least one, and one "
                @"of them has to call `-stopFetching`");

  // If the authorizer/UAProvider/etc is async, then the fetch won't fully begin, and there won't
  // ever be a start notification (and thus stop notification). Likewise, if the fetch is stopped
  // before it even starts, there won't be a notification.
  int expectedStartStopCount = triggersNotifications ? 1 : 0;
  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  // Use a URL that will timeout, so the fetch takes a while so it can always be cancelled.
  NSString *timeoutFileURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                           parameters:@{@"sleep" : @"5"}];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:timeoutFileURLString];
  fetcher.stopFetchingTriggersCompletionHandler = YES;

  // Have an expecation to track the notification on the call back as to help ensure the test has
  // waited for any start/stop notifications to have shown up.
  NS_VALID_UNTIL_END_OF_SCOPE XCTestExpectation *fetcherCallbackNotificationExpectation =
      [self expectationForNotification:kGTMSessionFetcherCompletionInvokedNotification
                                object:fetcher
                               handler:nil];

  if (preBegin) {
    preBegin(fetcher);
  }

  XCTestExpectation *expectation = [self expectationWithDescription:@"Expect to call callback"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data, @"error data unexpected");
    XCTAssertEqual(error.code, GTMSessionFetcherErrorUserCancelled);
    XCTAssertEqualObjects(error.domain, kGTMSessionFetcherErrorDomain);
    [expectation fulfill];
  }];

  if (postBegin) {
    postBegin(fetcher);
  }

  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  // Sanity check the usage of this helper.
  XCTAssertTrue(
      [fetcher userStoppedFetching],
      @"Test case error: `preBegin`/`postBegin` didn't appear to have cause `-stopFetching`");
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchStarted, expectedStartStopCount, @"%@",
                 fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, expectedStartStopCount, @"%@",
                 fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)expectedStartStopCount);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

// Helper that runs the tests that test `-stopFetching` at different points in the fetcher internal
// startup. This is to remove some of the boilerplate from the test cases and hopefully make those
// more clear. Unlink the version above, it does *not* expect the callback to be invoked for the
// `-stopFetching`.
//
// @note At least `preBegin` or `postBegin` _must_ be provided (both can also be), and _one_ of them
//       is expected to call `-stopFetching` on the fetcher for the helper to work.
//
// @param triggersNotifications  If the test should trigger the start/stop notifications.
// @param bypassServiceCheck     If the check that there is a service when not expecting
//                               notifications should be bypassed.
// @param preBegin               An optional block to run before the `-beginFetch...` call to do
//                               extra work/configuration.
// @param postBegin              An optional block to run right after the `-beginFetch...` call.
//
- (void)runStopFetchingNoCallbackTestWithNotifications:(BOOL)triggersNotifications
                                    bypassServiceCheck:(BOOL)bypassServiceCheck
                                              preBegin:
                                                  (nullable StopFetchingCallbackTestBlock)preBegin
                                             postBegin:
                                                 (nullable StopFetchingCallbackTestBlock)postBegin {
  if (!_isServerRunning) return;

  // Sanity check the usage of this helper.
  XCTAssertTrue(preBegin != nil || postBegin != nil,
                @"preBegin and postBegin can't both be nil, you must provide at least one, and one "
                @"of them has to call `-stopFetching`");
  XCTAssertTrue(triggersNotifications || (_fetcherService != nil || bypassServiceCheck),
                @"Must have a fetcherService for the test to be able to detect when things finish");

  // Since the callbacks won't be triggered, there isn't a good way to "wait" to confirm the test
  // has completed unless it triggers the notifications or the test has a fetcher service. If there
  // is a service, then we can enabled the per host limit, and send a second request to that will
  // trigger things that can be used for expectations.
  _fetcherService.maxRunningFetchersPerHost = 1;
  BOOL useChaser = _fetcherService != nil;

  // If the authorizer/UAProvider/etc is async, then the fetch won't fully begin, and there won't
  // ever be a start notification (and thus stop notification). Likewise, if the fetch is stopped
  // before it even starts, there won't be a notification.
  int expectedStartStopCount = (triggersNotifications ? 1 : 0) + (useChaser ? 1 : 0);
  int expectedCompletionCount = useChaser ? 1 : 0;
  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  // Use a URL that will timeout, so the fetch takes a while so it can always be cancelled.
  NSString *timeoutFileURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName
                                                           parameters:@{@"sleep" : @"5"}];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:timeoutFileURLString];
  // Don't set fetcher.stopFetchingTriggersCompletionHandler

  NSString *fileURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *chaser = (useChaser ? [self fetcherWithURLString:fileURLString] : nil);

  // If notification are expected, use an explicit notification expectation for it to sure
  // we've waited long enough for that to show up.
  if (triggersNotifications) {
    [self expectationForNotification:kGTMSessionFetcherStoppedNotification
                              object:fetcher
                             handler:nil];
  }

  if (preBegin) {
    preBegin(fetcher);
  }

  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTFail(@"Should not have been invoked -- data: %@, error: %@", data, error);
  }];
  XCTestExpectation *chaserCompletedNotificationExpectation = nil;
  if (chaser) {
    chaserCompletedNotificationExpectation =
        [self expectationForNotification:kGTMSessionFetcherCompletionInvokedNotification
                                  object:chaser
                                 handler:nil];
    XCTestExpectation *chaserExpecation =
        [self expectationWithDescription:@"Chaser expect to call callback"];
    [chaser beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
      XCTAssertNotNil(data);
      XCTAssertNil(error);
      [chaserExpecation fulfill];
    }];
  }

  if (postBegin) {
    postBegin(fetcher);
  }

  // For the odd cases where there is no chaser and the preBegin/postBegin don't create any
  // expectations, ensure there is one so the wait call is happy.
  XCTestExpectation *dummyExpecation = [self expectationWithDescription:@"dummy"];
  [dummyExpecation fulfill];

  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  // Sanity check the usage of this helper.
  XCTAssertTrue(
      [fetcher userStoppedFetching],
      @"Test case error: `preBegin`/`postBegin` didn't appear to have cause `-stopFetching`");
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Check the notifications.
  XCTAssertEqual(fnctr.fetchCompletionInvoked, expectedCompletionCount, @"%@",
                 fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchStarted, expectedStartStopCount, @"%@",
                 fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, expectedStartStopCount, @"%@",
                 fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, expectedCompletionCount);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)expectedStartStopCount);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)runStopFetchingNoCallbackTestWithNotifications:(BOOL)triggersNotifications
                                              preBegin:
                                                  (nullable StopFetchingCallbackTestBlock)preBegin
                                             postBegin:
                                                 (nullable StopFetchingCallbackTestBlock)postBegin {
  [self runStopFetchingNoCallbackTestWithNotifications:triggersNotifications
                                    bypassServiceCheck:NO
                                              preBegin:preBegin
                                             postBegin:postBegin];
}

- (void)
    runStopFetchingNoCallbackTestBypassServiceCheck:(BOOL)bypassServiceCheck
                                           preBegin:(nullable StopFetchingCallbackTestBlock)preBegin
                                          postBegin:
                                              (nullable StopFetchingCallbackTestBlock)postBegin {
  XCTAssertTrue(bypassServiceCheck, @"Helper should only be used to bypass the service check for "
                                    @"cases where the test can ensure it ends other ways.");
  [self runStopFetchingNoCallbackTestWithNotifications:NO
                                    bypassServiceCheck:bypassServiceCheck
                                              preBegin:preBegin
                                             postBegin:postBegin];
}

#pragma mark -
// -----------------------------------------------------------------------------------------------
// Tests calling `-stopFetching` at different stages, but without the any customization that could
// delay the initial beginning of the fetch.
//
// These are done with and without a service as the early part of the fetch will consult the service
// for doing per host throttling, etc.

- (void)testStopFetchWithCallback_DelayedStop {
  // Wait after the fetch is started and then stop it.
  [self
      runStopFetchingCallbackTestWithNotifications:YES
                                          preBegin:^(GTMSessionFetcher *fetcher) {
                                            [self
                                                expectationForStartFetchThatStopsFetching:fetcher];
                                          }
                                         postBegin:nil];
}

- (void)testStopFetchWithCallback_DelayedStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_DelayedStop];
}

- (void)testStopFetchWithCallback_ImmediateStop {
  // Stop immediately after starting the fetch.
  [self runStopFetchingCallbackTestWithNotifications:YES
                                            preBegin:nil
                                           postBegin:^(GTMSessionFetcher *fetcher) {
                                             [fetcher stopFetching];
                                           }];
}

- (void)testStopFetchWithCallback_ImmediateStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_ImmediateStop];
}

- (void)testStopFetchWithCallback_PreBeginStop {
  // Call to `-stopFetching` before even starting the fetch.
  [self runStopFetchingCallbackTestWithNotifications:NO
                                            preBegin:^(GTMSessionFetcher *fetcher) {
                                              [fetcher stopFetching];
                                            }
                                           postBegin:nil];
}

- (void)testStopFetchWithCallback_PreBeginStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_PreBeginStop];
}

- (void)testStopFetchNoCallback_DelayedStop {
  // Wait after the fetch is started and then stop it.
  [self runStopFetchingNoCallbackTestWithNotifications:YES
                                              preBegin:^(GTMSessionFetcher *fetcher) {
                                                [self expectationForStartFetchThatStopsFetching:
                                                          fetcher];
                                              }
                                             postBegin:nil];
}

- (void)testStopFetchNoCallback_DelayedStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_DelayedStop];
}

- (void)testStopFetchNoCallback_ImmediateStop {
  // Stop immediately after starting the fetch.
  [self runStopFetchingNoCallbackTestWithNotifications:YES
                                              preBegin:nil
                                             postBegin:^(GTMSessionFetcher *fetcher) {
                                               [fetcher stopFetching];
                                             }];
}

- (void)testStopFetchNoCallback_ImmediateStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_ImmediateStop];
}

- (void)testStopFetchNoCallback_PreBeginStop {
  // Call to `-stopFetching` before even starting the fetch.
  [self runStopFetchingNoCallbackTestWithNotifications:NO
                                              preBegin:^(GTMSessionFetcher *fetcher) {
                                                [fetcher stopFetching];
                                              }
                                             postBegin:nil];
}

// Can't do testStopFetchNoCallback_PreBeginStop_WithoutFetcherService since no way to tell when it
// finishes. See comments in runStopFetchingNoCallbackTestWithNotifications:...

#pragma mark -
// -----------------------------------------------------------------------------------------------
// Tests calling `-stopFetching` when using an authorizer but doing the stop *before* the fetch
// is started. This should never result in the authorizer being called no matter how it would have
// actually completed.
// different checks for canceling a fetch could come in during the authorization process.
//
// Note: There is *no* need for versions with and without a service, because the service version
// would just added an extra spot where the stop could get detected, but we keep both for
// completeness.

- (void)testStopFetchWithCallback_AuthNotCalled_PreBeginStop {
  // When stopping the fetch before it is begun, no authenticator should get called as the stop
  // should be handled before the authenticator is invoked.
  [self runStopFetchingCallbackTestWithNotifications:NO
                                            preBegin:^(GTMSessionFetcher *fetcher) {
                                              fetcher.authorizer = [TestAuthorizer syncAuthorizer];
                                              ((TestAuthorizer *)fetcher.authorizer).workBlock = ^{
                                                XCTFail(@"stopFetching called before begin should "
                                                        @"have prevented the authorizer from ever "
                                                        @"being called.");
                                              };

                                              [fetcher stopFetching];
                                            }
                                           postBegin:nil];
}

- (void)testStopFetchWithCallback_AuthNotCalled_PreBeginStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_AuthNotCalled_PreBeginStop];
}

- (void)testStopFetchNoCallback_AuthNotCalled_PreBeginStop {
  // When stopping the fetch before it is begun, no authenticator should get called as the stop
  // should be handled before the authenticator is invoked.
  [self
      runStopFetchingNoCallbackTestBypassServiceCheck:YES
                                             preBegin:^(GTMSessionFetcher *fetcher) {
                                               fetcher.authorizer = [TestAuthorizer syncAuthorizer];
                                               ((TestAuthorizer *)fetcher.authorizer).workBlock = ^{
                                                 XCTFail(@"stopFetching called before begin should "
                                                         @"have prevented the authorizer from ever "
                                                         @"being called.");
                                               };

                                               [fetcher stopFetching];
                                             }
                                            postBegin:nil];
}

- (void)testStopFetchNoCallback_AuthNotCalled_PreBeginStop_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_AuthNotCalled_PreBeginStop];
}

#pragma mark -
// -----------------------------------------------------------------------------------------------
// Tests calling `-stopFetching` at different stages around a synchronous Authorizer to test all the
// different checks for canceling a fetch could come in during the authorization process.
//
// Note: There is *no* need for versions with and without a service, because the service version
// would just added an extra spot where the stop could get detected, but we keep both for
// completeness.

- (void)testStopFetchWithCallback_SyncAuth_StopAfterStarted {
  // Using an Authorizer that calls the completion synchronously, wait after the fetch is started
  // and then stop it.

  // NOTE: This is the same as if there was no authorizer, as the fetch fully starts up before it is
  // stopped.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  [self
      runStopFetchingCallbackTestWithNotifications:YES
                                          preBegin:^(GTMSessionFetcher *fetcher) {
                                            fetcher.authorizer = [TestAuthorizer
                                                syncAuthorizerWithTestExpectation:authExpect];
                                            [self
                                                expectationForStartFetchThatStopsFetching:fetcher];
                                          }
                                         postBegin:nil];
}

- (void)testStopFetchWithCallback_SyncAuth_StopAfterStarted_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_SyncAuth_StopAfterStarted];
}

- (void)testStopFetchWithCallback_SyncAuth_StopAfterBegin {
  // Using an Authorizer that calls the completion synchronously, stop immediately after starting
  // the fetch.

  // NOTE: For SyncAuth, this is the same as the StopAfterStarted case because with SyncAuth, the
  // auth has completed and the fetch as completed by the time things return from beginFetch...

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  [self runStopFetchingCallbackTestWithNotifications:YES
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.authorizer = [TestAuthorizer syncAuthorizerWithTestExpectation:authExpect];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        [fetcher stopFetching];
      }];
}

- (void)testStopFetchWithCallback_SyncAuth_StopAfterBegin_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_SyncAuth_StopAfterBegin];
}

- (void)testStopFetchWithCallback_SyncAuth_StopWithinAuth {
  // Using an Authorizer that calls the completion synchronously, stop within the authorizer to
  // test handling that while continuing the authorization.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  [self runStopFetchingCallbackTestWithNotifications:NO
                                            preBegin:^(GTMSessionFetcher *fetcher) {
                                              fetcher.authorizer = [TestAuthorizer
                                                  syncAuthorizerWithTestExpectation:authExpect];
                                              // As part of authorizing, stop the fetch to it will
                                              // be see as it resumes the fetch.
                                              GTMSessionFetcher *__weak weakFetcher = fetcher;
                                              ((TestAuthorizer *)fetcher.authorizer).workBlock = ^{
                                                [weakFetcher stopFetching];
                                              };
                                            }
                                           postBegin:nil];
}

- (void)testStopFetchWithCallback_SyncAuth_StopWithinAuth_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_SyncAuth_StopWithinAuth];
}

- (void)testStopFetchNoCallback_SyncAuth_StopAfterStarted {
  // Using an Authorizer that calls the completion synchronously, wait after the fetch is started
  // and then stop it.

  // NOTE: This is the same as if there was no authorizer, as the fetch fully starts up before it is
  // stopped.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  [self runStopFetchingNoCallbackTestWithNotifications:YES
                                              preBegin:^(GTMSessionFetcher *fetcher) {
                                                fetcher.authorizer = [TestAuthorizer
                                                    syncAuthorizerWithTestExpectation:authExpect];
                                                [self expectationForStartFetchThatStopsFetching:
                                                          fetcher];
                                              }
                                             postBegin:nil];
}

- (void)testStopFetchNoCallback_SyncAuth_StopAfterStarted_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_SyncAuth_StopAfterStarted];
}

- (void)testStopFetchNoCallback_SyncAuth_StopAfterBegin {
  // Using an Authorizer that calls the completion synchronously, stop immediately after starting
  // the fetch.

  // NOTE: For SyncAuth, this is the same as the StopAfterStarted case because with SyncAuth, the
  // auth has completed and the fetch as completed by the time things return from beginFetch...

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  [self runStopFetchingNoCallbackTestWithNotifications:YES
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.authorizer = [TestAuthorizer syncAuthorizerWithTestExpectation:authExpect];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        [fetcher stopFetching];
      }];
}

- (void)testStopFetchNoCallback_SyncAuth_StopAfterBegin_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_SyncAuth_StopAfterBegin];
}

- (void)testStopFetchNoCallback_SyncAuth_StopWithinAuth {
  // Using an Authorizer that calls the completion synchronously, stop within the authorizer to
  // test handling that while continuing the authorization.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  [self runStopFetchingNoCallbackTestWithNotifications:NO
                                              preBegin:^(GTMSessionFetcher *fetcher) {
                                                fetcher.authorizer = [TestAuthorizer
                                                    syncAuthorizerWithTestExpectation:authExpect];
                                                // As part of authorizing, stop the fetch to it will
                                                // be see as it resumes the fetch.
                                                GTMSessionFetcher *__weak weakFetcher = fetcher;
                                                ((TestAuthorizer *)fetcher.authorizer).workBlock =
                                                    ^{
                                                      [weakFetcher stopFetching];
                                                    };
                                              }
                                             postBegin:nil];
}

// Can't do testStopFetchNoCallback_SyncAuth_StopWithinAuth_WithoutFetcherService since no way to
// tell when it finishes. See comments in runStopFetchingNoCallbackTestWithNotifications:...

#pragma mark -
// -----------------------------------------------------------------------------------------------
// When using an async authorizer, stopping before authorization starts and/or after authorization
// completes is the same as the no authorizer or sync authorizer case, so no need to repeat those
// tests.
//
// Note: There is *no* need for versions with and without a service, because the service version
// would just added an extra spot where the stop could get detected, but we keep both for
// completeness.

- (void)testStopFetchWithCallback_AsyncAuth_StopWithAuthPending {
  // Using an Authorizer that calls the completion asynchronously, trigger the authorization after
  // starting the fetch, then wait the fetch to start before calling `-stopFetching`.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  TestAuthorizer *authorizer = [TestAuthorizer asyncWithBlockedTimeout:1
                                                       testExpectation:authExpect];

  [self runStopFetchingCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.authorizer = authorizer;
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        // NOTE: There is no value in testing these two in reverse order, all that does is open a
        // race within the test to see if the unblocked authorizer could finish before the stop call
        // making the notifications non-deterministic.
        [fetcher stopFetching];
        XCTAssertNil(fetcher.authorizer);  // Cleared by the stop this early in the startup
        [authorizer unblock];
      }];
}

- (void)testStopFetchWithCallback_AsyncAuth_StopWithAuthPending_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_AsyncAuth_StopWithAuthPending];
}

- (void)testStopFetchWithCallback_AsyncAuth_DelayedStopWithAuthPending {
  // Using an Authorizer that calls the completion asynchronously, trigger the authorization after
  // starting the fetch, then wait the fetch to start before calling `-stopFetching`.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  TestAuthorizer *authorizer = [TestAuthorizer asyncWithBlockedTimeout:1
                                                       testExpectation:authExpect];

  [self runStopFetchingCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.authorizer = authorizer;
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        AsyncOnMainQueueDelayed(^{
          // NOTE: There is no value in testing these two in reverse order, all that does is open a
          // race within the test to see if the unblocked authorizer could finish before the stop
          // call making the notifications non-deterministic.
          [fetcher stopFetching];
          XCTAssertNil(fetcher.authorizer);  // Cleared by the stop this early in the startup
          [authorizer unblock];
        });
      }];
}

- (void)testStopFetchWithCallback_AsyncAuth_DelayedStopWithAuthPending_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_AsyncAuth_DelayedStopWithAuthPending];
}

- (void)testStopFetchNoCallback_AsyncAuth_StopWithAuthPending {
  // Using an Authorizer that calls the completion asynchronously, trigger the authorization after
  // starting the fetch, then wait the fetch to start before calling `-stopFetching`.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  TestAuthorizer *authorizer = [TestAuthorizer asyncWithBlockedTimeout:1
                                                       testExpectation:authExpect];

  [self runStopFetchingNoCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.authorizer = authorizer;
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        // NOTE: There is no value in testing these two in reverse order, all that does is open a
        // race within the test to see if the unblocked authorizer could finish before the stop call
        // making the notifications non-deterministic.
        [fetcher stopFetching];
        XCTAssertNil(fetcher.authorizer);  // Cleared by the stop this early in the startup
        [authorizer unblock];
      }];
}

// Can't do testStopFetchNoCallback_AsyncAuth_StopWithAuthPending_WithoutFetcherService since no way
// to tell when it finishes. See comments in runStopFetchingNoCallbackTestWithNotifications:...

- (void)testStopFetchNoCallback_AsyncAuth_DelayedStopWithAuthPending {
  // Using an Authorizer that calls the completion asynchronously, trigger the authorization after
  // starting the fetch, then wait the fetch to start before calling `-stopFetching`.

  XCTestExpectation *authExpect = [self expectationWithDescription:@"Expect for auth block"];
  TestAuthorizer *authorizer = [TestAuthorizer asyncWithBlockedTimeout:1
                                                       testExpectation:authExpect];

  [self runStopFetchingNoCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.authorizer = authorizer;
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        AsyncOnMainQueueDelayed(^{
          // NOTE: There is no value in testing these two in reverse order, all that does is open a
          // race within the test to see if the unblocked authorizer could finish before the stop
          // call making the notifications non-deterministic.
          [fetcher stopFetching];
          XCTAssertNil(fetcher.authorizer);  // Cleared by the stop this early in the startup
          [authorizer unblock];
        });
      }];
}

// Can't do testStopFetchNoCallback_AsyncAuth_DelayedStopWithAuthPending_WithoutFetcherService since
// no way to tell when it finishes. See comments in
// runStopFetchingNoCallbackTestWithNotifications:...

#pragma mark -
// -----------------------------------------------------------------------------------------------
// Tests calling `-stopFetching` at different stages around a UAProvider to test all the different
// checks for canceling a fetch could come in during the delayed UA process process.
//
// Note: There is *no* need for versions with and without a service, because the service version
// would just added an extra spot where the stop could get detected, but we keep both for
// completeness.

- (void)testStopFetchWithCallback_UAProvider_StopAfterStarted {
  // Using a UAProvider, trigger the provider after starting the fetch, then wait for the fetch
  // to start before calling `-stopFetching`.

  // NOTE: This is the same as if there was no UAProvider, as the fetch fully starts up before it is
  // stopped.

  XCTestExpectation *providerExpect =
      [self expectationWithDescription:@"Expect for UAProvider block"];

  // The notifications will fire because after unblocking, the delay allows the fetch to start.
  [self runStopFetchingCallbackTestWithNotifications:YES
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.userAgentProvider =
            [[TestUserAgentBlockProvider alloc] initWithBlockedTimeout:1
                                                        userAgentBlock:^{
                                                          [providerExpect fulfill];
                                                          return @"TestUA";
                                                        }];
        [self expectationForStartFetchThatStopsFetching:fetcher];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        // Trigger the provider to complete.
        [(TestUserAgentBlockProvider *)fetcher.userAgentProvider unblock];
      }];
}

- (void)testStopFetchWithCallback_UAProvider_StopAfterStarted_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_UAProvider_StopAfterStarted];
}

- (void)testStopFetchWithCallback_UAProvider_StopWithProviderPending {
  // Using a UAProvider, stop the fetch before allowing the provider to finish.

  XCTestExpectation *providerExpect =
      [self expectationWithDescription:@"Expect for UAProvider block"];

  [self runStopFetchingCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.userAgentProvider = [[TestUserAgentBlockProvider alloc]
            initWithBlockedTimeout:1 + 1  // Account for the delay before completing
                    userAgentBlock:^{
                      [providerExpect fulfill];
                      return @"TestUA";
                    }];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        // NOTE: There is no value in testing these two in reverse order, all that does is open a
        // race within the test to see if the unblocked authorizer could finish before the stop call
        // making the notifications non-deterministic.
        [fetcher stopFetching];
        [(TestUserAgentBlockProvider *)fetcher.userAgentProvider unblock];
      }];
}

- (void)testStopFetchWithCallback_UAProvider_StopWithProviderPending_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_UAProvider_StopWithProviderPending];
}

- (void)testStopFetchWithCallback_UAProvider_DelayedStopWithProviderPending {
  // Using a UAProvider, stop the fetch before allowing the provider to finish.

  XCTestExpectation *providerExpect =
      [self expectationWithDescription:@"Expect for UAProvider block"];

  [self runStopFetchingCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.userAgentProvider = [[TestUserAgentBlockProvider alloc]
            initWithBlockedTimeout:1 + 1  // Account for the delay before completing
                    userAgentBlock:^{
                      [providerExpect fulfill];
                      return @"TestUA";
                    }];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        AsyncOnMainQueueDelayed(^{
          // NOTE: There is no value in testing these two in reverse order, all that does is open a
          // race within the test to see if the unblocked authorizer could finish before the stop
          // call making the notifications non-deterministic.
          [fetcher stopFetching];
          [(TestUserAgentBlockProvider *)fetcher.userAgentProvider unblock];
        });
      }];
}

- (void)testStopFetchWithCallback_UAProvider_DelayedStopWithProviderPending_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_UAProvider_DelayedStopWithProviderPending];
}

- (void)testStopFetchWithCallback_UAProviderNotCalled_StopBeforeBegin {
  // When stopping the fetch before it is begun, no UAProvider should get called as the stop
  // should be handled before the UAProvider is invoked.
  [self runStopFetchingCallbackTestWithNotifications:NO
                                            preBegin:^(GTMSessionFetcher *fetcher) {
                                              fetcher.userAgentProvider =
                                                  [[TestUserAgentBlockProvider alloc]
                                                      initWithUserAgentBlock:^{
                                                        XCTFail(
                                                            @"stopFetching called before begin "
                                                            @"should have prevented the authorizer "
                                                            @"from ever being called.");
                                                        return @"NotUsed";
                                                      }];
                                              [fetcher stopFetching];
                                            }
                                           postBegin:nil];
}

- (void)testStopFetchWithCallback_UAProviderNotCalled_StopBeforeBegin_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchWithCallback_UAProviderNotCalled_StopBeforeBegin];
}

- (void)testStopFetchNoCallback_UAProvider_StopAfterStarted {
  // Using a UAProvider, trigger the provider after starting the fetch, then wait for the fetch
  // to start before calling `-stopFetching`.

  // NOTE: This is the same as if there was no UAProvider, as the fetch fully starts up before it is
  // stopped.

  XCTestExpectation *providerExpect =
      [self expectationWithDescription:@"Expect for UAProvider block"];

  // The notifications will fire because after unblocking, the delay allows the fetch to start.
  [self runStopFetchingNoCallbackTestWithNotifications:YES
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.userAgentProvider =
            [[TestUserAgentBlockProvider alloc] initWithBlockedTimeout:1
                                                        userAgentBlock:^{
                                                          [providerExpect fulfill];
                                                          return @"TestUA";
                                                        }];
        [self expectationForStartFetchThatStopsFetching:fetcher];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        // Trigger the provider to complete.
        [(TestUserAgentBlockProvider *)fetcher.userAgentProvider unblock];
      }];
}

- (void)testStopFetchNoCallback_UAProvider_StopAfterStarted_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_UAProvider_StopAfterStarted];
}

- (void)testStopFetchNoCallback_UAProvider_StopWithProviderPending {
  // Using a UAProvider, stop the fetch before allowing the provider to finish.

  XCTestExpectation *providerExpect =
      [self expectationWithDescription:@"Expect for UAProvider block"];

  [self runStopFetchingNoCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.userAgentProvider = [[TestUserAgentBlockProvider alloc]
            initWithBlockedTimeout:1 + 1  // Account for the delay before completing
                    userAgentBlock:^{
                      [providerExpect fulfill];
                      return @"TestUA";
                    }];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        // NOTE: There is no value in testing these two in reverse order, all that does is open a
        // race within the test to see if the unblocked authorizer could finish before the stop call
        // making the notifications non-deterministic.
        [fetcher stopFetching];
        [(TestUserAgentBlockProvider *)fetcher.userAgentProvider unblock];
      }];
}

// Can't do testStopFetchNoCallback_UAProvider_StopWithProviderPending_WithoutFetcherService since
// no way to tell when it finishes. See comments in
// runStopFetchingNoCallbackTestWithNotifications:...

- (void)testStopFetchNoCallback_UAProvider_DelayedStopWithProviderPending {
  // Using a UAProvider, stop the fetch before allowing the provider to finish.

  XCTestExpectation *providerExpect =
      [self expectationWithDescription:@"Expect for UAProvider block"];

  [self runStopFetchingNoCallbackTestWithNotifications:NO
      preBegin:^(GTMSessionFetcher *fetcher) {
        fetcher.userAgentProvider = [[TestUserAgentBlockProvider alloc]
            initWithBlockedTimeout:1 + 1  // Account for the delay before completing
                    userAgentBlock:^{
                      [providerExpect fulfill];
                      return @"TestUA";
                    }];
      }
      postBegin:^(GTMSessionFetcher *fetcher) {
        AsyncOnMainQueueDelayed(^{
          // NOTE: There is no value in testing these two in reverse order, all that does is open a
          // race within the test to see if the unblocked authorizer could finish before the stop
          // call making the notifications non-deterministic.
          [fetcher stopFetching];
          [(TestUserAgentBlockProvider *)fetcher.userAgentProvider unblock];
        });
      }];
}

// Can't do testStopFetchNoCallback_UAProvider_DelayedStopWithProviderPending_WithoutFetcherService
// since no way to tell when it finishes. See comments in
// runStopFetchingNoCallbackTestWithNotifications:...

- (void)testStopFetchNoCallback_UAProviderNotCalled_StopBeforeBegin {
  // When stopping the fetch before it is begun, no UAProvider should get called as the stop
  // should be handled before the UAProvider is invoked.
  [self runStopFetchingNoCallbackTestBypassServiceCheck:YES
                                               preBegin:^(GTMSessionFetcher *fetcher) {
                                                 fetcher.userAgentProvider =
                                                     [[TestUserAgentBlockProvider
                                                         alloc] initWithUserAgentBlock:^{
                                                       XCTFail(
                                                           @"stopFetching called before begin "
                                                           @"should have prevented the authorizer "
                                                           @"from ever being called.");
                                                       return @"NotUsed";
                                                     }];
                                                 [fetcher stopFetching];
                                               }
                                              postBegin:nil];
}

- (void)testStopFetchNoCallback_UAProviderNotCalled_StopBeforeBegin_WithoutFetcherService {
  _fetcherService = nil;
  [self testStopFetchNoCallback_UAProviderNotCalled_StopBeforeBegin];
}

#pragma mark - TestBlock Tests

- (void)testFetcherTestBlock {
  // No test server needed.
  _testServer = nil;
  _isServerRunning = NO;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Use the test block to fake fetching our test file.
  //
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];

  NSData *fakedResultData = [@"Snuffle." dataUsingEncoding:NSUTF8StringEncoding];
  NSHTTPURLResponse *fakedResultResponse =
      [[NSHTTPURLResponse alloc] initWithURL:testURL
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:@{@"Bichon" : @"Frise"}];
  NSError *fakedResultError = nil;

  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        XCTAssertEqualObjects(fetcherToTest.request.URL, testURL);
        testResponse(fakedResultResponse, fakedResultData, fakedResultError);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(fakedResultError);
    XCTAssertEqualObjects(data, fakedResultData);
    XCTAssertEqual(fetcher.statusCode, fakedResultResponse.statusCode);
    XCTAssertEqualObjects(fetcher.responseHeaders[@"Bichon"], @"Frise");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetcherTestBlock_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetcherTestBlock];
}

- (void)testFetcherTestBlockFailsWithRetries {
  // No test server needed.
  _testServer = nil;
  _isServerRunning = NO;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(4, 4);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];
  //
  // Fake fetching our test file, failing with an error, including retries.
  //
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];
  fetcher.retryEnabled = YES;
  fetcher.minRetryInterval = 1;
  fetcher.maxRetryInterval = 5;

  NSData *fakedResultData = nil;
  NSHTTPURLResponse *fakedResultResponse =
      [[NSHTTPURLResponse alloc] initWithURL:testURL
                                  statusCode:504  // 504 is a retryable error.
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:@{@"Alaskan" : @"Malamute"}];
  NSError *fakedResultError =
      [NSError errorWithDomain:kGTMSessionFetcherErrorDomain
                          code:504
                      userInfo:@{kGTMSessionFetcherStatusDataKey : @"Oops."}];

  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        XCTAssertEqualObjects(fetcherToTest.request.URL, testURL);
        testResponse(fakedResultResponse, fakedResultData, fakedResultError);
      };

  XCTestExpectation *retryExpectation = [self expectationWithDescription:@"retry block"];
  retryExpectation.expectedFulfillmentCount = 3;
  fetcher.retryBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        // Should retry after 1, 2, 4 seconds.
        response(YES);
        [retryExpectation fulfill];
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertEqualObjects(error.domain, fakedResultError.domain);
    XCTAssertEqual(error.code, fakedResultError.code, @"%@", error);
    XCTAssertEqualObjects(error.userInfo[kGTMSessionFetcherStatusDataKey],
                          fakedResultError.userInfo[kGTMSessionFetcherStatusDataKey]);
    XCTAssertNil(data);
    XCTAssertEqual(fetcher.statusCode, fakedResultResponse.statusCode);
    XCTAssertEqualObjects(fetcher.responseHeaders[@"Alaskan"], @"Malamute");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 4, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 4, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 3);
  XCTAssertEqual(fnctr.retryDelayStopped, 3);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)4);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetcherTestBlockFailsWithRetries_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetcherTestBlockFailsWithRetries];
}

- (void)testFetcherTestBlockSimulateDataCallbacks {
  // No test server needed.
  _testServer = nil;
  _isServerRunning = NO;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(3, 3);

  //
  // Test callbacks for data upload and download.
  //
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  NSData *uploadData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:33];
  NSData *downloadData = [GTMSessionFetcherTestServer generatedBodyDataWithLength:333];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];

  fetcher.bodyData = uploadData;
  NSHTTPURLResponse *fakedResultResponse =
      [[NSHTTPURLResponse alloc] initWithURL:testURL
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:@{@"Aussie" : @"Shepherd"}];
  NSError *fakedResultError = nil;

  __block NSURLAuthenticationChallenge *challengePresented;
  fetcher.challengeBlock =
      ^(GTMSessionFetcher *blockFetcher, NSURLAuthenticationChallenge *challenge,
        GTMSessionFetcherChallengeDispositionBlock dispositionBlock) {
        challengePresented = challenge;

        dispositionBlock(NSURLSessionAuthChallengePerformDefaultHandling, nil);
      };

  __block NSURLResponse *initialResponse;
  fetcher.didReceiveResponseBlock =
      ^(NSURLResponse *response,
        GTMSessionFetcherDidReceiveResponseDispositionBlock dispositionBlock) {
        XCTAssertNil(initialResponse);
        initialResponse = response;
        dispositionBlock(NSURLSessionResponseAllow);
      };

  __block int64_t bytesSentSum = 0;
  __block int64_t lastTotalBytesSent = 0;
  int64_t expectedTotalBytesWritten = (int64_t)uploadData.length;

  fetcher.sendProgressBlock =
      ^(int64_t bytesSent, int64_t totalBytesSent, int64_t totalBytesExpectedToSend) {
        bytesSentSum += bytesSent;
        lastTotalBytesSent = totalBytesSent;
        XCTAssertEqual(totalBytesExpectedToSend, expectedTotalBytesWritten);
      };

  __block int64_t bytesReceivedSum = 0;
  __block int64_t lastTotalBytesReceived = 0;
  int64_t expectedTotalBytesReceived = (int64_t)downloadData.length;

  fetcher.receivedProgressBlock = ^(int64_t bytesReceived, int64_t totalBytesReceived) {
    bytesReceivedSum += bytesReceived;
    lastTotalBytesReceived = totalBytesReceived;
  };

  __block NSCachedURLResponse *proposedResponseToCache;
  fetcher.willCacheURLResponseBlock = ^(NSCachedURLResponse *responseProposed,
                                        GTMSessionFetcherWillCacheURLResponseResponse response) {
    proposedResponseToCache = responseProposed;
    response(responseProposed);
  };

  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        testResponse(fakedResultResponse, downloadData, fakedResultError);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"data completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(error);
    XCTAssertEqualObjects(data, downloadData);

    XCTAssertEqual(bytesSentSum, expectedTotalBytesWritten);
    XCTAssertEqual(lastTotalBytesSent, expectedTotalBytesWritten);

    XCTAssertEqual(bytesReceivedSum, expectedTotalBytesReceived);
    XCTAssertEqual(lastTotalBytesReceived, expectedTotalBytesReceived);

    XCTAssertEqualObjects(challengePresented.protectionSpace.host, testURL.host);
    XCTAssertEqualObjects(initialResponse, fetcher.response);

    XCTAssertEqualObjects(proposedResponseToCache.response, fetcher.response);
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Now test file upload and download.
  //
  fetcher = [self fetcherWithURL:testURL];

  NSURL *uploadFileURL = [self temporaryFileURLWithBaseName:@"TestBlockUpload"];
  NSURL *downloadFileURL = [self temporaryFileURLWithBaseName:@"TestBlockDownload"];
  XCTAssertTrue([uploadData writeToURL:uploadFileURL atomically:YES]);
  XCTAssertTrue([downloadData writeToURL:downloadFileURL atomically:YES]);

  fetcher.bodyFileURL = uploadFileURL;
  fetcher.destinationFileURL = downloadFileURL;

  bytesSentSum = 0;
  lastTotalBytesSent = 0;
  expectedTotalBytesWritten = (int64_t)uploadData.length;

  fetcher.sendProgressBlock =
      ^(int64_t bytesWritten, int64_t totalBytesWritten, int64_t totalBytesExpectedToWrite) {
        bytesSentSum += bytesWritten;
        lastTotalBytesSent = totalBytesWritten;
        XCTAssertEqual(totalBytesExpectedToWrite, expectedTotalBytesWritten);
      };

  bytesReceivedSum = 0;
  lastTotalBytesReceived = 0;
  expectedTotalBytesReceived = (int64_t)downloadData.length;

  fetcher.downloadProgressBlock = ^(int64_t bytesDownloaded, int64_t totalBytesDownloaded,
                                    int64_t totalBytesExpectedToDownload) {
    bytesReceivedSum += bytesDownloaded;
    lastTotalBytesReceived = totalBytesDownloaded;
    XCTAssertEqual(totalBytesExpectedToDownload, expectedTotalBytesReceived);
  };

  fakedResultError = nil;
  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        testResponse(fakedResultResponse, downloadData, fakedResultError);
      };

  expectation = [self expectationWithDescription:@"file completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNil(data);

    NSData *dataFromFile = [NSData dataWithContentsOfURL:downloadFileURL];
    XCTAssertEqualObjects(dataFromFile, downloadData);

    XCTAssertEqual(bytesSentSum, expectedTotalBytesWritten);
    XCTAssertEqual(lastTotalBytesSent, expectedTotalBytesWritten);

    XCTAssertEqual(bytesReceivedSum, expectedTotalBytesReceived);
    XCTAssertEqual(lastTotalBytesReceived, expectedTotalBytesReceived);
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  [self removeTemporaryFileURL:uploadFileURL];
  [self removeTemporaryFileURL:downloadFileURL];

  //
  // Now test stream upload, and the data accumulation callback.
  //
  fetcher = [self fetcherWithURL:testURL];

  fetcher.bodyStreamProvider = ^(GTMSessionFetcherBodyStreamProviderResponse response) {
    NSInputStream *stream = [NSInputStream inputStreamWithData:uploadData];
    response(stream);
  };

  NSMutableData *accumulatedData = [NSMutableData data];
  fetcher.accumulateDataBlock = ^(NSData *downloadChunk) {
    if (downloadChunk) {
      [accumulatedData appendData:downloadChunk];
    } else {
      [accumulatedData setLength:0];
    }
  };

  bytesSentSum = 0;
  lastTotalBytesSent = 0;
  expectedTotalBytesWritten = (int64_t)uploadData.length;

  fetcher.sendProgressBlock =
      ^(int64_t bytesWritten, int64_t totalBytesWritten, int64_t totalBytesExpectedToWrite) {
        bytesSentSum += bytesWritten;
        lastTotalBytesSent = totalBytesWritten;
        XCTAssertEqual(totalBytesExpectedToWrite, expectedTotalBytesWritten);
      };

  fakedResultError = nil;
  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        testResponse(fakedResultResponse, downloadData, fakedResultError);
      };

  expectation = [self expectationWithDescription:@"stream completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNil(data);
    XCTAssertEqualObjects(accumulatedData, downloadData);

    XCTAssertEqual(bytesSentSum, expectedTotalBytesWritten);
    XCTAssertEqual(lastTotalBytesSent, expectedTotalBytesWritten);

    XCTAssertEqual(bytesReceivedSum, expectedTotalBytesReceived);
    XCTAssertEqual(lastTotalBytesReceived, expectedTotalBytesReceived);
    [expectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  // Ensure all expected fetchers have stopped so they don't interfere with other tests.
  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();
}

- (void)testFetcherTestBlockSimulateStreamingDataChunks_defaultIsOneStreamedChunk {
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];
  [self accumulateBlockTestHelperWithFetcher:fetcher
                                         url:testURL
                         generatedDataLength:333
                           expectedCallCount:1];
}

- (void)testFetcherTestBlockSimulateStreamingDataChunks_handlesMultipleStreamedChunks {
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];
  fetcher.testBlockAccumulateDataChunkCount = 10;
  [self accumulateBlockTestHelperWithFetcher:fetcher
                                         url:testURL
                         generatedDataLength:333
                           expectedCallCount:10];
}

- (void)testFetcherTestBlockSimulateStreamingDataChunks_handlesDataEvenlyDivisbleByChunkCount {
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];
  fetcher.testBlockAccumulateDataChunkCount = 10;
  [self accumulateBlockTestHelperWithFetcher:fetcher
                                         url:testURL
                         generatedDataLength:300
                           expectedCallCount:10];
}

- (void)testFetcherTestBlockSimulateStreamingDataChunks_treatsChunkCountOfZeroAsOne {
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];
  fetcher.testBlockAccumulateDataChunkCount = 0;
  [self accumulateBlockTestHelperWithFetcher:fetcher
                                         url:testURL
                         generatedDataLength:333
                           expectedCallCount:1];
}

- (void)testFetcherTestBlockSimulateStreamingWithAccumulateDataBlock_sendsOneChunkForOneByteArray {
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];
  fetcher.testBlockAccumulateDataChunkCount = 10;
  [self accumulateBlockTestHelperWithFetcher:fetcher
                                         url:testURL
                         generatedDataLength:1
                           expectedCallCount:1];
}

// Simulates streaming download data via the accumulate block.
- (void)accumulateBlockTestHelperWithFetcher:(GTMSessionFetcher *)fetcher
                                         url:(NSURL *)testURL
                         generatedDataLength:(NSUInteger)generatedDataLength
                           expectedCallCount:(NSUInteger)expectedCallCount {
  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  NSData *downloadData =
      [GTMSessionFetcherTestServer generatedBodyDataWithLength:generatedDataLength];

  __block int64_t bytesReceivedSum = 0;
  __block int64_t lastTotalBytesReceived = 0;
  __block int64_t expectedTotalBytesReceived = (int64_t)downloadData.length;

  fetcher.receivedProgressBlock = ^(int64_t bytesReceived, int64_t totalBytesReceived) {
    bytesReceivedSum += bytesReceived;
    lastTotalBytesReceived = totalBytesReceived;
  };

  NSMutableData *accumulatedData = [NSMutableData data];
  __block NSUInteger accumulateDataBlockCallCount = 0;
  fetcher.accumulateDataBlock = ^(NSData *downloadChunk) {
    [accumulatedData appendData:downloadChunk];
    accumulateDataBlockCallCount++;
  };

  NSHTTPURLResponse *fakedResultResponse =
      [[NSHTTPURLResponse alloc] initWithURL:testURL
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:@{@"Aussie" : @"Shepherd"}];
  NSError *fakedResultError = nil;
  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        testResponse(fakedResultResponse, downloadData, fakedResultError);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"stream download fetch"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(error);
    XCTAssertNil(data);
    XCTAssertEqualObjects(accumulatedData, downloadData);

    XCTAssertEqual(accumulateDataBlockCallCount, expectedCallCount);

    XCTAssertEqual(bytesReceivedSum, expectedTotalBytesReceived);
    XCTAssertEqual(lastTotalBytesReceived, expectedTotalBytesReceived);
    [expectation fulfill];
  }];

  // Since this is a helper method, wait on the specific expectation rather than all.
  [self waitForExpectations:@[ expectation ] timeout:_timeoutInterval];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();
}

- (void)testFetcherTestBlockSimulateDataCallbacks_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetcherTestBlockSimulateDataCallbacks];
}

- (void)testFetcherTestBlockDoesNotCallDidReceiveResponse_WithNilResponse {
  // No test server needed.
  _testServer = nil;
  _isServerRunning = NO;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];
  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];

  NSError *fakedResultError =
      [NSError errorWithDomain:kGTMSessionFetcherErrorDomain
                          code:504
                      userInfo:@{kGTMSessionFetcherStatusDataKey : @"Oops."}];

  fetcher.didReceiveResponseBlock =
      ^(NSURLResponse *response,
        GTMSessionFetcherDidReceiveResponseDispositionBlock dispositionBlock) {
        XCTFail(@"didReceiveResponseBlock should not be called.");
      };

  fetcher.testBlock =
      ^(GTMSessionFetcher *fetcherToTest, GTMSessionFetcherTestResponse testResponse) {
        XCTAssertEqualObjects(fetcherToTest.request.URL, testURL);
        testResponse(nil, nil, fakedResultError);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNotNil(error);
    XCTAssertNil(data);
    XCTAssertEqual(fetcher.statusCode, 0);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testFetcherGlobalTestBlock {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(2, 2);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  //
  // Use the test block to fake fetching our test file.
  //
  NSURL *testURL = [NSURL URLWithString:@"http://test.example.com/foo"];

  GTMSessionFetcher *fetcher = [self fetcherWithURL:testURL];

  NSData *fakedResultData = [@"Snuffle." dataUsingEncoding:NSUTF8StringEncoding];
  NSHTTPURLResponse *fakedResultResponse =
      [[NSHTTPURLResponse alloc] initWithURL:testURL
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:@{@"Bichon" : @"Frise"}];
  NSError *fakedResultError = nil;

  [GTMSessionFetcher setGlobalTestBlock:^(GTMSessionFetcher *fetcherToTest,
                                          GTMSessionFetcherTestResponse testResponse) {
    if ([fetcherToTest.request.URL.host isEqual:@"test.example.com"]) {
      testResponse(fakedResultResponse, fakedResultData, fakedResultError);
    } else {
      // Actually do the fetch against the test server.
      testResponse(nil, nil, nil);
    }
  }];

  //
  // First fetch should be handled by the test block.
  //
  XCTestExpectation *expectation = [self expectationWithDescription:@"test block fetch"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(fakedResultError);
    XCTAssertEqualObjects(data, fakedResultData);
    XCTAssertEqual(fetcher.statusCode, fakedResultResponse.statusCode);
    XCTAssertEqualObjects(fetcher.responseHeaders[@"Bichon"], @"Frise");
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  //
  // Second fetch should reach the http server.
  //
  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];

  fetcher = [self fetcherWithURLString:localURLString];
  fetcher.allowLocalhostRequest = YES;

  expectation = [self expectationWithDescription:@"http server fetch"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 2, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 2, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 2);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)2);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif

  [GTMSessionFetcher setGlobalTestBlock:nil];
}

- (void)testFetcherGlobalTestBlock_WithoutFetcherService {
  _fetcherService = nil;
  [self testFetcherGlobalTestBlock];
}

#pragma mark - Redirect URL Tests

// Test building the redirect URL from the original request URL and redirect request URL to ensure
// that any scheme changes aside from "http" to "https" are disallowed.
- (void)testFetcherRedirectURLHandling {
  NSArray<NSArray<NSString *> *> *testCases = @[
    @[ @"http://original_host/", @"http://redirect_host/", @"http://redirect_host/" ],
    @[ @"https://original_host/", @"https://redirect_host/", @"https://redirect_host/" ],
    // Insecure to secure = allowed.
    @[ @"http://original_host/", @"https://redirect_host/", @"https://redirect_host/" ],
    // Secure to insecure = disallowed.
    @[ @"https://original_host/", @"http://redirect_host/", @"https://redirect_host/" ],
    // Arbitrary change = disallowed. This really shouldn't happen since there
    // would be a redirect from a server to a different protocol.
    @[ @"http://original_host/", @"fake://redirect_host/", @"http://redirect_host/" ],
    // Validate the behavior of nil URLs in the redirect. This should not happen under
    // real conditions, but iOS 17 (and the related OSes) changes their behavior for
    // +[NSURL URLWithString:] for invalid characters, and what used to be a otherwise
    // malformed URL now gets the characters encoded. This maintains the testing of
    // the internal helper for these cases, but since the helper is only calls from
    // an NSURLSession redirect handing, that path should never really see these
    // sort of cases.
    @[ @"[nil]", @"https://redirect_host/", @"https://redirect_host/" ],
    @[ @"http://original_host/", @"[nil]", @"http://original_host/" ],
  ];

  NSURL * (^toNSURL)(NSString *) = ^NSURL *(NSString *s) {
    return [s isEqual:@"[nil]"] ? nil : [NSURL URLWithString:s];
  };

  for (NSArray<NSString *> *testCase in testCases) {
    NSURL *redirectURL = [GTMSessionFetcher redirectURLWithOriginalRequestURL:toNSURL(testCase[0])
                                                           redirectRequestURL:toNSURL(testCase[1])];
    XCTAssertEqualObjects(redirectURL, [NSURL URLWithString:testCase[2]]);
  }
}

// Guard against a data race / use-after-free when -stopFetching (which clears callback block
// properties via -releaseCallbacks outside @synchronized(self)) runs concurrently with
// NSURLSession delegate methods reading those callback blocks on the session delegate queue.
// Blocks capture mutable state so they are heap-allocated (__NSMallocBlock__) and subject to
// deallocation when released by -stopFetching.
- (void)testConcurrentDelegateCallbacksAndStopFetching {
  NSURL *testURL = [NSURL URLWithString:@"https://example.com/test"];
  NSHTTPURLResponse *fakeResponse = [[NSHTTPURLResponse alloc] initWithURL:testURL
                                                                statusCode:200
                                                               HTTPVersion:@"HTTP/1.1"
                                                              headerFields:nil];
  NSData *fakeData = [@"hello" dataUsingEncoding:NSUTF8StringEncoding];
  NSCachedURLResponse *fakeCachedResponse =
      [[NSCachedURLResponse alloc] initWithResponse:fakeResponse data:fakeData];
  NSURLProtectionSpace *fakeSpace =
      [[NSURLProtectionSpace alloc] initWithHost:@"example.com"
                                            port:443
                                        protocol:NSURLProtectionSpaceHTTPS
                                           realm:nil
                            authenticationMethod:NSURLAuthenticationMethodDefault];
  NSURLAuthenticationChallenge *fakeChallenge =
      [[NSURLAuthenticationChallenge alloc] initWithProtectionSpace:fakeSpace
                                                 proposedCredential:nil
                                                previousFailureCount:0
                                                    failureResponse:nil
                                                              error:nil
                                                             sender:(id)self];
  NSURLSession *dummySession = [NSURLSession sharedSession];
  NSURLSessionDataTask *dummyDataTask = [dummySession dataTaskWithURL:testURL];
  NSURLSessionDownloadTask *dummyDownloadTask = [dummySession downloadTaskWithURL:testURL];

  dispatch_queue_t concurrentQueue =
      dispatch_queue_create("com.google.GTMSessionFetcher.raceTest", DISPATCH_QUEUE_CONCURRENT);
  dispatch_queue_t callbackQueue =
      dispatch_queue_create("com.google.GTMSessionFetcher.callback", DISPATCH_QUEUE_SERIAL);

  const int kIterations = 200;
  for (int i = 0; i < kIterations; i++) {
    @autoreleasepool {
      GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURL:testURL];
      fetcher.callbackQueue = callbackQueue;

      // Capture a mutable object in each block so ARC allocates __NSMallocBlock__ instances on the
      // heap that are freed when -stopFetching releases its callback blocks.
      NSMutableData *capturedState = [NSMutableData dataWithLength:64];
      fetcher.didReceiveResponseBlock = ^(NSURLResponse *response,
                                          GTMSessionFetcherDidReceiveResponseDispositionBlock disp) {
        [capturedState length];
        disp(NSURLSessionResponseAllow);
      };
      fetcher.accumulateDataBlock = ^(NSData *buffer) {
        [capturedState length];
      };
      fetcher.receivedProgressBlock = ^(int64_t bytesWritten, int64_t totalBytesWritten) {
        [capturedState length];
      };
      fetcher.sendProgressBlock = ^(int64_t bytesSent, int64_t totalSent, int64_t expected) {
        [capturedState length];
      };
      fetcher.downloadProgressBlock = ^(int64_t written, int64_t total, int64_t expected) {
        [capturedState length];
      };
      fetcher.willCacheURLResponseBlock =
          ^(NSCachedURLResponse *proposed, GTMSessionFetcherWillCacheURLResponseResponse resp) {
            [capturedState length];
            resp(proposed);
          };
      fetcher.retryBlock =
          ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse resp) {
            [capturedState length];
            resp(NO);
          };
      fetcher.challengeBlock =
          ^(GTMSessionFetcher *f, NSURLAuthenticationChallenge *ch,
            void (^dispHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
            [capturedState length];
            dispHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
          };

      dispatch_group_t group = dispatch_group_create();
      dispatch_semaphore_t readySemaphore = dispatch_semaphore_create(0);
      dispatch_semaphore_t goSemaphore = dispatch_semaphore_create(0);
      const int64_t kTimeoutNanoseconds = 10 * NSEC_PER_SEC;

      dispatch_group_async(group, concurrentQueue, ^{
        dispatch_semaphore_signal(readySemaphore);
        dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, kTimeoutNanoseconds);
        XCTAssertEqual(dispatch_semaphore_wait(goSemaphore, timeout), 0);
        [fetcher stopFetching];
      });

      dispatch_group_async(group, concurrentQueue, ^{
        dispatch_semaphore_signal(readySemaphore);
        dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, kTimeoutNanoseconds);
        XCTAssertEqual(dispatch_semaphore_wait(goSemaphore, timeout), 0);
        id<NSURLSessionDataDelegate, NSURLSessionDownloadDelegate> sessionDelegate =
            (id<NSURLSessionDataDelegate, NSURLSessionDownloadDelegate>)fetcher;
        [sessionDelegate URLSession:dummySession
                           dataTask:dummyDataTask
                 didReceiveResponse:fakeResponse
                  completionHandler:^(NSURLSessionResponseDisposition disposition){
                  }];
        [sessionDelegate URLSession:dummySession
                               task:dummyDataTask
                    didSendBodyData:10
                     totalBytesSent:10
           totalBytesExpectedToSend:100];
        [sessionDelegate URLSession:dummySession dataTask:dummyDataTask didReceiveData:fakeData];
        [sessionDelegate URLSession:dummySession
                           dataTask:dummyDataTask
                  willCacheResponse:fakeCachedResponse
                  completionHandler:^(NSCachedURLResponse *cachedResponse){
                  }];
        [sessionDelegate URLSession:dummySession
                       downloadTask:dummyDownloadTask
                       didWriteData:10
                  totalBytesWritten:10
          totalBytesExpectedToWrite:100];
        [sessionDelegate URLSession:dummySession
                               task:dummyDataTask
                didReceiveChallenge:fakeChallenge
                  completionHandler:^(NSURLSessionAuthChallengeDisposition disposition,
                                      NSURLCredential *credential){
                  }];
      });

      // Wait for both worker blocks to be scheduled, then release them simultaneously.
      dispatch_time_t readyTimeout = dispatch_time(DISPATCH_TIME_NOW, kTimeoutNanoseconds);
      XCTAssertEqual(dispatch_semaphore_wait(readySemaphore, readyTimeout), 0);
      XCTAssertEqual(dispatch_semaphore_wait(readySemaphore, readyTimeout), 0);
      dispatch_semaphore_signal(goSemaphore);
      dispatch_semaphore_signal(goSemaphore);

      dispatch_time_t groupTimeout = dispatch_time(DISPATCH_TIME_NOW, kTimeoutNanoseconds);
      XCTAssertEqual(dispatch_group_wait(group, groupTimeout), 0);
      dispatch_sync(callbackQueue, ^{
                    });
    }
  }
}

// Test checking same-origin URL comparison for redirects to ensure sensitive credentials are only
// preserved when redirecting to the same origin (or secure HTTPS upgrade on same host and port).
- (void)testFetcherIsSameOriginURLHandling {
  NSArray<NSArray<id> *> *testCases = @[
    // Same origin (http, same host, default port)
    @[ @"http://example.com/path1", @"http://example.com/path2", @YES ],
    // Same origin (https, same host, default port)
    @[ @"https://example.com/path1", @"https://example.com/path2", @YES ],
    // Same origin (explicit default port)
    @[ @"https://example.com:443/path1", @"https://example.com/path2", @YES ],
    @[ @"http://example.com:80/path1", @"http://example.com/path2", @YES ],
    // Same origin (custom port)
    @[ @"https://example.com:8443/path1", @"https://example.com:8443/path2", @YES ],
    @[ @"https://example.com/path1", @"https://example.com:8443/path2", @NO ],
    @[ @"https://example.com:8443/path2", @"https://example.com/path1", @NO ],
    // Case-insensitive host comparison
    @[ @"https://EXAMPLE.COM/path1", @"https://example.com/path2", @YES ],
    // HTTPS upgrade on same host (default ports)
    @[ @"http://example.com/path1", @"https://example.com/path2", @YES ],
    @[ @"http://example.com:80/path1", @"https://example.com:443/path2", @YES ],
    @[ @"http://example.com:8443/path1", @"https://example.com:8443/path2", @YES ],
    // HTTPS to HTTP downgrade -> disallowed
    @[ @"https://example.com/path1", @"http://example.com/path2", @NO ],
    // Different hosts -> cross-origin
    @[ @"https://example.com/path1", @"https://other.com/path2", @NO ],
    @[ @"https://example.com/path1", @"https://sub.example.com/path2", @NO ],
    // Different ports -> cross-origin
    @[ @"https://example.com:8443/path1", @"https://example.com:9443/path2", @NO ],
    @[ @"http://example.com:8080/path1", @"http://example.com:8081/path2", @NO ],
    // Different schemes
    @[ @"http://example.com/path1", @"mailto:foo@example.com", @NO ],
    @[ @"mailto:foo@example.com", @"https://example.com/path2", @NO ],
    @[ @"foo://example.com/path1", @"bar://example.com/path2", @NO ],
    // Odd schemes
    @[ @"foo://example.com/path1", @"foo://example.com/path2", @YES ],
    @[ @"foo://example.com:123/path1", @"foo://example.com:123/path2", @YES ],
    @[ @"foo://example.com:123/path1", @"foo://example.com/path2", @NO ],
    @[ @"foo://example.com/path1", @"foo://example.com:123/path2", @NO ],
    @[ @"foo://example.com:123/path1", @"foo://example.com:456/path2", @NO ],
    // Empty host / hostless URLs -> NO
    @[ @"file:///path1", @"file:///path2", @NO ],
    @[ @"http:///path1", @"http:///path2", @NO ],
    // Nil URLs -> NO
    @[ @"[nil]", @"https://example.com/", @NO ],
    @[ @"https://example.com/", @"[nil]", @NO ],
  ];

  NSURL * (^toNSURL)(NSString *) = ^NSURL *(NSString *s) {
    return [s isEqual:@"[nil]"] ? nil : [NSURL URLWithString:s];
  };

  for (NSArray<id> *testCase in testCases) {
    BOOL isSameOrigin = [GTMSessionFetcher isSameOriginWithOriginalURL:toNSURL(testCase[0])
                                                           redirectURL:toNSURL(testCase[1])];
    XCTAssertEqual(isSameOrigin, [testCase[2] boolValue], @"Failed for %@ -> %@", testCase[0],
                   testCase[1]);
  }
}

#pragma mark - Receive Data Exception Tests

- (void)testReceiveDataAllocationExceptionCancelsAndFailsFetch {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(1, 1);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.allowLocalhostRequest = YES;

  __block BOOL receivedProgressCalled = NO;
  fetcher.receivedProgressBlock = ^(int64_t bytesWritten, int64_t totalBytesWritten) {
    receivedProgressCalled = YES;
  };

  __block __weak NSData *weakBuffer = nil;
  __weak GTMSessionFetcher *weakFetcher = fetcher;
  fetcher.didReceiveResponseBlock =
      ^(NSURLResponse *response,
        GTMSessionFetcherDidReceiveResponseDispositionBlock dispositionBlock) {
        GTMSessionFetcher *strongFetcher = weakFetcher;
        XCTAssertNotNil(strongFetcher);
        @autoreleasepool {
          TestThrowingMutableData *throwingData = [[TestThrowingMutableData alloc] init];
          [strongFetcher setDownloadedData:throwingData];
          weakBuffer = strongFetcher.downloadedData;
          XCTAssertNotNil(weakBuffer);
        }
        dispositionBlock(NSURLSessionResponseAllow);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    XCTAssertNil(data);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects(error.domain, kGTMSessionFetcherErrorDomain);
    XCTAssertEqual(error.code, GTMSessionFetcherErrorDownloadFailed);
    XCTAssertTrue([error.localizedDescription containsString:@"Failed to grow buffer"], @"%@",
                  error);
    XCTAssertNil(fetcher.downloadedData);
    XCTAssertEqual(fetcher.downloadedLength, 0);
    XCTAssertNil(weakBuffer);
    XCTAssertFalse(receivedProgressCalled);
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(fnctr.fetchStarted, 1, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 1, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 0);
  XCTAssertEqual(fnctr.retryDelayStopped, 0);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)1);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testReceiveDataAllocationExceptionRetryClearsRecordedError {
  if (!_isServerRunning) return;

  CREATE_START_STOP_NOTIFICATION_EXPECTATIONS(2, 2);

  FetcherNotificationsCounter *fnctr = [[FetcherNotificationsCounter alloc] init];

  NSString *localURLString = [self localURLStringToTestFileName:kGTMGettysburgFileName];
  GTMSessionFetcher *fetcher = [self fetcherWithURLString:localURLString];
  fetcher.allowLocalhostRequest = YES;
  fetcher.retryEnabled = YES;
  fetcher.minRetryInterval = 0.01;

  __block NSUInteger responseCount = 0;
  __weak GTMSessionFetcher *weakFetcher = fetcher;
  fetcher.didReceiveResponseBlock =
      ^(NSURLResponse *response,
        GTMSessionFetcherDidReceiveResponseDispositionBlock dispositionBlock) {
        responseCount++;
        if (responseCount == 1) {
          GTMSessionFetcher *strongFetcher = weakFetcher;
          XCTAssertNotNil(strongFetcher);
          TestThrowingMutableData *throwingData = [[TestThrowingMutableData alloc] init];
          [strongFetcher setDownloadedData:throwingData];
        }
        dispositionBlock(NSURLSessionResponseAllow);
      };

  __block NSUInteger retryBlockCalls = 0;
  fetcher.retryBlock =
      ^(BOOL suggestedWillRetry, NSError *error, GTMSessionFetcherRetryResponse response) {
        retryBlockCalls++;
        XCTAssertFalse(suggestedWillRetry);
        XCTAssertEqualObjects(error.domain, kGTMSessionFetcherErrorDomain);
        XCTAssertEqual(error.code, GTMSessionFetcherErrorDownloadFailed);
        response(retryBlockCalls == 1);
      };

  XCTestExpectation *expectation = [self expectationWithDescription:@"retry completion handler"];
  [fetcher beginFetchWithCompletionHandler:^(NSData *data, NSError *error) {
    [self assertSuccessfulGettysburgFetchWithFetcher:fetcher data:data error:error];
    [expectation fulfill];
  }];
  [self waitForExpectationsWithTimeout:_timeoutInterval handler:nil];
  [self assertCallbacksReleasedForFetcher:fetcher];

  WAIT_FOR_START_STOP_NOTIFICATION_EXPECTATIONS();

  XCTAssertEqual(responseCount, (NSUInteger)2);
  XCTAssertEqual(retryBlockCalls, (NSUInteger)1);
  XCTAssertEqual(fnctr.fetchStarted, 2, @"%@", fnctr.fetchersStartedDescriptions);
  XCTAssertEqual(fnctr.fetchStopped, 2, @"%@", fnctr.fetchersStoppedDescriptions);
  XCTAssertEqual(fnctr.fetchCompletionInvoked, 1);
  XCTAssertEqual(fnctr.retryDelayStarted, 1);
  XCTAssertEqual(fnctr.retryDelayStopped, 1);
#if GTM_BACKGROUND_TASK_FETCHING
  [self waitForBackgroundTaskEndedNotifications:fnctr];
  XCTAssertEqual(fnctr.backgroundTasksStarted.count, (NSUInteger)2);
  XCTAssertEqualObjects(fnctr.backgroundTasksStarted, fnctr.backgroundTasksEnded);
#endif
}

- (void)testReceiveDataAllocationExceptionReleasesBufferIgnoresFurtherChunksAndHandlesCompletion {
  NSURL *testURL = [NSURL URLWithString:@"https://example.com/large"];
  NSHTTPURLResponse *fakeResponse = [[NSHTTPURLResponse alloc] initWithURL:testURL
                                                                statusCode:200
                                                               HTTPVersion:@"HTTP/1.1"
                                                              headerFields:nil];
  NSURLSession *dummySession = [NSURLSession sharedSession];
  NSData *chunk1 = [@"first" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *chunk2 = [@"second" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *chunk3 = [@"third" dataUsingEncoding:NSUTF8StringEncoding];

  dispatch_queue_t callbackQueue =
      dispatch_queue_create("com.google.GTMSessionFetcher.receiveDataExceptionTest",
                            DISPATCH_QUEUE_SERIAL);

  // Part 1: Verify buffer release, single cancellation outside @synchronized(self), ignoring
  // subsequent chunks, and surfacing the recorded error even if didCompleteWithError: gets nil.
  {
    GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURL:testURL];
    fetcher.callbackQueue = callbackQueue;

    __weak NSData *weakBuffer = nil;
    @autoreleasepool {
      TestThrowingMutableData *throwingData = [[TestThrowingMutableData alloc] init];
      throwingData.successfulAppendsBeforeThrow = 1;
      [fetcher setDownloadedData:throwingData];
      weakBuffer = fetcher.downloadedData;
      XCTAssertNotNil(weakBuffer);
    }

    NSURLSessionDataTask *realTask = [dummySession dataTaskWithURL:testURL];
    TestCancellableDataTaskProxy *taskProxy =
        [TestCancellableDataTaskProxy proxyForDataTask:realTask];
    taskProxy.overrideResponse = fakeResponse;
    __block BOOL cancelCheckedOutsideLock = NO;
    __weak GTMSessionFetcher *weakFetcher = fetcher;
    taskProxy.onCancel = ^{
      // Accessing a synchronized property verifies -cancel is invoked outside @synchronized(self)
      // (GTMSessionMonitorSynchronized asserts on recursive lock acquisition in debug builds).
      XCTAssertNil(weakFetcher.downloadedData);
      cancelCheckedOutsideLock = YES;
    };

    __block NSUInteger progressCallCount = 0;
    fetcher.receivedProgressBlock = ^(int64_t bytesWritten, int64_t totalBytesWritten) {
      progressCallCount++;
    };

    XCTestExpectation *completionExpectation =
        [self expectationWithDescription:@"completion with nil task error"];
    XCTestExpectation *completionNotificationExpectation = [[XCTNSNotificationExpectation alloc]
        initWithName:kGTMSessionFetcherCompletionInvokedNotification
              object:fetcher];
    fetcher.completionHandler = ^(NSData *data, NSError *error) {
      XCTAssertNil(data);
      XCTAssertNotNil(error);
      XCTAssertEqualObjects(error.domain, kGTMSessionFetcherErrorDomain);
      XCTAssertEqual(error.code, GTMSessionFetcherErrorDownloadFailed);
      XCTAssertTrue([error.localizedDescription containsString:@"Failed to grow buffer"], @"%@",
                    error);
      [completionExpectation fulfill];
    };

    id<NSURLSessionDataDelegate> sessionDelegate = (id<NSURLSessionDataDelegate>)fetcher;
    [sessionDelegate URLSession:dummySession
                       dataTask:(NSURLSessionDataTask *)taskProxy
                 didReceiveData:chunk1];
    dispatch_sync(callbackQueue, ^{
                  });
    XCTAssertEqual(fetcher.downloadedLength, (int64_t)chunk1.length);
    XCTAssertEqual(taskProxy.cancelCount, (NSUInteger)0);
    XCTAssertEqual(progressCallCount, (NSUInteger)1);

    // Second chunk triggers NSMallocException.
    [sessionDelegate URLSession:dummySession
                       dataTask:(NSURLSessionDataTask *)taskProxy
                 didReceiveData:chunk2];
    dispatch_sync(callbackQueue, ^{
                  });
    XCTAssertNil(fetcher.downloadedData);
    XCTAssertEqual(fetcher.downloadedLength, 0);
    XCTAssertNil(weakBuffer);
    XCTAssertEqual(taskProxy.cancelCount, (NSUInteger)1);
    XCTAssertTrue(cancelCheckedOutsideLock);
    XCTAssertEqual(progressCallCount, (NSUInteger)1);

    // Subsequent chunks are ignored without reallocating or re-cancelling.
    [sessionDelegate URLSession:dummySession
                       dataTask:(NSURLSessionDataTask *)taskProxy
                 didReceiveData:chunk3];
    dispatch_sync(callbackQueue, ^{
                  });
    XCTAssertNil(fetcher.downloadedData);
    XCTAssertEqual(fetcher.downloadedLength, 0);
    XCTAssertEqual(taskProxy.cancelCount, (NSUInteger)1);
    XCTAssertEqual(progressCallCount, (NSUInteger)1);

    // Even if the task finishes with nil error before cancellation takes effect, surface the
    // recorded download failure instead of reporting success.
    taskProxy.simulateCompletedState = YES;
    [sessionDelegate URLSession:dummySession
                           task:(NSURLSessionTask *)taskProxy
           didCompleteWithError:nil];
    [self waitForExpectations:@[ completionExpectation, completionNotificationExpectation ]
                      timeout:_timeoutInterval];
  }

  // Part 2: Verify didReceiveResponse: (e.g. redirect) clears the recorded error.
  {
    GTMSessionFetcher *fetcher = [GTMSessionFetcher fetcherWithURL:testURL];
    fetcher.callbackQueue = callbackQueue;

    TestThrowingMutableData *throwingData = [[TestThrowingMutableData alloc] init];
    [fetcher setDownloadedData:throwingData];

    NSURLSessionDataTask *realTask = [dummySession dataTaskWithURL:testURL];
    TestCancellableDataTaskProxy *taskProxy =
        [TestCancellableDataTaskProxy proxyForDataTask:realTask];
    taskProxy.overrideResponse = fakeResponse;

    XCTestExpectation *completionExpectation =
        [self expectationWithDescription:@"completion after redirect reset"];
    XCTestExpectation *completionNotificationExpectation = [[XCTNSNotificationExpectation alloc]
        initWithName:kGTMSessionFetcherCompletionInvokedNotification
              object:fetcher];
    fetcher.completionHandler = ^(NSData *data, NSError *error) {
      XCTAssertNil(error);
      XCTAssertEqualObjects(data, chunk3);
      [completionExpectation fulfill];
    };

    id<NSURLSessionDataDelegate> sessionDelegate = (id<NSURLSessionDataDelegate>)fetcher;
    [sessionDelegate URLSession:dummySession
                       dataTask:(NSURLSessionDataTask *)taskProxy
                 didReceiveData:chunk1];
    XCTAssertNil(fetcher.downloadedData);
    XCTAssertEqual(taskProxy.cancelCount, (NSUInteger)1);

    __block NSURLSessionResponseDisposition receivedDisposition = NSURLSessionResponseCancel;
    [sessionDelegate URLSession:dummySession
                       dataTask:(NSURLSessionDataTask *)taskProxy
             didReceiveResponse:fakeResponse
              completionHandler:^(NSURLSessionResponseDisposition disposition) {
                receivedDisposition = disposition;
              }];
    XCTAssertEqual(receivedDisposition, NSURLSessionResponseAllow);

    [sessionDelegate URLSession:dummySession
                       dataTask:(NSURLSessionDataTask *)taskProxy
                 didReceiveData:chunk3];
    XCTAssertEqualObjects(fetcher.downloadedData, chunk3);
    XCTAssertEqual(fetcher.downloadedLength, (int64_t)chunk3.length);

    taskProxy.simulateCompletedState = YES;
    [sessionDelegate URLSession:dummySession
                           task:(NSURLSessionTask *)taskProxy
           didCompleteWithError:nil];
    [self waitForExpectations:@[ completionExpectation, completionNotificationExpectation ]
                      timeout:_timeoutInterval];
  }
}

@end

@interface TestAuthorizer ()
@property(atomic, assign, getter=isAsync) BOOL async;
@end

@implementation TestAuthorizer {
  // Support block mode.
  NSUInteger _waitSeconds;
  dispatch_semaphore_t _semaphore;
}

@synthesize async = _async, expired = _expired, willFailWithError = _willFailWithError,
            testExpectation = _testExpectation, workBlock = _workBlock;

+ (instancetype)syncAuthorizer {
  return [[self alloc] init];
}

+ (instancetype)syncAuthorizerWithTestExpectation:(XCTestExpectation *)testExpectation {
  TestAuthorizer *authorizer = [self syncAuthorizer];
  authorizer.testExpectation = testExpectation;
  return authorizer;
}

+ (instancetype)asyncAuthorizer {
  TestAuthorizer *authorizer = [self syncAuthorizer];
  authorizer.async = YES;
  return authorizer;
}

+ (instancetype)asyncAuthorizerWithTestExpectation:(XCTestExpectation *)testExpectation {
  TestAuthorizer *authorizer = [self asyncAuthorizer];
  authorizer.testExpectation = testExpectation;
  return authorizer;
}

+ (instancetype)asyncWithBlockedTimeout:(NSUInteger)seconds {
  if (!seconds) {
    [NSException raise:NSInvalidArgumentException format:@"You must use a nonzero time to wait"];
  }
  TestAuthorizer *authorizor = [self asyncAuthorizer];
  if (authorizor) {
    authorizor->_waitSeconds = seconds;
    authorizor->_semaphore = dispatch_semaphore_create(0);
  }
  return authorizor;
}

+ (instancetype)asyncWithBlockedTimeout:(NSUInteger)seconds
                        testExpectation:(XCTestExpectation *)testExpectation {
  TestAuthorizer *authorizor = [self asyncWithBlockedTimeout:seconds];
  authorizor.testExpectation = testExpectation;
  return authorizor;
}

- (void)unblock {
  NSAssert(_waitSeconds, @"This was not a blocked authorizer");
  dispatch_semaphore_signal(_semaphore);
}

+ (instancetype)expiredSyncAuthorizer {
  TestAuthorizer *authorizer = [self syncAuthorizer];
  authorizer.expired = YES;
  return authorizer;
}

+ (instancetype)expiredAsyncAuthorizer {
  TestAuthorizer *authorizer = [self asyncAuthorizer];
  authorizer.expired = YES;
  return authorizer;
}

- (void)internalComplete:(void (^)(NSError *_Nullable))handler error:(nullable NSError *)error {
  if (self.workBlock) {
    self.workBlock();
  }
  handler(error);
  [self.testExpectation fulfill];
}

- (void)authorizeRequest:(NSMutableURLRequest *)request
       completionHandler:(void (^)(NSError *_Nullable))handler {
  NSError *error = nil;
  if (self.willFailWithError) {
    error = [NSError errorWithDomain:NSURLErrorDomain
                                code:NSURLErrorNotConnectedToInternet
                            userInfo:nil];
  } else {
    NSString *value = self.expired ? kExpiredBearerValue : kGoodBearerValue;
    [request setValue:value forHTTPHeaderField:@"Authorization"];
  }

  if (_waitSeconds) {
    // Move to a work queue and block for the semaphore to be signaled.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      intptr_t waitResult = dispatch_semaphore_wait(
          self->_semaphore, dispatch_time(DISPATCH_TIME_NOW, self->_waitSeconds * NSEC_PER_SEC));
      XCTAssertEqual(0, waitResult, @"Timed out after %lu seconds",
                     (unsigned long)self->_waitSeconds);
      dispatch_async(dispatch_get_main_queue(), ^{
        [self internalComplete:handler error:error];
      });
    });
  } else if (self.isAsync) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self internalComplete:handler error:error];
    });
  } else {
    [self internalComplete:handler error:error];
  }
}

- (void)authorizeRequest:(NSMutableURLRequest *)request
                delegate:(id)delegate
       didFinishSelector:(SEL)sel {
  if (delegate && sel) {
    __weak __typeof__(self) weakSelf = self;
    [self authorizeRequest:request
         completionHandler:^(NSError *_Nullable error) {
           id selfParam = weakSelf;
           NSMutableURLRequest *requestParam = request;
           NSMethodSignature *sig = [delegate methodSignatureForSelector:sel];
           NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:sig];
           [invocation setSelector:sel];
           [invocation setTarget:delegate];
           [invocation setArgument:&selfParam atIndex:2];
           [invocation setArgument:&requestParam atIndex:3];
           [invocation setArgument:&error atIndex:4];
           [invocation invoke];
         }];
  }
}

- (void)stopAuthorization {
}

- (void)stopAuthorizationForRequest:(NSURLRequest *)request {
}

- (BOOL)isAuthorizingRequest:(NSURLRequest *)request {
  return NO;
}

- (BOOL)isAuthorizedRequest:(NSURLRequest *)request {
  NSString *value = [request.allHTTPHeaderFields objectForKey:@"Authorization"];
  BOOL isValid = [value isEqual:kGoodBearerValue];
  return isValid;
}

- (NSString *)userEmail {
  return @"";
}

- (BOOL)primeForRefresh {
  self.expired = NO;
  return YES;
}

@end

@implementation TestUserAgentBlockProvider {
  // Support block mode.
  NSUInteger _waitSeconds;
  dispatch_semaphore_t _semaphore;
}

@synthesize cachedUserAgent = _cachedUserAgent;

- (instancetype)initWithUserAgentBlock:(UserAgentBlock)userAgentBlock {
  self = [super init];
  if (self) {
    _userAgentBlock = userAgentBlock;
  }
  return self;
}

- (instancetype)initWithBlockedTimeout:(NSUInteger)seconds
                        userAgentBlock:(nonnull UserAgentBlock)userAgentBlock {
  if (!seconds) {
    [NSException raise:NSInvalidArgumentException format:@"You must use a nonzero time to wait"];
  }
  if (self = [self initWithUserAgentBlock:userAgentBlock]) {
    _waitSeconds = seconds;
    _semaphore = dispatch_semaphore_create(0);
  }
  return self;
}

- (void)unblock {
  NSAssert(_waitSeconds, @"This was not a blocked UAProvider");
  dispatch_semaphore_signal(_semaphore);
}

- (NSString *)userAgent {
  if (_waitSeconds) {
    intptr_t waitResult = dispatch_semaphore_wait(
        _semaphore, dispatch_time(DISPATCH_TIME_NOW, _waitSeconds * NSEC_PER_SEC));
    XCTAssertEqual(0, waitResult, @"Timed out after %lu seconds", (unsigned long)_waitSeconds);
  }
  NSString *result = _userAgentBlock();
  self.cachedUserAgent = result;
  return result;
}

@end

static bool IsCurrentProcessBeingDebugged(void) {
  int result = 0;

  pid_t pid = getpid();
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
  u_int mibSize = sizeof(mib) / sizeof(int);
  size_t actualSize;

  if (sysctl(mib, mibSize, NULL, &actualSize, NULL, 0) == 0) {
    if (actualSize >= sizeof(struct kinfo_proc)) {
      struct kinfo_proc *info = (struct kinfo_proc *)malloc(actualSize);

      if (info) {
        // This comes from looking at the Darwin xnu Kernel
        if (sysctl(mib, mibSize, info, &actualSize, NULL, 0) == 0)
          result = (info->kp_proc.p_flag & P_TRACED) ? 1 : 0;

        free(info);
      }
    }
  }

  return result;
}

#endif  // !TARGET_OS_WATCH
