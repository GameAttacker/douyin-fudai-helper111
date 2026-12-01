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

/// 固定探测名单:IDA 实测 40.2.0/40.7.0 均存在的类名。
/// 只对这些名字做 objc_getClass 单点查询(哈希查找,微秒级),
/// 彻底不调用 objc_getClassList / 遍历进程类表 —— 后者在 iOS14 抖音
/// 十万级类进程上会卡死(诊断里"类总数:0"即遍历未完成的铁证)。
static NSArray<NSString *> *FuCandidateNames(void) {
    return @[@"HTSLiveChestInfo",
             @"HTSLiveChestOpenedInfo",
             @"HTSLiveChestOpenedInfo_WinningUser",
             @"HTSLiveChestTask",
             @"HTSLiveWaitChestOpenInfo",
             @"HTSLiveChestCardInfo",
             @"HTSLiveRedpackActivityInfo",
             @"HTSLivePreviewPromotionSyncData_LuckyBag",
             @"AWEIMCodeGenLuckyBagPrizeModel",
             @"IESLiveLotteryFloatingView"];
}

#pragma mark - 结果

@implementation FudaiProbeResult

- (NSString *)statusLine {
    if (self.note.length) return self.note;
    return @"类名探测中…";
}

- (NSString *)reportText {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"探测模式:固定名单(%lu 个候选,不遍历类表)", (unsigned long)self.classTotal]];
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
    // 固定名单单点查询:只对十几个已知类名做 objc_getClass(哈希查找),
    // 全程不遍历进程类表 —— 这是本模块不再卡死的关键。
    @autoreleasepool {
    NSDate *start = [NSDate date];

    NSMutableArray<NSDictionary *> *bag = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *live = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *comment = [NSMutableArray array];
    NSMutableSet<NSString *> *present = [NSMutableSet set];

    // 只查询固定名单,不再 objc_getClassList 遍历十万类。
    // 每个名字一次 objc_getClass,命中即记录。耗时微秒级,绝不卡死。
    for (NSString *className in FuCandidateNames()) {
        Class cls = objc_getClass(className.UTF8String);
        if (cls == Nil) continue;
        [present addObject:className];

        const char *name = className.UTF8String;
        BOOL isBag = FuNameMatchesKeys(name, kFuBagKeys, FU_KEY_COUNT(kFuBagKeys));
        BOOL isLive = FuNameMatchesKeys(name, kFuLiveKeys, FU_KEY_COUNT(kFuLiveKeys));
        BOOL isComment = FuNameMatchesKeys(name, kFuCommentKeys, FU_KEY_COUNT(kFuCommentKeys));

        // 方法数对诊断意义不大,且 class_copyMethodList 会取 runtime 锁,
        // 这里统一记为 0,彻底避开该 API。
        NSDictionary *entry = @{@"name": className, @"methods": @(0)};
        if (isBag) [bag addObject:entry];
        if (isLive) [live addObject:entry];
        if (isComment) [comment addObject:entry];
    }
    // 类总数改用固定名单长度,不再读取进程真实类数(避免触发遍历)。
    int count = (int)FuCandidateNames().count;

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
    res.note = [NSString stringWithFormat:@"已探测:福袋 %lu · 直播 %lu · 种子命中 %lu/%lu",
                (unsigned long)res.bagHits, (unsigned long)res.liveHits,
                (unsigned long)res.seedPresent.count,
                (unsigned long)FuVerifiedSeeds().count];
    _result = res;

    NSTimeInterval cost = [[NSDate date] timeIntervalSinceDate:start];
    FuLog(@"类名探测完成(固定名单):种子命中 %lu/%lu / 耗时 %.0fms",
          (unsigned long)res.seedPresent.count,
          (unsigned long)FuVerifiedSeeds().count, cost * 1000.0);
    if (res.seedMissing.count) {
        FuLog(@"版本提示:%lu 个实测种子类缺失,可能不是 40.7.0 或元数据被裁剪",
              (unsigned long)res.seedMissing.count);
    }
    } // @autoreleasepool
}

@end
