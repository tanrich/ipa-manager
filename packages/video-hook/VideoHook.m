/**
 * VideoHook.m - AVPlayer 注入插件
 *
 * 功能：
 * 1. 显示当前 AVPlayerItem 的视频源 URL
 * 2. MP4 直链多并发分片下载（保存到 Documents 目录）
 * 3. M3U8 通过远程服务器代下载（支持状态轮询和文件取回）
 * 4. 下载管理面板：多任务进度、暂停/继续/删除、服务器设置
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Constants

static const NSInteger kConcurrentChunks = 4;
static NSString * const kVHRemoteServerURLKey = @"VHRemoteServerURL";

#pragma mark - Enums

typedef NS_ENUM(NSInteger, VHDownloadState) {
    VHDownloadStateWaiting,
    VHDownloadStateDownloading,
    VHDownloadStatePaused,
    VHDownloadStateCompleted,
    VHDownloadStateError
};

typedef NS_ENUM(NSInteger, VHDownloadType) {
    VHDownloadTypeNormal,
    VHDownloadTypeHLS
};

#pragma mark - Forward Declarations

@class VideoDownloadManager;
@class VideoDownloadTask;
@class VideoActionSheet;
@class VideoDownloadPanel;
@class VHRemoteServerManager;
@class VideoHookManager;

static void VideoHookUpdateProgressCircle(void);
static void VideoHookStartRemotePoll(void);

static BOOL VideoHookIsMainAppWindow(UIWindow *window) {
    if (!window || window.hidden || window.alpha < 0.01) return NO;
    if (window.windowLevel > UIWindowLevelNormal + 1) return NO;
    CGRect screenBounds = UIScreen.mainScreen.bounds;
    CGFloat screenArea = screenBounds.size.width * screenBounds.size.height;
    CGFloat windowArea = window.bounds.size.width * window.bounds.size.height;
    return windowArea >= screenArea * 0.6;
}

static UIWindow *VideoHookFindMainWindow(void) {
    UIWindow *fallback = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                if (!VideoHookIsMainAppWindow(window)) continue;
                if (window.isKeyWindow) return window;
                if (!fallback) fallback = window;
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    UIWindow *keyWindow = UIApplication.sharedApplication.keyWindow;
#pragma clang diagnostic pop
    if (VideoHookIsMainAppWindow(keyWindow)) return keyWindow;
    return fallback;
}

#pragma mark - Logging

static NSMutableArray<NSString *> *VideoHookLogLines(void) {
    static NSMutableArray<NSString *> *lines = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lines = [NSMutableArray array]; });
    return lines;
}

static NSString *VideoHookLogPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"VideoHook.log"];
}

static NSString *VideoHookErrorDetail(NSError *error) {
    if (!error) return @"nil";
    NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
    if (underlying) {
        return [NSString stringWithFormat:@"%@ (%@ %ld; underlying %@ %ld)",
                error.localizedDescription ?: @"error", error.domain, (long)error.code,
                underlying.domain, (long)underlying.code];
    }
    return [NSString stringWithFormat:@"%@ (%@ %ld)", error.localizedDescription ?: @"error", error.domain, (long)error.code];
}

static void VideoHookLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@", [formatter stringFromDate:NSDate.date], message];
    @synchronized (VideoHookLogLines()) {
        NSMutableArray<NSString *> *lines = VideoHookLogLines();
        [lines addObject:line];
        if (lines.count > 800) [lines removeObjectAtIndex:0];
    }
    NSString *fileLine = [line stringByAppendingString:@"\n"];
    NSData *data = [fileLine dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = VideoHookLogPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [data writeToFile:path atomically:YES];
    } else {
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
    }
    NSLog(@"[VideoHook] %@", message);
}

static NSString *VideoHookAllLogs(void) {
    @synchronized (VideoHookLogLines()) {
        return [VideoHookLogLines() componentsJoinedByString:@"\n"];
    }
}

#pragma mark - VHRemoteServerManager

@interface VHRemoteServerManager : NSObject
@property (nonatomic, copy) NSString *serverURL;
@property (nonatomic, assign) BOOL healthy;
@property (nonatomic, copy) NSString *serverVersion;
+ (instancetype)shared;
- (void)saveServerURL:(NSString *)url;
- (void)checkHealthWithCompletion:(void (^)(BOOL ok, NSString *info))completion;
- (void)createDownloadWithURL:(NSString *)url filename:(NSString *)filename variant:(NSInteger)variant completion:(void (^)(NSString *taskId, NSError *error))completion;
- (void)queryTask:(NSString *)taskId completion:(void (^)(NSDictionary *info, NSError *error))completion;
- (void)fetchFile:(NSString *)taskId toPath:(NSString *)localPath completion:(void (^)(BOOL ok, NSError *error))completion;
- (void)cancelTask:(NSString *)taskId;
- (void)deleteRemoteTask:(NSString *)taskId;
@end

@implementation VHRemoteServerManager
+ (instancetype)shared {
    static VHRemoteServerManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VHRemoteServerManager alloc] init];
        instance.serverURL = [[NSUserDefaults standardUserDefaults] stringForKey:kVHRemoteServerURLKey] ?: @"";
    });
    return instance;
}
- (void)saveServerURL:(NSString *)url {
    NSString *trimmed = [url stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.serverURL = trimmed ?: @"";
    [[NSUserDefaults standardUserDefaults] setObject:self.serverURL forKey:kVHRemoteServerURLKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
- (NSString *)apiBase {
    NSString *base = [self.serverURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    return [base stringByAppendingString:@"/api"];
}
- (void)checkHealthWithCompletion:(void (^)(BOOL ok, NSString *info))completion {
    if (!self.serverURL.length) { self.healthy = NO; if (completion) completion(NO, @"未配置服务器地址"); return; }
    NSString *healthURL = [NSString stringWithFormat:@"%@/health", [self apiBase]];
    VideoHookLog(@"[Remote] health check: %@", healthURL);
    NSURL *url = [NSURL URLWithString:healthURL];
    if (!url) { self.healthy = NO; VideoHookLog(@"[Remote] health URL invalid"); if (completion) completion(NO, @"地址格式无效"); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) { self.healthy = NO; VideoHookLog(@"[Remote] health error: %@", VideoHookErrorDetail(error)); if (completion) completion(NO, error.localizedDescription); return; }
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            VideoHookLog(@"[Remote] health response %ld", (long)http.statusCode);
            if (http.statusCode != 200) { self.healthy = NO; if (completion) completion(NO, [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode]); return; }
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json[@"status"] isEqualToString:@"ok"]) { self.healthy = NO; if (completion) completion(NO, @"服务状态异常"); return; }
            self.healthy = YES;
            self.serverVersion = json[@"version"] ?: @"unknown";
            BOOL ffmpeg = [json[@"ffmpeg"] boolValue];
            NSInteger active = [json[@"activeTasks"] integerValue];
            NSString *info = [NSString stringWithFormat:@"v%@ ffmpeg:%@ 活跃:%ld", self.serverVersion, ffmpeg ? @"✓" : @"✗", (long)active];
            VideoHookLog(@"[Remote] health OK: %@", info);
            if (completion) completion(YES, info);
        });
    }] resume];
}
- (void)createDownloadWithURL:(NSString *)url filename:(NSString *)filename variant:(NSInteger)variant completion:(void (^)(NSString *taskId, NSError *error))completion {
    NSString *apiURL = [NSString stringWithFormat:@"%@/download", [self apiBase]];
    VideoHookLog(@"[Remote] POST %@ filename=%@ url=%@", apiURL, filename ?: @"(nil)", url);
    NSURL *reqURL = [NSURL URLWithString:apiURL];
    if (!reqURL) {
        VideoHookLog(@"[Remote] ERROR: invalid API URL: %@", apiURL);
        if (completion) completion(nil, [NSError errorWithDomain:@"VHRemote" code:400 userInfo:@{NSLocalizedDescriptionKey: @"API地址无效"}]);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:reqURL];
    req.HTTPMethod = @"POST"; req.timeoutInterval = 30;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSMutableDictionary *body = [@{@"url": url, @"convertToMp4": @YES} mutableCopy];
    if (filename.length) body[@"filename"] = filename;
    if (variant >= 0) body[@"variant"] = @(variant);
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    VideoHookLog(@"[Remote] request body: %@", [[NSString alloc] initWithData:req.HTTPBody encoding:NSUTF8StringEncoding]);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                VideoHookLog(@"[Remote] POST error: %@", VideoHookErrorDetail(error));
                if (completion) completion(nil, error); return;
            }
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            NSString *responseBody = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"(empty)";
            VideoHookLog(@"[Remote] POST response %ld: %@", (long)http.statusCode, responseBody);
            NSDictionary *json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (http.statusCode != 201 && http.statusCode != 200) {
                NSString *msg = json[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode];
                if (completion) completion(nil, [NSError errorWithDomain:@"VHRemote" code:http.statusCode userInfo:@{NSLocalizedDescriptionKey: msg}]);
                return;
            }
            if (completion) completion(json[@"id"], nil);
        });
    }] resume];
}
- (void)queryTask:(NSString *)taskId completion:(void (^)(NSDictionary *info, NSError *error))completion {
    NSString *apiURL = [NSString stringWithFormat:@"%@/download/%@", [self apiBase], taskId];
    NSURL *url = [NSURL URLWithString:apiURL];
    if (!url) { VideoHookLog(@"[Remote] queryTask invalid URL: %@", apiURL); if (completion) completion(nil, nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 15;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                VideoHookLog(@"[Remote] queryTask error: %@", VideoHookErrorDetail(error));
                if (completion) completion(nil, error); return;
            }
            NSDictionary *json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            VideoHookLog(@"[Remote] queryTask %@ status=%@ progress=%@", [taskId substringToIndex:MIN(8, taskId.length)], json[@"status"] ?: @"nil", json[@"progress"] ?: @"nil");
            if (completion) completion(json, nil);
        });
    }] resume];
}
- (void)queryAllTasks:(void (^)(NSArray<NSDictionary *> *tasks, NSError *error))completion {
    NSString *apiURL = [NSString stringWithFormat:@"%@/download", [self apiBase]];
    NSURL *url = [NSURL URLWithString:apiURL];
    if (!url) { if (completion) completion(nil, nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) { if (completion) completion(nil, error); return; }
            NSArray *json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (completion) completion(json, nil);
        });
    }] resume];
}
- (void)fetchFile:(NSString *)taskId toPath:(NSString *)localPath completion:(void (^)(BOOL ok, NSError *error))completion {
    NSString *apiURL = [NSString stringWithFormat:@"%@/download/%@/file", [self apiBase], taskId];
    NSURL *url = [NSURL URLWithString:apiURL];
    if (!url) { if (completion) completion(NO, [NSError errorWithDomain:@"VHRemote" code:400 userInfo:@{NSLocalizedDescriptionKey: @"无效URL"}]); return; }
    [[NSURLSession.sharedSession downloadTaskWithURL:url completionHandler:^(NSURL *tempURL, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) { if (completion) completion(NO, error); return; }
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            if (http.statusCode != 200) { if (completion) completion(NO, [NSError errorWithDomain:@"VHRemote" code:http.statusCode userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode]}]); return; }
            [[NSFileManager defaultManager] removeItemAtPath:localPath error:nil];
            NSError *moveErr = nil;
            [[NSFileManager defaultManager] moveItemAtURL:tempURL toURL:[NSURL fileURLWithPath:localPath] error:&moveErr];
            if (completion) completion(!moveErr, moveErr);
        });
    }] resume];
}
- (void)cancelTask:(NSString *)taskId {
    NSString *apiURL = [NSString stringWithFormat:@"%@/download/%@/cancel", [self apiBase], taskId];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:apiURL]];
    req.HTTPMethod = @"POST"; req.timeoutInterval = 10;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {}] resume];
}
- (void)deleteRemoteTask:(NSString *)taskId {
    NSString *apiURL = [NSString stringWithFormat:@"%@/download/%@", [self apiBase], taskId];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:apiURL]];
    req.HTTPMethod = @"DELETE"; req.timeoutInterval = 10;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {}] resume];
}
@end

#pragma mark - VideoDownloadTask

@interface VideoDownloadTask : NSObject <NSURLSessionDelegate, NSURLSessionDataDelegate>
@property (nonatomic, copy) NSString *taskId;
@property (nonatomic, copy) NSString *url;
@property (nonatomic, assign) VHDownloadType type;
@property (nonatomic, assign) VHDownloadState state;
@property (nonatomic, assign) float progress;
@property (nonatomic, assign) int64_t totalBytes;
@property (nonatomic, assign) int64_t downloadedBytes;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableArray<NSURLSessionTask *> *dataTasks;
@property (nonatomic, strong) NSMutableArray *fileHandles;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *chunkDownloaded;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *chunkStart;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *chunkEnd;
@property (nonatomic, assign) NSInteger chunkCount;
@property (nonatomic, copy) NSString *tempDirectory;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *taskIndexMap;
@property (nonatomic, copy) NSString *remoteTaskId;
@property (nonatomic, copy) NSString *remoteStatus;
@property (nonatomic, assign) BOOL remoteFileReady;
@property (nonatomic, copy) void (^onStateChange)(VideoDownloadTask *task);
@property (nonatomic, copy) void (^onComplete)(VideoDownloadTask *task);
- (instancetype)initWithURL:(NSString *)url filename:(NSString *)filename;
- (void)start;
- (void)pause;
- (void)resume;
- (void)cancel;
- (void)retry;
- (void)fetchRemoteFile;
@end

@implementation VideoDownloadTask

- (instancetype)initWithURL:(NSString *)url filename:(NSString *)filename {
    self = [super init];
    if (self) {
        _taskId = [NSUUID UUID].UUIDString;
        _url = url; _state = VHDownloadStateWaiting; _progress = 0; _totalBytes = 0; _downloadedBytes = 0;
        NSString *ext = [NSURL URLWithString:url].pathExtension.lowercaseString;
        _type = [ext isEqualToString:@"m3u8"] ? VHDownloadTypeHLS : VHDownloadTypeNormal;
        if (filename.length) { _fileName = filename; }
        else {
            NSString *name = [NSURL URLWithString:url].lastPathComponent;
            if (!name.length || name.length > 50) name = [NSString stringWithFormat:@"video_%@", [_taskId substringToIndex:8]];
            _fileName = name;
        }
        _tempDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:_taskId];
        [[NSFileManager defaultManager] createDirectoryAtPath:_tempDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

- (void)start {
    if (self.state == VHDownloadStateDownloading) return;
    self.state = VHDownloadStateDownloading;
    [self notifyStateChange];
    if (self.type == VHDownloadTypeHLS) { [self startRemoteHLSDownload]; }
    else { [self probeAndStartNormalDownload]; }
}

- (void)pause {
    if (self.state != VHDownloadStateDownloading) return;
    self.state = VHDownloadStatePaused;
    if (self.type != VHDownloadTypeHLS) { [self cancelActiveNetworkTasks]; [self closeFileHandles]; [self saveResumeData]; }
    [self notifyStateChange];
}

- (void)resume {
    if (self.state != VHDownloadStatePaused) return;
    self.state = VHDownloadStateDownloading;
    [self notifyStateChange];
    if (self.type == VHDownloadTypeHLS) {
        if (!self.remoteTaskId.length) [self startRemoteHLSDownload];
        // 有 remoteTaskId 时 manager 的统一轮询会自动更新
    } else { [self probeAndStartNormalDownload]; }
}

- (void)cancel {
    self.state = VHDownloadStateError; self.errorMessage = @"已取消";
    if (self.type == VHDownloadTypeHLS) {
        if (self.remoteTaskId.length) [[VHRemoteServerManager shared] cancelTask:self.remoteTaskId];
    }
    [self cancelActiveNetworkTasks]; [self closeFileHandles]; [self cleanup]; [self notifyStateChange];
}
- (void)retry {
    self.state = VHDownloadStateWaiting; self.progress = 0; self.errorMessage = nil;
    self.remoteTaskId = nil; self.remoteStatus = nil; self.remoteFileReady = NO;
    [self notifyStateChange]; [self start];
}

#pragma mark - Remote HLS

- (void)startRemoteHLSDownload {
    VHRemoteServerManager *mgr = [VHRemoteServerManager shared];
    if (!mgr.serverURL.length) {
        self.state = VHDownloadStateError; self.errorMessage = @"未配置下载服务器，请在设置中填写";
        [self notifyStateChange]; return;
    }
    self.remoteStatus = @"pending";
    VideoHookLog(@"HLS remote submit id=%@ url=%@", [self.taskId substringToIndex:8], self.url);
    __weak typeof(self) weakSelf = self;
    [mgr createDownloadWithURL:self.url filename:self.fileName variant:0 completion:^(NSString *taskId, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.state != VHDownloadStateDownloading) return;
        if (error || !taskId.length) {
            s.state = VHDownloadStateError;
            s.errorMessage = error.localizedDescription ?: @"提交远程任务失败";
            [s notifyStateChange]; return;
        }
        s.remoteTaskId = taskId;
        VideoHookLog(@"HLS remote created id=%@ remoteId=%@", [s.taskId substringToIndex:8], taskId);
        [s notifyStateChange];
        VideoHookStartRemotePoll();
    }];
}

- (void)updateWithRemoteInfo:(NSDictionary *)info {
    if (self.state != VHDownloadStateDownloading || !self.remoteTaskId.length) return;
    if (!info) return;
    NSString *status = info[@"status"] ?: @"unknown";
    self.remoteStatus = status;
    NSInteger progress = [info[@"progress"] integerValue];
    if (progress > 0) self.progress = (float)progress / 100.0f;
    if ([status isEqualToString:@"done"]) {
        self.progress = 1.0; self.remoteFileReady = YES;
        VideoHookLog(@"HLS remote done id=%@", [self.taskId substringToIndex:8]);
    } else if ([status isEqualToString:@"error"]) {
        self.state = VHDownloadStateError; self.errorMessage = info[@"error"] ?: @"远程下载失败";
    } else if ([status isEqualToString:@"cancelled"]) {
        self.state = VHDownloadStateError; self.errorMessage = @"远程任务已取消";
    }
    [self notifyStateChange];
}

- (void)fetchRemoteFile {
    if (!self.remoteFileReady || !self.remoteTaskId.length) return;
    self.state = VHDownloadStateDownloading; self.remoteStatus = @"fetching"; self.progress = 0;
    [self notifyStateChange];
    NSString *destName = self.fileName;
    if (![destName.pathExtension.lowercaseString isEqualToString:@"mp4"])
        destName = [[destName stringByDeletingPathExtension] stringByAppendingPathExtension:@"mp4"];
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:destName];
    VideoHookLog(@"HLS fetch file id=%@ to=%@", [self.taskId substringToIndex:8], tmpPath);
    __weak typeof(self) weakSelf = self;
    [[VHRemoteServerManager shared] fetchFile:self.remoteTaskId toPath:tmpPath completion:^(BOOL ok, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf; if (!s) return;
        if (ok) {
            s.state = VHDownloadStateCompleted; s.progress = 1.0; s.remoteStatus = @"saved";
            VideoHookLog(@"HLS fetch ok id=%@ presenting export picker", [s.taskId substringToIndex:8]);
            NSURL *fileURL = [NSURL fileURLWithPath:tmpPath];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (@available(iOS 14.0, *)) {
                    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[fileURL]];
                    picker.directoryURL = nil;
                    UIViewController *vc = VideoHookFindMainWindow().rootViewController;
                    while (vc.presentedViewController) vc = vc.presentedViewController;
                    [vc presentViewController:picker animated:YES completion:nil];
                }
            });
            [s cleanup]; [s notifyStateChange]; if (s.onComplete) s.onComplete(s);
        } else {
            s.state = VHDownloadStateError; s.errorMessage = error.localizedDescription ?: @"取回文件失败";
            [s notifyStateChange];
        }
    }];
}

#pragma mark - Normal Download

- (void)probeAndStartNormalDownload {
    NSURL *url = [NSURL URLWithString:self.url];
    NSMutableURLRequest *headReq = [NSMutableURLRequest requestWithURL:url];
    headReq.HTTPMethod = @"HEAD"; headReq.timeoutInterval = 15;
    [[NSURLSession.sharedSession dataTaskWithRequest:headReq completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        int64_t contentLength = http.expectedContentLength;
        NSString *acceptRanges = http.allHeaderFields[@"Accept-Ranges"];
        BOOL supportsRange = [acceptRanges isEqualToString:@"bytes"] && contentLength > 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error || contentLength <= 0) { [self startSingleConnectionDownload]; }
            else { self.totalBytes = contentLength;
                if (supportsRange && contentLength > 512*1024) [self startChunkedDownload];
                else [self startSingleConnectionDownload];
            }
        });
    }] resume];
}

- (void)startChunkedDownload {
    NSInteger chunks = kConcurrentChunks;
    int64_t chunkSize = self.totalBytes / chunks;
    self.chunkCount = chunks;
    self.dataTasks = [NSMutableArray array]; self.fileHandles = [NSMutableArray array];
    self.chunkDownloaded = [NSMutableArray array]; self.chunkStart = [NSMutableArray array];
    self.chunkEnd = [NSMutableArray array]; self.taskIndexMap = [NSMutableDictionary dictionary];
    NSDictionary *resumeData = [self loadResumeData];
    NSArray *offsets = resumeData[@"chunkOffsets"];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    config.timeoutIntervalForRequest = 30; config.HTTPMaximumConnectionsPerHost = chunks;
    self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    for (NSInteger i = 0; i < chunks; i++) {
        int64_t start = i * chunkSize;
        int64_t end = (i == chunks-1) ? (self.totalBytes-1) : ((i+1)*chunkSize-1);
        int64_t expected = end - start + 1;
        int64_t already = (i < (NSInteger)offsets.count) ? [offsets[i] longLongValue] : 0;
        already = MIN(already, expected);
        [self.chunkStart addObject:@(start)]; [self.chunkEnd addObject:@(end)];
        [self.chunkDownloaded addObject:@(already)]; [self.fileHandles addObject:NSNull.null];
        NSString *chunkPath = [self pathForPartAtIndex:i prefix:@"chunk"];
        if (already <= 0) [[NSFileManager defaultManager] createFileAtPath:chunkPath contents:nil attributes:nil];
        if (already >= expected) continue;
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:chunkPath];
        [handle seekToEndOfFile]; [self setFileHandle:handle atIndex:i];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:self.url]];
        [req setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", start+already, end] forHTTPHeaderField:@"Range"];
        NSURLSessionDataTask *task = [self.session dataTaskWithRequest:req];
        self.taskIndexMap[@(task.taskIdentifier)] = @(i); [self.dataTasks addObject:task]; [task resume];
    }
    [self updateNormalProgress]; [self checkAllChunksComplete];
}

- (void)startSingleConnectionDownload {
    NSString *outputPath = [self.tempDirectory stringByAppendingPathComponent:@"download.tmp"];
    [[NSFileManager defaultManager] createFileAtPath:outputPath contents:nil attributes:nil];
    self.chunkCount = 1;
    self.chunkDownloaded = [NSMutableArray arrayWithObject:@0];
    self.chunkStart = [NSMutableArray arrayWithObject:@0];
    self.chunkEnd = [NSMutableArray arrayWithObject:@(self.totalBytes > 0 ? self.totalBytes-1 : -1)];
    self.fileHandles = [NSMutableArray arrayWithObject:NSNull.null];
    self.dataTasks = [NSMutableArray array]; self.taskIndexMap = [NSMutableDictionary dictionary];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:outputPath];
    [self setFileHandle:handle atIndex:0];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    config.timeoutIntervalForRequest = 30;
    self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    NSURLSessionDataTask *task = [self.session dataTaskWithURL:[NSURL URLWithString:self.url]];
    self.taskIndexMap[@(task.taskIdentifier)] = @0; [self.dataTasks addObject:task]; [task resume];
}

#pragma mark - NSURLSessionDataDelegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSInteger index = [self indexForSessionTask:dataTask];
    if (index == NSNotFound || self.state != VHDownloadStateDownloading) { completionHandler(NSURLSessionResponseCancel); return; }
    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
    int64_t downloaded = [self.chunkDownloaded[index] longLongValue];
    if (self.chunkCount > 1 && http.statusCode != 206) {
        self.state = VHDownloadStateError; self.errorMessage = @"服务器未按 Range 返回分片数据";
        [self cancelActiveNetworkTasks]; [self notifyStateChange]; completionHandler(NSURLSessionResponseCancel); return;
    }
    if (downloaded > 0 && http.statusCode != 206) {
        NSString *path = [self pathForPartAtIndex:index prefix:@"chunk"];
        [self closeFileHandleAtIndex:index];
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        [self setFileHandle:[NSFileHandle fileHandleForWritingAtPath:path] atIndex:index];
        self.chunkDownloaded[index] = @0;
    }
    if (response.expectedContentLength > 0 && self.chunkCount == 1 && self.totalBytes <= 0) {
        self.totalBytes = response.expectedContentLength; self.chunkEnd[index] = @(self.totalBytes-1);
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if (self.state != VHDownloadStateDownloading || !data.length) return;
    NSInteger index = [self indexForSessionTask:dataTask]; if (index == NSNotFound) return;
    NSFileHandle *handle = [self fileHandleAtIndex:index]; if (!handle) return;
    [handle writeData:data];
    self.chunkDownloaded[index] = @([self.chunkDownloaded[index] longLongValue] + data.length);
    [self updateNormalProgress];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSInteger index = [self indexForSessionTask:task];
    [self.taskIndexMap removeObjectForKey:@(task.taskIdentifier)]; [self.dataTasks removeObject:task];
    if (index == NSNotFound) return;
    if (error) {
        if (error.code == NSURLErrorCancelled) return;
        if (self.state == VHDownloadStateDownloading) {
            self.state = VHDownloadStateError; self.errorMessage = error.localizedDescription;
            [self saveResumeData]; [self cancelActiveNetworkTasks]; [self notifyStateChange];
        }
        return;
    }
    [self closeFileHandleAtIndex:index]; [self updateNormalProgress]; [self checkAllChunksComplete];
}

#pragma mark - Helpers

- (void)cancelActiveNetworkTasks {
    for (id t in [self.dataTasks copy]) if ([t isKindOfClass:NSURLSessionTask.class]) [(NSURLSessionTask *)t cancel];
    [self.dataTasks removeAllObjects]; [self.taskIndexMap removeAllObjects];
    [self.session invalidateAndCancel]; self.session = nil;
}
- (NSInteger)indexForSessionTask:(NSURLSessionTask *)task {
    NSNumber *idx = self.taskIndexMap[@(task.taskIdentifier)]; return idx ? idx.integerValue : NSNotFound;
}
- (NSString *)pathForPartAtIndex:(NSInteger)index prefix:(NSString *)prefix {
    return [self.tempDirectory stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_%ld", prefix, (long)index]];
}
- (void)setFileHandle:(NSFileHandle *)handle atIndex:(NSInteger)index {
    while (index >= (NSInteger)self.fileHandles.count) [self.fileHandles addObject:NSNull.null];
    self.fileHandles[index] = handle ?: NSNull.null;
}
- (NSFileHandle *)fileHandleAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.fileHandles.count) return nil;
    id h = self.fileHandles[index]; return [h isKindOfClass:NSFileHandle.class] ? h : nil;
}
- (void)closeFileHandleAtIndex:(NSInteger)index {
    NSFileHandle *h = [self fileHandleAtIndex:index]; if (h) [h closeFile];
    if (index >= 0 && index < (NSInteger)self.fileHandles.count) self.fileHandles[index] = NSNull.null;
}
- (void)updateNormalProgress {
    int64_t total = 0; for (NSNumber *n in self.chunkDownloaded) total += n.longLongValue;
    self.downloadedBytes = total;
    if (self.totalBytes > 0) self.progress = (float)total / (float)self.totalBytes;
    [self notifyStateChange];
}
- (void)checkAllChunksComplete {
    for (NSInteger i = 0; i < self.chunkCount; i++) {
        int64_t expected = [self.chunkEnd[i] longLongValue] - [self.chunkStart[i] longLongValue] + 1;
        if ([self.chunkDownloaded[i] longLongValue] < expected) return;
    }
    [self closeFileHandles]; [self mergeChunks];
}
- (void)mergeChunks {
    NSString *outputPath = [self.tempDirectory stringByAppendingPathComponent:@"merged.mp4"];
    if (self.chunkCount == 1) {
        NSString *src = [self pathForPartAtIndex:0 prefix:@"chunk"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:src]) src = [self.tempDirectory stringByAppendingPathComponent:@"download.tmp"];
        [[NSFileManager defaultManager] moveItemAtPath:src toPath:outputPath error:nil];
    } else {
        [[NSFileManager defaultManager] createFileAtPath:outputPath contents:nil attributes:nil];
        NSFileHandle *output = [NSFileHandle fileHandleForWritingAtPath:outputPath];
        for (NSInteger i = 0; i < self.chunkCount; i++) {
            NSFileHandle *input = [NSFileHandle fileHandleForReadingAtPath:[self pathForPartAtIndex:i prefix:@"chunk"]];
            if (!input) continue;
            while (YES) { @autoreleasepool { NSData *d = [input readDataOfLength:1024*1024]; if (!d.length) break; [output writeData:d]; } }
            [input closeFile];
        }
        [output closeFile];
    }
    [self saveToDocuments:outputPath];
}
- (NSString *)documentsDirectory {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}
- (void)saveToDocuments:(NSString *)filePath {
    NSString *destName = self.fileName;
    if (![destName.pathExtension.lowercaseString isEqualToString:@"mp4"])
        destName = [[destName stringByDeletingPathExtension] stringByAppendingPathExtension:@"mp4"];
    // 先 rename 到沙盒 tmp 确保文件名正确
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:destName];
    [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
    [[NSFileManager defaultManager] moveItemAtPath:filePath toPath:tmpPath error:nil];
    NSURL *fileURL = [NSURL fileURLWithPath:tmpPath];
    VideoHookLog(@"presenting file export picker for: %@", destName);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(iOS 14.0, *)) {
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[fileURL]];
            picker.directoryURL = nil; // 系统默认位置，用户可自行导航到 m3u8-download
            UIViewController *vc = VideoHookFindMainWindow().rootViewController;
            while (vc.presentedViewController) vc = vc.presentedViewController;
            [vc presentViewController:picker animated:YES completion:nil];
        }
    });
    self.state = VHDownloadStateCompleted; self.progress = 1.0;
    VideoHookLog(@"saved id=%@ file=%@", [self.taskId substringToIndex:8], destName);
    [self cleanup]; [self notifyStateChange]; if (self.onComplete) self.onComplete(self);
}
- (void)saveResumeData {
    NSMutableArray *offsets = [NSMutableArray array];
    for (NSNumber *n in self.chunkDownloaded) [offsets addObject:n];
    [@{@"chunkOffsets": offsets, @"totalBytes": @(self.totalBytes), @"chunkCount": @(self.chunkCount)} writeToFile:[self.tempDirectory stringByAppendingPathComponent:@"resume.plist"] atomically:YES];
}
- (NSDictionary *)loadResumeData { return [NSDictionary dictionaryWithContentsOfFile:[self.tempDirectory stringByAppendingPathComponent:@"resume.plist"]]; }
- (void)closeFileHandles {
    for (id h in self.fileHandles) if ([h isKindOfClass:NSFileHandle.class]) [(NSFileHandle *)h closeFile];
    [self.fileHandles removeAllObjects];
}
- (void)cleanup { [[NSFileManager defaultManager] removeItemAtPath:self.tempDirectory error:nil]; }
- (void)notifyStateChange { if (self.onStateChange) self.onStateChange(self); }
@end


#pragma mark - VideoDownloadManager

@interface VideoDownloadManager : NSObject
@property (nonatomic, strong) NSMutableArray<VideoDownloadTask *> *tasks;
@property (nonatomic, strong) NSTimer *remotePollTimer;
@property (nonatomic, copy) void (^onTasksChanged)(void);
+ (instancetype)shared;
+ (void)copyLogsToPasteboard;
+ (NSString *)allLogs;
- (VideoDownloadTask *)addTaskWithURL:(NSString *)url filename:(NSString *)filename;
- (void)pauseTask:(NSString *)taskId;
- (void)resumeTask:(NSString *)taskId;
- (void)deleteTask:(NSString *)taskId;
@end

@implementation VideoDownloadManager
+ (instancetype)shared {
    static VideoDownloadManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[VideoDownloadManager alloc] init]; instance.tasks = [NSMutableArray array]; });
    return instance;
}
+ (void)copyLogsToPasteboard {
    UIPasteboard.generalPasteboard.string = [self allLogs];
    VideoHookLog(@"logs copied len=%ld", (long)UIPasteboard.generalPasteboard.string.length);
}
+ (NSString *)allLogs {
    NSString *logs = VideoHookAllLogs();
    return logs.length ? [logs stringByAppendingFormat:@"\n\nlogPath=%@", VideoHookLogPath()] : [NSString stringWithFormat:@"暂无日志\nlogPath=%@", VideoHookLogPath()];
}
- (VideoDownloadTask *)addTaskWithURL:(NSString *)url filename:(NSString *)filename {
    VideoDownloadTask *task = [[VideoDownloadTask alloc] initWithURL:url filename:filename];
    __weak typeof(self) weakSelf = self;
    task.onStateChange = ^(VideoDownloadTask *t) { if (weakSelf.onTasksChanged) weakSelf.onTasksChanged(); VideoHookUpdateProgressCircle(); };
    task.onComplete = ^(VideoDownloadTask *t) { [VideoDownloadManager showCompletionToast:t.fileName]; };
    [self.tasks addObject:task]; [task start];
    [self startRemotePollIfNeeded];
    if (self.onTasksChanged) self.onTasksChanged();
    VideoHookUpdateProgressCircle();
    return task;
}
- (void)startRemotePollIfNeeded {
    if (self.remotePollTimer.isValid) return;
    self.remotePollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(pollAllRemoteTasks) userInfo:nil repeats:YES];
    [self pollAllRemoteTasks]; // 立即执行一次
}
- (void)pollAllRemoteTasks {
    // 检查是否有活跃的远程任务
    BOOL hasActiveRemote = NO;
    for (VideoDownloadTask *t in self.tasks) {
        if (t.type == VHDownloadTypeHLS && t.state == VHDownloadStateDownloading && t.remoteTaskId.length) {
            hasActiveRemote = YES; break;
        }
    }
    if (!hasActiveRemote) {
        [self.remotePollTimer invalidate]; self.remotePollTimer = nil;
        return;
    }
    [[VHRemoteServerManager shared] queryAllTasks:^(NSArray<NSDictionary *> *remoteTasks, NSError *error) {
        if (error || !remoteTasks.count) {
            if (error) VideoHookLog(@"[Remote] batch poll error: %@", VideoHookErrorDetail(error));
            return;
        }
        // 建立 remoteId -> info 映射
        NSMutableDictionary<NSString *, NSDictionary *> *map = [NSMutableDictionary dictionary];
        for (NSDictionary *rt in remoteTasks) {
            NSString *rid = rt[@"id"];
            if (rid) map[rid] = rt;
        }
        // 分发给各 task
        for (VideoDownloadTask *t in self.tasks) {
            if (t.type == VHDownloadTypeHLS && t.state == VHDownloadStateDownloading && t.remoteTaskId.length) {
                NSDictionary *info = map[t.remoteTaskId];
                if (info) [t updateWithRemoteInfo:info];
            }
        }
    }];
}
- (void)pauseTask:(NSString *)taskId { [[self taskById:taskId] pause]; }
- (void)resumeTask:(NSString *)taskId { [[self taskById:taskId] resume]; [self startRemotePollIfNeeded]; }
- (void)deleteTask:(NSString *)taskId {
    VideoDownloadTask *task = [self taskById:taskId];
    if (task) { [task cancel]; [self.tasks removeObject:task]; if (self.onTasksChanged) self.onTasksChanged(); VideoHookUpdateProgressCircle(); }
}
- (VideoDownloadTask *)taskById:(NSString *)taskId {
    for (VideoDownloadTask *t in self.tasks) if ([t.taskId isEqualToString:taskId]) return t;
    return nil;
}
+ (void)showCompletionToast:(NSString *)fileName {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = VideoHookFindMainWindow(); if (!w) return;
        UILabel *toast = [[UILabel alloc] init];
        toast.text = [NSString stringWithFormat:@"✓ %@ 已保存", fileName];
        toast.textColor = UIColor.whiteColor;
        toast.backgroundColor = [UIColor colorWithRed:0.2 green:0.7 blue:0.3 alpha:0.9];
        toast.textAlignment = NSTextAlignmentCenter;
        toast.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        toast.layer.cornerRadius = 10; toast.clipsToBounds = YES; [toast sizeToFit];
        CGRect f = toast.frame; f.size.width += 40; f.size.height += 20;
        f.origin.x = (w.bounds.size.width - f.size.width) / 2; f.origin.y = w.bounds.size.height - 140;
        toast.frame = f; toast.alpha = 0; [w addSubview:toast];
        [UIView animateWithDuration:0.3 animations:^{ toast.alpha = 1; } completion:^(BOOL fin) {
            [UIView animateWithDuration:0.3 delay:2.0 options:0 animations:^{ toast.alpha = 0; } completion:^(BOOL f) { [toast removeFromSuperview]; }];
        }];
    });
}
@end

#pragma mark - VideoActionSheet

@interface VideoActionSheet : UIView
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, copy) NSString *videoURL;
+ (void)showWithURL:(NSString *)url;
+ (UIWindow *)findKeyWindow;
@end

@implementation VideoActionSheet
static __weak VideoActionSheet *_currentActionSheet = nil;
+ (void)showWithURL:(NSString *)url {
    if (_currentActionSheet) { [_currentActionSheet dismiss]; return; }
    UIWindow *w = [self findKeyWindow]; if (!w) return;
    VideoActionSheet *sheet = [[VideoActionSheet alloc] initWithFrame:w.bounds];
    sheet.videoURL = url; [sheet setupUI]; [w addSubview:sheet]; [sheet animateIn];
    _currentActionSheet = sheet;
}
+ (UIWindow *)findKeyWindow { return VideoHookFindMainWindow(); }

- (void)setupUI {
    self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismiss)];
    tap.delegate = (id<UIGestureRecognizerDelegate>)self; [self addGestureRecognizer:tap];
    CGFloat screenW = self.bounds.size.width; CGFloat contentH = 260; CGFloat bottomInset = 34;
    if (@available(iOS 11.0, *)) { bottomInset = [VideoActionSheet findKeyWindow].safeAreaInsets.bottom; }
    self.contentView = [[UIView alloc] initWithFrame:CGRectMake(0, self.bounds.size.height, screenW, contentH + bottomInset)];
    self.contentView.backgroundColor = [UIColor colorWithRed:0.12 green:0.12 blue:0.14 alpha:1.0];
    self.contentView.layer.cornerRadius = 16;
    self.contentView.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    [self addSubview:self.contentView];
    UILabel *urlLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, 20, screenW-40, 40)];
    urlLabel.text = self.videoURL; urlLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1];
    urlLabel.font = [UIFont systemFontOfSize:12]; urlLabel.numberOfLines = 2;
    urlLabel.lineBreakMode = NSLineBreakByTruncatingMiddle; [self.contentView addSubview:urlLabel];
    CGFloat btnY = 75, btnH = 50, btnMargin = 12;
    BOOL hasURL = self.videoURL.length > 0;
    UIColor *copyColor = hasURL ? [UIColor colorWithRed:0.3 green:0.5 blue:0.9 alpha:1] : [UIColor colorWithWhite:0.3 alpha:1];
    UIButton *copyBtn = [self makeBtn:@"复制链接" color:copyColor y:btnY];
    copyBtn.enabled = hasURL;
    [copyBtn addTarget:self action:@selector(onCopy) forControlEvents:UIControlEventTouchUpInside]; [self.contentView addSubview:copyBtn];
    UIColor *dlColor = hasURL ? [UIColor colorWithRed:0.2 green:0.7 blue:0.4 alpha:1] : [UIColor colorWithWhite:0.3 alpha:1];
    UIButton *downloadBtn = [self makeBtn:@"下载视频" color:dlColor y:btnY+btnH+btnMargin];
    downloadBtn.enabled = hasURL;
    [downloadBtn addTarget:self action:@selector(onDownload) forControlEvents:UIControlEventTouchUpInside]; [self.contentView addSubview:downloadBtn];
    UIButton *panelBtn = [self makeBtn:@"下载列表" color:[UIColor colorWithRed:0.5 green:0.5 blue:0.55 alpha:1] y:btnY+(btnH+btnMargin)*2];
    [panelBtn addTarget:self action:@selector(onShowPanel) forControlEvents:UIControlEventTouchUpInside]; [self.contentView addSubview:panelBtn];
}
- (UIButton *)makeBtn:(NSString *)title color:(UIColor *)color y:(CGFloat)y {
    UIButton *btn = [[UIButton alloc] initWithFrame:CGRectMake(20, y, self.bounds.size.width-40, 50)];
    btn.backgroundColor = color; btn.layer.cornerRadius = 12;
    [btn setTitle:title forState:UIControlStateNormal]; [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium]; return btn;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    return ![self.contentView pointInside:[touch locationInView:self.contentView] withEvent:nil];
}
- (void)onCopy { UIPasteboard.generalPasteboard.string = self.videoURL; [self showToast:@"已复制"]; [self dismiss]; }
- (void)onDownload {
    NSString *ext = [NSURL URLWithString:self.videoURL].pathExtension.lowercaseString;
    if ([ext isEqualToString:@"m3u8"]) [self showRenameForM3U8]; else [self showRenameForMP4];
}
- (void)showRenameForMP4 {
    NSString *def = [[NSURL URLWithString:self.videoURL].lastPathComponent stringByDeletingPathExtension];
    if (!def.length) def = @"video";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"文件名" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = def; tf.clearButtonMode = UITextFieldViewModeWhileEditing; }];
    __weak typeof(self) ws = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"下载" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *name = alert.textFields.firstObject.text; if (!name.length) name = def;
        [[VideoDownloadManager shared] addTaskWithURL:ws.videoURL filename:name];
        [ws showToast:@"已加入下载"]; [ws dismiss];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *vc = [VideoActionSheet findKeyWindow].rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    [vc presentViewController:alert animated:YES completion:nil];
}
- (void)showRenameForM3U8 {
    VHRemoteServerManager *mgr = [VHRemoteServerManager shared];
    if (!mgr.serverURL.length) { [self showToast:@"请先在下载列表中配置服务器"]; return; }
    NSString *def = [[NSURL URLWithString:self.videoURL].lastPathComponent stringByDeletingPathExtension];
    if (!def.length || [def isEqualToString:@"/"]) def = @"video";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"视频名称" message:@"将通过远程服务器下载" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = def; tf.placeholder = @"输入视频文件名"; tf.clearButtonMode = UITextFieldViewModeWhileEditing; }];
    __weak typeof(self) ws = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"下载" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *name = alert.textFields.firstObject.text; if (!name.length) name = def;
        [[VideoDownloadManager shared] addTaskWithURL:ws.videoURL filename:name];
        [ws showToast:@"已提交远程下载"]; [ws dismiss];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *vc = [VideoActionSheet findKeyWindow].rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    [vc presentViewController:alert animated:YES completion:nil];
}
- (void)onShowPanel {
    [self removeFromSuperview]; _currentActionSheet = nil;
    [NSClassFromString(@"VideoDownloadPanel") performSelector:@selector(show)];
}
- (void)showToast:(NSString *)text {
    UIWindow *w = [VideoActionSheet findKeyWindow]; if (!w) return;
    UILabel *l = [[UILabel alloc] init]; l.text = text; l.textColor = UIColor.whiteColor;
    l.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.9]; l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:14]; l.layer.cornerRadius = 8; l.clipsToBounds = YES; [l sizeToFit];
    CGRect f = l.frame; f.size.width += 30; f.size.height += 14;
    f.origin.x = (w.bounds.size.width - f.size.width)/2; f.origin.y = w.bounds.size.height - 120;
    l.frame = f; l.alpha = 0; [w addSubview:l];
    [UIView animateWithDuration:0.2 animations:^{ l.alpha = 1; } completion:^(BOOL fin) {
        [UIView animateWithDuration:0.2 delay:1.2 options:0 animations:^{ l.alpha = 0; } completion:^(BOOL f) { [l removeFromSuperview]; }];
    }];
}
- (void)animateIn {
    [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.4];
        CGRect f = self.contentView.frame; f.origin.y = self.bounds.size.height - f.size.height; self.contentView.frame = f;
    } completion:nil];
}
- (void)dismiss {
    [UIView animateWithDuration:0.15 animations:^{
        self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0];
        CGRect f = self.contentView.frame; f.origin.y = self.bounds.size.height; self.contentView.frame = f;
    } completion:^(BOOL fin) { [self removeFromSuperview]; _currentActionSheet = nil; }];
}
@end

#pragma mark - VideoDownloadPanel

@interface VideoDownloadPanel : UIView <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) NSTimer *healthTimer;
+ (void)show;
@end

static VideoDownloadPanel *_sharedPanel = nil;

@implementation VideoDownloadPanel
+ (void)show {
    UIWindow *w = [VideoActionSheet findKeyWindow]; if (!w) return;
    if (_sharedPanel) [_sharedPanel removeFromSuperview];
    _sharedPanel = [[VideoDownloadPanel alloc] initWithFrame:w.bounds];
    [_sharedPanel setupUI]; [w addSubview:_sharedPanel]; [_sharedPanel animateIn];
    [VideoDownloadManager shared].onTasksChanged = ^{ dispatch_async(dispatch_get_main_queue(), ^{ [_sharedPanel.tableView reloadData]; }); };
}
- (void)setupUI {
    self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismiss)];
    tap.delegate = (id<UIGestureRecognizerDelegate>)self; [self addGestureRecognizer:tap];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, panelH = H*0.45, bot = 0;
    if (@available(iOS 11.0, *)) bot = [VideoActionSheet findKeyWindow].safeAreaInsets.bottom;
    self.contentView = [[UIView alloc] initWithFrame:CGRectMake(0, H, W, panelH+bot)];
    self.contentView.backgroundColor = [UIColor colorWithRed:0.1 green:0.1 blue:0.12 alpha:1.0];
    self.contentView.layer.cornerRadius = 16;
    self.contentView.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    [self addSubview:self.contentView];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, W-200, 24)];
    title.text = @"下载管理"; title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [self.contentView addSubview:title];
    self.statusDot = [[UIView alloc] initWithFrame:CGRectMake(92, 23, 10, 10)];
    self.statusDot.layer.cornerRadius = 5;
    self.statusDot.backgroundColor = [UIColor colorWithWhite:0.4 alpha:1];
    [self.contentView addSubview:self.statusDot];
    [self checkServerHealth];
    self.healthTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 target:self selector:@selector(checkServerHealth) userInfo:nil repeats:YES];
    UIButton *setBtn = [[UIButton alloc] initWithFrame:CGRectMake(W-172, 12, 56, 32)];
    [setBtn setTitle:@"设置" forState:UIControlStateNormal];
    [setBtn setTitleColor:[UIColor colorWithRed:0.4 green:0.8 blue:0.6 alpha:1] forState:UIControlStateNormal];
    setBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [setBtn addTarget:self action:@selector(onSettings) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:setBtn];
    UIButton *logBtn = [[UIButton alloc] initWithFrame:CGRectMake(W-116, 12, 56, 32)];
    [logBtn setTitle:@"日志" forState:UIControlStateNormal];
    [logBtn setTitleColor:[UIColor colorWithRed:0.4 green:0.7 blue:1.0 alpha:1] forState:UIControlStateNormal];
    logBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [logBtn addTarget:self action:@selector(onLogs) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:logBtn];
    UIButton *closeBtn = [[UIButton alloc] initWithFrame:CGRectMake(W-50, 12, 32, 32)];
    [closeBtn setTitle:@"✕" forState:UIControlStateNormal]; [closeBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont systemFontOfSize:18];
    [closeBtn addTarget:self action:@selector(dismiss) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:closeBtn];
    self.tableView = [[UITableView alloc] initWithFrame:CGRectMake(0, 52, W, panelH-52) style:UITableViewStylePlain];
    self.tableView.backgroundColor = UIColor.clearColor; self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.dataSource = self; self.tableView.delegate = self; self.tableView.rowHeight = 90;
    [self.contentView addSubview:self.tableView];
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t { return ![self.contentView pointInside:[t locationInView:self.contentView] withEvent:nil]; }
- (void)onSettings {
    UIViewController *vc = [VideoActionSheet findKeyWindow].rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"下载服务器设置" message:@"输入远程服务地址" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = [VHRemoteServerManager shared].serverURL; tf.placeholder = @"http://192.168.1.100:3001";
        tf.keyboardType = UIKeyboardTypeURL; tf.autocorrectionType = UITextAutocorrectionTypeNo; tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak typeof(self) ws = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"验证并保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *url = alert.textFields.firstObject.text; if (!url.length) return;
        while ([url hasSuffix:@"/"]) url = [url substringToIndex:url.length-1];
        [[VHRemoteServerManager shared] saveServerURL:url];
        [ws showPanelToast:@"正在验证连接..."];
        [[VHRemoteServerManager shared] checkHealthWithCompletion:^(BOOL ok, NSString *info) {
            UIViewController *topVC = [VideoActionSheet findKeyWindow].rootViewController;
            while (topVC.presentedViewController) topVC = topVC.presentedViewController;
            NSString *title = ok ? @"✓ 连接成功" : @"✗ 连接失败";
            NSString *msg = ok ? info : [NSString stringWithFormat:@"无法连接到 %@\n\n%@\n\n请确认手机与服务器在同一网络", url, info];
            UIAlertController *result = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
            [result addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
            [topVC presentViewController:result animated:YES completion:nil];
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}
- (void)onLogs { [VideoDownloadManager copyLogsToPasteboard]; [self showPanelToast:@"日志已复制"]; }
- (void)checkServerHealth {
    __weak typeof(self) ws = self;
    [[VHRemoteServerManager shared] checkHealthWithCompletion:^(BOOL ok, NSString *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ws) return;
            ws.statusDot.backgroundColor = ok ? [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:1] : [UIColor colorWithRed:0.9 green:0.3 blue:0.3 alpha:1];
        });
    }];
}
- (void)showPanelToast:(NSString *)text {
    UILabel *l = [[UILabel alloc] init]; l.text = text; l.textColor = UIColor.whiteColor;
    l.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.95]; l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]; l.layer.cornerRadius = 8; l.clipsToBounds = YES;
    l.numberOfLines = 2; [l sizeToFit];
    CGRect f = l.frame; f.size.width = MIN(f.size.width+30, self.contentView.bounds.size.width-40); f.size.height += 14;
    f.origin.x = (self.contentView.bounds.size.width - f.size.width)/2; f.origin.y = 54; l.frame = f; l.alpha = 0;
    [self.contentView addSubview:l];
    [UIView animateWithDuration:0.2 animations:^{ l.alpha = 1; } completion:^(BOOL fin) {
        [UIView animateWithDuration:0.2 delay:1.5 options:0 animations:^{ l.alpha = 0; } completion:^(BOOL d) { [l removeFromSuperview]; }];
    }];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { NSInteger c = [VideoDownloadManager shared].tasks.count; return c ?: 1; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSArray *tasks = [VideoDownloadManager shared].tasks;
    if (!tasks.count) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"e"];
        cell.backgroundColor = UIColor.clearColor; cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"暂无下载任务"; cell.textLabel.textColor = [UIColor colorWithWhite:0.5 alpha:1]; cell.textLabel.textAlignment = NSTextAlignmentCenter;
        return cell;
    }
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"t"];
    if (!cell) { cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"t"]; cell.backgroundColor = UIColor.clearColor; cell.selectionStyle = UITableViewCellSelectionStyleNone; }
    for (UIView *v in cell.contentView.subviews) [v removeFromSuperview];
    VideoDownloadTask *task = tasks[ip.row]; CGFloat W = tv.bounds.size.width;
    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(16, 8, W-120, 20)];
    name.text = task.fileName; name.textColor = UIColor.whiteColor; name.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    name.lineBreakMode = NSLineBreakByTruncatingMiddle; [cell.contentView addSubview:name];
    UILabel *type = [[UILabel alloc] initWithFrame:CGRectMake(16, 30, 80, 16)];
    type.text = task.type == VHDownloadTypeHLS ? @"HLS(远程)" : @"MP4";
    type.textColor = [UIColor colorWithWhite:0.6 alpha:1]; type.font = [UIFont systemFontOfSize:11]; [cell.contentView addSubview:type];
    UIView *bg = [[UIView alloc] initWithFrame:CGRectMake(16, 52, W-130, 6)];
    bg.backgroundColor = [UIColor colorWithWhite:0.25 alpha:1]; bg.layer.cornerRadius = 3; [cell.contentView addSubview:bg];
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, MAX((W-130)*task.progress, 0), 6)]; bar.layer.cornerRadius = 3;
    if (task.state == VHDownloadStateDownloading) bar.backgroundColor = [UIColor colorWithRed:0.2 green:0.6 blue:1.0 alpha:1];
    else if (task.state == VHDownloadStateCompleted) bar.backgroundColor = [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:1];
    else if (task.state == VHDownloadStateError) bar.backgroundColor = [UIColor colorWithRed:0.9 green:0.3 blue:0.3 alpha:1];
    else bar.backgroundColor = [UIColor colorWithWhite:0.4 alpha:1];
    [bg addSubview:bar];
    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(16, 64, W-130, 18)]; st.font = [UIFont systemFontOfSize:11];
    if (task.state == VHDownloadStateWaiting) { st.text = @"等待中"; st.textColor = [UIColor colorWithWhite:0.5 alpha:1]; }
    else if (task.state == VHDownloadStateDownloading) {
        if (task.type == VHDownloadTypeHLS) {
            NSString *sl = task.remoteStatus;
            if ([sl isEqualToString:@"pending"]) sl = @"等待处理";
            else if ([sl isEqualToString:@"parsing"]) sl = @"解析中";
            else if ([sl isEqualToString:@"downloading"]) sl = @"远程下载中";
            else if ([sl isEqualToString:@"merging"]) sl = @"合并中";
            else if ([sl isEqualToString:@"converting"]) sl = @"转码中";
            else if ([sl isEqualToString:@"done"]) sl = @"待取回";
            else if ([sl isEqualToString:@"fetching"]) sl = @"取回中";
            else if (!sl.length) sl = @"远程下载中";
            st.text = [NSString stringWithFormat:@"%@ %.0f%%", sl, task.progress*100];
        } else st.text = [NSString stringWithFormat:@"下载中 %.0f%%", task.progress*100];
        st.textColor = [UIColor colorWithRed:0.4 green:0.7 blue:1.0 alpha:1];
    }
    else if (task.state == VHDownloadStatePaused) { st.text = @"已暂停"; st.textColor = [UIColor colorWithRed:1.0 green:0.7 blue:0.2 alpha:1]; }
    else if (task.state == VHDownloadStateCompleted) { st.text = @"已保存到 Documents"; st.textColor = [UIColor colorWithRed:0.3 green:0.8 blue:0.4 alpha:1]; }
    else { st.text = task.errorMessage ?: @"失败"; st.textColor = [UIColor colorWithRed:0.9 green:0.3 blue:0.3 alpha:1]; }
    [cell.contentView addSubview:st];
    CGFloat bx = W-100, by = 20;
    if (task.type == VHDownloadTypeHLS && task.remoteFileReady && task.state == VHDownloadStateDownloading) {
        UIButton *b = [self smallBtn:@"取回" x:bx y:by tag:ip.row color:[UIColor colorWithRed:0.2 green:0.7 blue:0.4 alpha:1] sel:@selector(onFetch:)];
        [cell.contentView addSubview:b];
    } else if (task.state == VHDownloadStateDownloading) {
        [cell.contentView addSubview:[self smallBtn:@"暂停" x:bx y:by tag:ip.row color:[UIColor colorWithRed:1.0 green:0.7 blue:0.2 alpha:1] sel:@selector(onPause:)]];
    } else if (task.state == VHDownloadStatePaused) {
        [cell.contentView addSubview:[self smallBtn:@"继续" x:bx y:by tag:ip.row color:[UIColor colorWithRed:0.3 green:0.7 blue:1.0 alpha:1] sel:@selector(onResume:)]];
    } else if (task.state == VHDownloadStateError) {
        [cell.contentView addSubview:[self smallBtn:@"重试" x:bx y:by tag:ip.row color:[UIColor colorWithRed:0.9 green:0.5 blue:0.2 alpha:1] sel:@selector(onRetry:)]];
    }
    [cell.contentView addSubview:[self smallBtn:@"关闭" x:bx y:by+34 tag:ip.row color:[UIColor colorWithRed:0.5 green:0.5 blue:0.55 alpha:1] sel:@selector(onDelete:)]];
    return cell;
}
- (UIButton *)smallBtn:(NSString *)title x:(CGFloat)x y:(CGFloat)y tag:(NSInteger)tag color:(UIColor *)c sel:(SEL)sel {
    UIButton *b = [[UIButton alloc] initWithFrame:CGRectMake(x, y, 76, 28)]; b.backgroundColor = c; b.layer.cornerRadius = 6;
    [b setTitle:title forState:UIControlStateNormal]; [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium]; b.tag = tag;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside]; return b;
}
- (void)onFetch:(UIButton *)b { NSArray *t = [VideoDownloadManager shared].tasks; if (b.tag < (NSInteger)t.count) [t[b.tag] fetchRemoteFile]; }
- (void)onPause:(UIButton *)b { NSArray *t = [VideoDownloadManager shared].tasks; if (b.tag < (NSInteger)t.count) [[VideoDownloadManager shared] pauseTask:[t[b.tag] taskId]]; }
- (void)onResume:(UIButton *)b { NSArray *t = [VideoDownloadManager shared].tasks; if (b.tag < (NSInteger)t.count) [[VideoDownloadManager shared] resumeTask:[t[b.tag] taskId]]; }
- (void)onDelete:(UIButton *)b { NSArray *t = [VideoDownloadManager shared].tasks; if (b.tag < (NSInteger)t.count) [[VideoDownloadManager shared] deleteTask:[t[b.tag] taskId]]; }
- (void)onRetry:(UIButton *)b { NSArray *t = [VideoDownloadManager shared].tasks; if (b.tag < (NSInteger)t.count) [t[b.tag] retry]; }
- (void)animateIn {
    [UIView animateWithDuration:0.08 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.4];
        CGRect f = self.contentView.frame; f.origin.y = self.bounds.size.height - f.size.height; self.contentView.frame = f;
    } completion:nil];
}
- (void)dismiss {
    [VideoDownloadManager shared].onTasksChanged = nil;
    [self.healthTimer invalidate]; self.healthTimer = nil;
    [UIView animateWithDuration:0.08 animations:^{
        self.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0]; CGRect f = self.contentView.frame; f.origin.y = self.bounds.size.height; self.contentView.frame = f;
    } completion:^(BOOL fin) { [self removeFromSuperview]; _sharedPanel = nil; }];
}
@end

#pragma mark - Hooks

static NSString *VideoHookURLFromAsset(AVAsset *asset) {
    if ([asset isKindOfClass:[AVURLAsset class]]) return ((AVURLAsset *)asset).URL.absoluteString;
    return nil;
}

@interface VideoHookManager : NSObject
@property (nonatomic, copy) NSString *currentVideoURL;
@property (nonatomic, strong) UIWindow *overlayWindow;
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, strong) UIWindow *progressWindow;
@property (nonatomic, strong) UIView *progressView;
@property (nonatomic, strong) CAShapeLayer *progressTrackLayer;
@property (nonatomic, strong) CAShapeLayer *progressFillLayer;
@property (nonatomic, strong) UILabel *progressLabel;
+ (instancetype)shared;
- (void)showFloatingButton;
- (void)updateURL:(NSString *)url;
- (void)updateProgressCircle;
@end

@implementation VideoHookManager
+ (instancetype)shared { static VideoHookManager *i; static dispatch_once_t o; dispatch_once(&o, ^{ i = [[VideoHookManager alloc] init]; }); return i; }
- (void)showFloatingButton {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.overlayWindow) return;
        CGRect frame = CGRectMake(UIScreen.mainScreen.bounds.size.width-60, 100, 50, 50);
        self.overlayWindow = [[UIWindow alloc] initWithFrame:frame];
        self.overlayWindow.windowLevel = UIWindowLevelAlert+1; self.overlayWindow.backgroundColor = UIColor.clearColor;
        self.overlayWindow.rootViewController = [[UIViewController alloc] init];
        if (@available(iOS 13.0, *)) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if (![s isKindOfClass:UIWindowScene.class]) continue;
                if (s.activationState != UISceneActivationStateForegroundActive) continue;
                self.overlayWindow.windowScene = (UIWindowScene *)s; break;
            }
        }
        self.floatingButton = [UIButton buttonWithType:UIButtonTypeCustom];
        self.floatingButton.frame = CGRectMake(0, 0, 50, 50);
        self.floatingButton.backgroundColor = [UIColor colorWithRed:0.9 green:0.4 blue:0.4 alpha:0.85];
        self.floatingButton.layer.cornerRadius = 25;
        self.floatingButton.layer.shadowColor = UIColor.blackColor.CGColor;
        self.floatingButton.layer.shadowOffset = CGSizeMake(0, 2); self.floatingButton.layer.shadowOpacity = 0.3; self.floatingButton.layer.shadowRadius = 4;
        [self.floatingButton setTitle:@"\U0001F433" forState:UIControlStateNormal];
        self.floatingButton.titleLabel.font = [UIFont systemFontOfSize:26];
        [self.floatingButton addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onDrag:)];
        [self.floatingButton addGestureRecognizer:pan];
        [self.overlayWindow.rootViewController.view addSubview:self.floatingButton];
        self.overlayWindow.hidden = NO;
    });
}
- (void)onTap {
    if (_sharedPanel) [_sharedPanel dismiss];
    [VideoActionSheet showWithURL:self.currentVideoURL];
}
- (void)onDrag:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.overlayWindow]; CGRect f = self.overlayWindow.frame;
    f.origin.x += t.x; f.origin.y += t.y;
    CGRect sb = UIScreen.mainScreen.bounds;
    f.origin.x = MAX(0, MIN(f.origin.x, sb.size.width-f.size.width));
    f.origin.y = MAX(40, MIN(f.origin.y, sb.size.height-f.size.height-40));
    self.overlayWindow.frame = f; [g setTranslation:CGPointZero inView:self.overlayWindow];
    if (self.progressWindow && !self.progressWindow.hidden) {
        self.progressWindow.frame = CGRectMake(f.origin.x + 5, f.origin.y + 54, 40, 40);
    }
}
- (void)updateURL:(NSString *)url {
    if (!url.length || [self.currentVideoURL isEqualToString:url]) return;
    self.currentVideoURL = url; NSLog(@"[VideoHook] 捕获视频源: %@", url);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self showFloatingButton]; if (!self.floatingButton) return;
        self.floatingButton.backgroundColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.85];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            self.floatingButton.backgroundColor = [UIColor colorWithRed:0.4 green:0.8 blue:0.5 alpha:0.85];
        });
    });
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"status"]) {
        AVPlayerItem *item = (AVPlayerItem *)object;
        NSInteger status = [change[NSKeyValueChangeNewKey] integerValue];
        if (status == AVPlayerItemStatusReadyToPlay) {
            VideoHookLog(@"[PlayerItem] status=ReadyToPlay url=%@", VideoHookURLFromAsset(item.asset));
        } else if (status == AVPlayerItemStatusFailed) {
            VideoHookLog(@"[PlayerItem] status=FAILED url=%@ error=%@", VideoHookURLFromAsset(item.asset), item.error);
            if (item.error) VideoHookLog(@"[PlayerItem] errorDetail: domain=%@ code=%ld desc=%@ underlying=%@", item.error.domain, (long)item.error.code, item.error.localizedDescription, item.error.userInfo[NSUnderlyingErrorKey]);
        }
        @try { [object removeObserver:self forKeyPath:@"status" context:context]; } @catch(id e) {}
    }
}
- (void)updateProgressCircle {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *tasks = [VideoDownloadManager shared].tasks;
        NSInteger activeCount = 0; CGFloat totalProgress = 0;
        for (VideoDownloadTask *t in tasks) {
            if (t.state == VHDownloadStateDownloading || t.state == VHDownloadStateWaiting || t.state == VHDownloadStatePaused) {
                activeCount++; totalProgress += t.progress;
            }
        }
        if (activeCount == 0) {
            self.progressWindow.hidden = YES; return;
        }
        CGFloat avgProgress = totalProgress / activeCount;
        if (!self.progressWindow) [self createProgressCircle];
        // Position below main icon
        CGRect mainF = self.overlayWindow.frame;
        CGRect pf = CGRectMake(mainF.origin.x + 5, mainF.origin.y + 54, 40, 40);
        self.progressWindow.frame = pf;
        self.progressWindow.hidden = NO;
        self.progressFillLayer.strokeEnd = avgProgress;
        self.progressLabel.text = [NSString stringWithFormat:@"%d%%", (int)(avgProgress * 100)];
    });
}
- (void)createProgressCircle {
    CGRect frame = CGRectMake(0, 0, 40, 40);
    self.progressWindow = [[UIWindow alloc] initWithFrame:frame];
    self.progressWindow.windowLevel = UIWindowLevelAlert + 2;
    self.progressWindow.backgroundColor = UIColor.clearColor;
    self.progressWindow.rootViewController = [[UIViewController alloc] init];
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:UIWindowScene.class]) continue;
            if (s.activationState != UISceneActivationStateForegroundActive) continue;
            self.progressWindow.windowScene = (UIWindowScene *)s; break;
        }
    }
    self.progressView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
    self.progressView.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.9];
    self.progressView.layer.cornerRadius = 20;
    UIBezierPath *path = [UIBezierPath bezierPathWithArcCenter:CGPointMake(20, 20) radius:16 startAngle:-M_PI_2 endAngle:M_PI_2 * 3 clockwise:YES];
    self.progressTrackLayer = [CAShapeLayer layer];
    self.progressTrackLayer.path = path.CGPath;
    self.progressTrackLayer.fillColor = UIColor.clearColor.CGColor;
    self.progressTrackLayer.strokeColor = [UIColor colorWithWhite:0.3 alpha:1].CGColor;
    self.progressTrackLayer.lineWidth = 3;
    [self.progressView.layer addSublayer:self.progressTrackLayer];
    self.progressFillLayer = [CAShapeLayer layer];
    self.progressFillLayer.path = path.CGPath;
    self.progressFillLayer.fillColor = UIColor.clearColor.CGColor;
    self.progressFillLayer.strokeColor = [UIColor colorWithRed:0.2 green:0.6 blue:1.0 alpha:1].CGColor;
    self.progressFillLayer.lineWidth = 3;
    self.progressFillLayer.lineCap = kCALineCapRound;
    self.progressFillLayer.strokeEnd = 0;
    [self.progressView.layer addSublayer:self.progressFillLayer];
    self.progressLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 40, 40)];
    self.progressLabel.textAlignment = NSTextAlignmentCenter;
    self.progressLabel.textColor = UIColor.whiteColor;
    self.progressLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightMedium];
    self.progressLabel.text = @"0%";
    [self.progressView addSubview:self.progressLabel];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onProgressTap)];
    [self.progressView addGestureRecognizer:tap];
    [self.progressWindow.rootViewController.view addSubview:self.progressView];
    self.progressWindow.hidden = NO;
}
- (void)onProgressTap {
    if (_sharedPanel) { [_sharedPanel dismiss]; } else { [VideoDownloadPanel show]; }
}
@end

static void VideoHookUpdateProgressCircle(void) { [[VideoHookManager shared] updateProgressCircle]; }
static void VideoHookStartRemotePoll(void) { [[VideoDownloadManager shared] startRemotePollIfNeeded]; }

static void VideoHookCaptureURL(NSURL *url) { if (url.absoluteString.length) [[VideoHookManager shared] updateURL:url.absoluteString]; }

static void VideoHookObserveItemStatus(AVPlayerItem *item) {
    if (!item) return;
    static void *kVHStatusCtx = &kVHStatusCtx;
    [item addObserver:[VideoHookManager shared] forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:kVHStatusCtx];
}

static void VideoHookCapturePlayerItem(AVPlayerItem *item) {
    NSString *u = VideoHookURLFromAsset(item.asset); if (u.length) [[VideoHookManager shared] updateURL:u];
}

static void (*original_replaceCurrentItem)(id, SEL, AVPlayerItem *);
static void hooked_replaceCurrentItem(id self, SEL _cmd, AVPlayerItem *item) {
    VideoHookLog(@"[Hook] replaceCurrentItemWithPlayerItem: item=%@ asset=%@", item, item.asset);
    original_replaceCurrentItem(self, _cmd, item);
    VideoHookCapturePlayerItem(item);
    VideoHookObserveItemStatus(item);
}
static id (*original_playerInitWithItem)(id, SEL, AVPlayerItem *);
static id hooked_playerInitWithItem(id self, SEL _cmd, AVPlayerItem *item) {
    VideoHookLog(@"[Hook] AVPlayer initWithPlayerItem: item=%@ asset=%@", item, item.asset);
    id r = original_playerInitWithItem(self, _cmd, item);
    VideoHookLog(@"[Hook] AVPlayer initWithPlayerItem: result=%@", r);
    VideoHookCapturePlayerItem(item);
    VideoHookObserveItemStatus(item);
    return r;
}
static id (*original_itemWithURL)(Class, SEL, NSURL *);
static id hooked_itemWithURL(Class self, SEL _cmd, NSURL *url) {
    VideoHookLog(@"[Hook] playerItemWithURL: %@", url.absoluteString);
    id r = original_itemWithURL(self, _cmd, url);
    VideoHookLog(@"[Hook] playerItemWithURL: result=%@", r);
    VideoHookCaptureURL(url);
    return r;
}
static id (*original_initWithURL)(id, SEL, NSURL *);
static id hooked_initWithURL(id self, SEL _cmd, NSURL *url) {
    VideoHookLog(@"[Hook] initWithURL: %@", url.absoluteString);
    id r = original_initWithURL(self, _cmd, url);
    VideoHookLog(@"[Hook] initWithURL: result=%@", r);
    VideoHookCaptureURL(url);
    return r;
}
static id (*original_itemWithAsset)(Class, SEL, AVAsset *);
static id hooked_itemWithAsset(Class self, SEL _cmd, AVAsset *asset) {
    VideoHookLog(@"[Hook] playerItemWithAsset: %@ class=%@", asset, NSStringFromClass([asset class]));
    id r = original_itemWithAsset(self, _cmd, asset);
    VideoHookLog(@"[Hook] playerItemWithAsset: result=%@", r);
    NSString *u = VideoHookURLFromAsset(asset); if (u.length) [[VideoHookManager shared] updateURL:u];
    VideoHookObserveItemStatus(r);
    return r;
}
static id (*original_initWithAsset)(id, SEL, AVAsset *);
static id hooked_initWithAsset(id self, SEL _cmd, AVAsset *asset) {
    VideoHookLog(@"[Hook] initWithAsset: %@ class=%@", asset, NSStringFromClass([asset class]));
    id r = original_initWithAsset(self, _cmd, asset);
    VideoHookLog(@"[Hook] initWithAsset: result=%@", r);
    return r;
}

static void VideoHookReplaceInstanceMethod(Class cls, SEL sel, IMP rep, void **orig) { Method m = class_getInstanceMethod(cls, sel); if (!m) return; *orig = (void *)method_getImplementation(m); method_setImplementation(m, rep); }
static void VideoHookReplaceClassMethod(Class cls, SEL sel, IMP rep, void **orig) { Method m = class_getClassMethod(cls, sel); if (!m) return; *orig = (void *)method_getImplementation(m); method_setImplementation(m, rep); }

__attribute__((constructor))
static void VideoHookEntry(void) {
    NSLog(@"[VideoHook] 注入成功，开始 hook AVPlayer...");
    VideoHookReplaceInstanceMethod(AVPlayer.class, @selector(replaceCurrentItemWithPlayerItem:), (IMP)hooked_replaceCurrentItem, (void **)&original_replaceCurrentItem);
    VideoHookReplaceInstanceMethod(AVPlayer.class, @selector(initWithPlayerItem:), (IMP)hooked_playerInitWithItem, (void **)&original_playerInitWithItem);
    VideoHookReplaceClassMethod(AVPlayerItem.class, @selector(playerItemWithURL:), (IMP)hooked_itemWithURL, (void **)&original_itemWithURL);
    VideoHookReplaceInstanceMethod(AVPlayerItem.class, @selector(initWithURL:), (IMP)hooked_initWithURL, (void **)&original_initWithURL);
    VideoHookReplaceClassMethod(AVPlayerItem.class, @selector(playerItemWithAsset:), (IMP)hooked_itemWithAsset, (void **)&original_itemWithAsset);
    VideoHookReplaceInstanceMethod(AVPlayerItem.class, @selector(initWithAsset:), (IMP)hooked_initWithAsset, (void **)&original_initWithAsset);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1*NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [[VideoHookManager shared] showFloatingButton]; });
    NSLog(@"[VideoHook] hook 完成");
}
