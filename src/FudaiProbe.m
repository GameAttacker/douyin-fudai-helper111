//
//  FudaiProbe.m
//

#import "FudaiProbe.h"
#import <objc/runtime.h>
#import <ctype.h>
#import <os/lock.h>

@interface FudaiProbe ()
@property (strong, nonatomic, readwrite) FudaiProbeResult *result;
@end

static const NSUInteger kTopLimit = 60;

#pragma mark - 关键词族(纯 C 匹配,避免为十几万个类名创建 NSString)

static const char *const kFuBagKeys[] = {
    "chest", "treasure", "luckybag", "fudai", "lottery",
    "redpacket", "welfare", "prize", "jackpot"
};
static const char *const kFuLiveKeys[] = {
    "htslive", "ieslive", "liveroom", "liveaudience"
};
static const char *const kFuCommentKeys[] = {
    "livecomment", "danmaku", "sendcomment", "commentinput", "barrage"
};
#define FU_KEY_COUNT(arr) (sizeof(arr) / sizeof((arr)[0]))

// 大小写不敏感子串匹配:全程走 C 字符串,零 Objective-C 对象分配。
// 原实现每个类名创建 NSString + lowercaseString + 19 次 rangeOfString,
// 十几万个类会在无 autoreleasepool 的后台线程堆积数百万临时对象,
// iOS 14 上直接卡死直至被 jetsam 杀进程(表现为"启动约10s闪退")。
static BOOL FuCStrContainsCI(const char *s, const char *sub) {
    if (!s || !sub || !*sub) return NO;
    for (const char *p = s; *p; p++) {
        const char *a = p, *b = sub;
        while (*a && *b && tolower((unsigned char)*a) == tolower((unsigned char)*b)) { a++; b++; }
        if (!*b) return YES;
    }
    return NO;
}

static BOOL FuNameMatchesKeys(const char *name,
                              const char *const *keys, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (FuCStrContainsCI(name, keys[i])) return YES;
    }
    return NO;
}

/// 40.7.0 二进制 ObjC 元数据实测存在(见 docs/class-probe-evidence.md)
static NSArray<NSString *> *FuVerifiedSeeds(void) {
    return @[@"HTSLiveChestInfo",
             @"HTSLiveChestOpenedInfo",
             @"HTSLiveChestOpenedInfo_WinningUser",
             @"HTSLiveChestTask",
             @"HTSLiveWaitChestOpenInfo",
             @"HTSLiveChestCardInfo",
             @"HTSLiveRedpackActivityInfo",
             @"HTSLivePreviewPromotionSyncData_LuckyBag",
             @"AWEIMCodeGenLuckyBagPrizeModel"];
}

#pragma mark - 结果

@implementation FudaiProbeResult

- (NSString *)statusLine {
    if (self.note.length) return self.note;
    return @"类名探测中…";
}

- (NSString *)reportText {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"进程 ObjC 类总数: %lu", (unsigned long)self.classTotal]];
    [lines addObject:[NSString stringWithFormat:@"福袋族命中: %lu   直播族命中: %lu   评论族命中: %lu",
                      (unsigned long)self.bagHits, (unsigned long)self.liveHits, (unsigned long)self.commentHits]];
    if (self.seedPresent.count) {
        [lines addObject:[NSString stringWithFormat:@"实测种子命中(%lu): %@",
                          (unsigned long)self.seedPresent.count,
                          [self.seedPresent componentsJoinedByString:@", "]]];
    }
    if (self.seedMissing.count) {
        [lines addObject:[NSString stringWithFormat:@"实测种子缺失(%lu): %@",
                          (unsigned long)self.seedMissing.count,
                          [self.seedMissing componentsJoinedByString:@", "]]];
    }
    if (self.bagTop.count) {
        [lines addObject:@"福袋族候选:"];
        for (NSString *item in self.bagTop) [lines addObject:[@"  " stringByAppendingString:item]];
    }
    if (self.liveTop.count) {
        [lines addObject:@"直播族候选:"];
        for (NSString *item in self.liveTop) [lines addObject:[@"  " stringByAppendingString:item]];
    }
    if (self.commentTop.count) {
        [lines addObject:@"评论族候选:"];
        for (NSString *item in self.commentTop) [lines addObject:[@"  " stringByAppendingString:item]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

@end

#pragma mark - 探测器

@implementation FudaiProbe

+ (instancetype)shared {
    static FudaiProbe *probe;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ probe = [[FudaiProbe alloc] init]; });
    return probe;
}

- (FudaiProbeResult *)result {
    if (!_result) {
        _result = [[FudaiProbeResult alloc] init];
        _result.note = @"类名探测中…";
    }
    return _result;
}

- (void)runAsync {
    // 防止重复触发(启动时 + 手动按钮)叠加占满 CPU:同一时刻只允许一次探测。
    static os_unfair_lock probeLock = OS_UNFAIR_LOCK_INIT;
    static BOOL probeRunning = NO;
    os_unfair_lock_lock(&probeLock);
    if (probeRunning) {
        os_unfair_lock_unlock(&probeLock);
        FuLog(@"探测进行中,忽略重复触发");
        return;
    }
    probeRunning = YES;
    os_unfair_lock_unlock(&probeLock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [self run];
        os_unfair_lock_lock(&probeLock);
        probeRunning = NO;
        os_unfair_lock_unlock(&probeLock);
    });
}

- (void)run {
    // 整个扫描跑在自己的 autoreleasepool 里:即使产生临时对象也在函数结束时
    // 一次性释放,不会堆积到后台线程的无池状态。
    @autoreleasepool {
    NSDate *start = [NSDate date];
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) {
        self.result.note = @"探测失败:类表为空";
        return;
    }
    // 异常上限:正常抖音十万级,设 30 万兜底防止畸形类表把内存吃爆。
    const int kMaxClasses = 300000;
    int allocCount = count > kMaxClasses ? kMaxClasses : count;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)allocCount);
    if (!classes) {
        self.result.note = @"探测失败:内存不足";
        return;
    }
    count = objc_getClassList(classes, allocCount);
    if (count > allocCount) count = allocCount;

    NSMutableArray<NSDictionary *> *bag = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *live = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *comment = [NSMutableArray array];
    NSMutableSet<NSString *> *present = [NSMutableSet set];

    // 纯 C 匹配:只在命中关键词的类上才创建 NSString(命中量通常数十个)。
    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        if (!cls) continue;
        const char *name = class_getName(cls);
        if (!name || !*name) continue;

        BOOL isBag = FuNameMatchesKeys(name, kFuBagKeys, FU_KEY_COUNT(kFuBagKeys));
        BOOL isLive = FuNameMatchesKeys(name, kFuLiveKeys, FU_KEY_COUNT(kFuLiveKeys));
        BOOL isComment = FuNameMatchesKeys(name, kFuCommentKeys, FU_KEY_COUNT(kFuCommentKeys));
        if (!isBag && !isLive && !isComment) continue;

        NSString *className = [NSString stringWithUTF8String:name];
        if (!className.length) continue;

        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        if (methods) free(methods);

        NSDictionary *entry = @{@"name": className, @"methods": @(methodCount)};
        if (isBag) [bag addObject:entry];
        if (isLive) [live addObject:entry];
        if (isComment) [comment addObject:entry];
        [present addObject:className];
    }
    free(classes);

    NSArray<NSDictionary *> *(^sorted)(NSArray<NSDictionary *> *) = ^NSArray<NSDictionary *> *(NSArray<NSDictionary *> *list) {
        return [list sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger ma = [a[@"methods"] integerValue];
            NSInteger mb = [b[@"methods"] integerValue];
            if (ma == mb) return [a[@"name"] compare:b[@"name"]];
            return ma > mb ? NSOrderedAscending : NSOrderedDescending;
        }];
    };
    NSArray<NSString *> *(^flatten)(NSArray<NSDictionary *> *) = ^NSArray<NSString *> *(NSArray<NSDictionary *> *list) {
        NSMutableArray<NSString *> *out = [NSMutableArray array];
        for (NSDictionary *entry in list) {
            [out addObject:[NSString stringWithFormat:@"%@ (%@)", entry[@"name"], entry[@"methods"]]];
            if (out.count >= kTopLimit) break;
        }
        return out;
    };

    NSMutableArray<NSString *> *seedPresent = [NSMutableArray array];
    NSMutableArray<NSString *> *seedMissing = [NSMutableArray array];
    for (NSString *seed in FuVerifiedSeeds()) {
        if ([present containsObject:seed]) [seedPresent addObject:seed];
        else [seedMissing addObject:seed];
    }

    FudaiProbeResult *res = [[FudaiProbeResult alloc] init];
    res.classTotal = (NSUInteger)count;
    res.bagHits = bag.count;
    res.liveHits = live.count;
    res.commentHits = comment.count;
    res.bagTop = flatten(sorted(bag));
    res.liveTop = flatten(sorted(live));
    res.commentTop = flatten(sorted(comment));
    res.seedPresent = seedPresent;
    res.seedMissing = seedMissing;
    res.stamp = [NSDate date];
    res.note = [NSString stringWithFormat:@"已探测 %lu 个福袋候选 · %lu 个直播候选",
                (unsigned long)res.bagHits, (unsigned long)res.liveHits];
    _result = res;

    NSTimeInterval cost = [[NSDate date] timeIntervalSinceDate:start];
    FuLog(@"类名探测完成: 类 %lu / 福袋 %lu / 直播 %lu / 评论 %lu,耗时 %.0fms",
          (unsigned long)res.classTotal, (unsigned long)res.bagHits,
          (unsigned long)res.liveHits, (unsigned long)res.commentHits, cost * 1000.0);
    if (res.seedMissing.count) {
        FuLog(@"版本提示:%lu 个实测种子类缺失,可能不是 40.7.0 或元数据被裁剪",
              (unsigned long)res.seedMissing.count);
    }
    } // @autoreleasepool
}

@end
