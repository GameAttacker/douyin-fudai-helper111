//
//  FudaiEngine.m
//

#import "FudaiEngine.h"
#import "FudaiProbe.h"
#import "FudaiScan.h"
#import "FudaiUI.h"
#include <stdlib.h>
#include <mach-o/dyld.h>

/// 越狱环境判断:扫 dyld 已加载镜像,找到本插件 dylib 的路径。
/// 路径以 /var/jb 开头 = 无根(rootless),否则 = 有根(rootful)。
/// 兜底:检查 /var/jb 目录是否存在。
static NSString *FuJailbreakMode(void) {
    uint32_t imgCount = _dyld_image_count();
    for (uint32_t i = 0; i < imgCount; i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path) continue;
        NSString *s = [NSString stringWithUTF8String:path];
        if ([s rangeOfString:@"FudaiHelper"].location != NSNotFound ||
            [s rangeOfString:@"Fudai"].location != NSNotFound) {
            if ([s hasPrefix:@"/var/jb"]) return @"无根(rootless)";
            return @"有根(rootful)";
        }
    }
    BOOL rootless = [[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"];
    return rootless ? @"无根(rootless)" : @"有根(rootful)";
}

static NSArray<NSString *> *FuBagTextKeys(void) {
    return @[@"超级福袋", @"金福袋", @"福袋"];
}
static NSArray<NSString *> *FuSuperBagTextKeys(void) {
    return @[@"超级福袋", @"金福袋"];
}
static NSArray<NSString *> *FuJoinTextKeys(void) {
    // 0.7.13:删掉裸「参与」。顶部悬浮条有「参与人数500+」,裸「参与」会命中它,
    // 导致误判为参与按钮(y=139 的 UILabel),福袋面板永远打不开、面板里的口令
    // 文案也永远抓不到(实测 0.7.12 日志)。只保留「动词+参与」的完整短语。
    return @[@"立即参与", @"我要参与", @"去参与", @"立即参加", @"抢福袋", @"参与抽奖",
             @"马上参与", @"一键参与", @"参与领奖", @"点击参与",
             @"立即抢", @"马上抢", @"一键抢", @"抢购"];
}

static NSArray<NSString *> *FuRedpackTextKeys(void) {
    return @[@"口令红包", @"红包口令", @"抢红包", @"拆红包", @"领红包", @"红包"];
}

static NSArray<NSString *> *FuRedpackEntryTextKeys(void) {
    // 入口点按只用动作短语:裸「红包」会命中评论区别人的"发红包了",点下去会打开别人主页
    return @[@"口令红包", @"红包口令", @"抢红包", @"拆红包", @"领红包"];
}
static NSArray<NSString *> *FuWinTextKeys(void) {
    return @[@"恭喜中奖", @"你已中奖", @"已中奖", @"中奖啦", @"恭喜获得", @"恭喜你抽中"];
}

@interface FudaiEngine ()
@property (assign, nonatomic) BOOL running;
@property (assign, nonatomic) BOOL inRoom;
@property (assign, nonatomic) BOOL bagSeenInRoom;
@property (assign, nonatomic) NSInteger joinedInRoom;
@property (assign, nonatomic) NSInteger patrolWaitSec;      // 本房间「无福袋」判定时长(15~45 随机)
@property (strong, nonatomic) NSDate *roomEnteredAt;
@property (strong, nonatomic) NSDate *lastActionAt;
@property (strong, nonatomic) NSDate *lastEntryTapAt;
@property (strong, nonatomic) NSDate *lastRedpackEntryTapAt;
@property (copy, nonatomic) NSString *lastSentRedpackCode;
// 评论口令:必须在点"参与"之前抓(点完面板即切换到已参与态,口令文案消失)。
// 抓到后缓存,参与成功后再发送。0.7.12 修复此前"参与后才抓"导致永远抓不到的时序 bug。
@property (copy, nonatomic) NSString *pendingCode;
@property (strong, nonatomic) NSDate *lastCodeExtractAt;
@property (strong, nonatomic) NSDate *lastPanelTextDumpAt;
@property (assign, nonatomic) NSInteger redpackSentInRoom;
@property (assign, nonatomic) BOOL fastLaneActive;
@property (strong, nonatomic) NSDate *lastJoinSuccessAt;
@property (strong, nonatomic) NSDate *lastWinAt;
@property (copy, nonatomic) NSString *lastLogSignature;
@property (copy, nonatomic) NSString *roomClassChain;
@property (strong, nonatomic) NSTimer *timer;
@property (assign, nonatomic) NSInteger tickCount;
@end

@implementation FudaiEngine

+ (instancetype)shared {
    static FudaiEngine *engine;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [[FudaiEngine alloc] init]; });
    return engine;
}

#pragma mark - 生命周期

- (void)start {
    if (self.running) return;
    self.running = YES;
    [[FudaiConfig shared] refreshDayIfNeeded];
    [[FudaiProbe shared] runAsync];

    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        [weakSelf tick];
    }];
    // 主 runloop 常见模式,面板拖动/滚动时也不断拍
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];

    FuLog(@"引擎启动 v%@ (build %@)", FUDAI_VER, FUDAI_BUILD);
    FuLog(@"当前模式:%@ · 总开关:%@", FuPatrolModeName([FudaiConfig shared].patrolMode),
          [FudaiConfig shared].master ? @"开" : @"关");
    [self fireStateChange];
}

- (void)notifyConfigChanged {
    self.roomEnteredAt = [NSDate date];
    self.lastLogSignature = nil;
    [self fireStateChange];
}

- (void)probeNow {
    FuLog(@"手动触发类名探测");
    [[FudaiProbe shared] runAsync];
}

- (void)resetToday {
    [[FudaiConfig shared] resetToday];
    FuLog(@"今日统计已清零");
    [self fireStateChange];
}

- (void)fireStateChange {
    if (self.onStateChange) self.onStateChange();
}

#pragma mark - 心跳

- (void)tick {
    self.tickCount += 1;
    FudaiConfig *cfg = [FudaiConfig shared];
    [cfg refreshDayIfNeeded];

    if (self.tickCount % 5 == 0 && self.onStateChange) self.onStateChange();

    if (!cfg.master) {
        if (self.inRoom) {
            self.inRoom = NO;
            self.roomClassChain = nil;
            FuLog(@"总开关关闭,停止巡逻");
            [self fireStateChange];
        }
        return;
    }

    BOOL live = [FudaiScan looksLikeLiveRoom];
    if (live && !self.inRoom) {
        [self enterRoom];
    } else if (!live && self.inRoom) {
        [self exitRoom];
    }
    if (!self.inRoom) return;

    [self detectWin];

    BOOL detectOnly = cfg.detectOnly || cfg.patrolMode == FuPatrolModeDetectOnly;
    BOOL bagVisible = [FudaiScan hasVisibleViewMatching:FuBagTextKeys()];
    [self stepRedpackBagVisible:bagVisible];

    if (bagVisible) {
        if (!self.bagSeenInRoom) {
            self.bagSeenInRoom = YES;
            [self logOnce:@"检测到福袋出现"];
            [self startFastLane];   // 秒抢:福袋一出现就开 150ms 快速通道
        }
    } else {
        [self maybePatrol];
        return;
    }

    if (detectOnly) {
        [self logOnce:@"仅检测模式:福袋可见,不参与"];
        return;
    }

    [self stepJoin];
}

- (void)enterRoom {
    FudaiConfig *cfg = [FudaiConfig shared];
    self.inRoom = YES;
    self.bagSeenInRoom = NO;
    self.joinedInRoom = 0;
    self.roomEnteredAt = [NSDate date];
    self.lastLogSignature = nil;
    self.lastSentRedpackCode = nil;
    self.pendingCode = nil;
    self.lastCodeExtractAt = nil;
    self.redpackSentInRoom = 0;
    self.lastJoinSuccessAt = nil;
    self.roomClassChain = [FudaiScan topViewControllerClassChain];

    NSInteger minSec = MAX(5, cfg.patrolMinSec);
    NSInteger maxSec = MAX(minSec, cfg.patrolMaxSec);
    NSInteger span = maxSec - minSec;
    self.patrolWaitSec = minSec + (span > 0 ? (NSInteger)arc4random_uniform((uint32_t)(span + 1)) : 0);

    if (cfg.patrolMode == FuPatrolModeFullPatrol) [cfg bumpRoom];
    FuLog(@"进入直播间:%@", self.roomClassChain);
    FuLog(@"本房间无福袋判定 %lds,单房间最多参与 %ld 次", (long)self.patrolWaitSec, (long)cfg.maxJoinPerRoom);
    [self fireStateChange];
}

- (void)exitRoom {
    FuLog(@"离开直播间,累计参与 %ld 次", (long)self.joinedInRoom);
    self.inRoom = NO;
    self.bagSeenInRoom = NO;
    self.joinedInRoom = 0;
    self.roomClassChain = nil;
    self.lastLogSignature = nil;
    self.pendingCode = nil;
    self.lastCodeExtractAt = nil;
    [self fireStateChange];
}

#pragma mark - 参与

- (void)stepJoin {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (cfg.dailyJoinLimit > 0 && cfg.todayJoin >= cfg.dailyJoinLimit) {
        // 只停参与;中奖检测、巡逻、切台继续(之前整个 tick return 会把它们一起停掉)
        [self logOnce:[NSString stringWithFormat:@"今日参与已达上限 %ld,暂停参与(检测与巡逻继续)",
                                               (long)cfg.dailyJoinLimit]];
        return;
    }
    if (self.joinedInRoom >= cfg.maxJoinPerRoom) {
        [self logOnce:@"本房间参与次数已达上限"];
        return;
    }
    NSDate *now = [NSDate date];
    // 秒抢模式:点按后的稳定等待压到 150ms;普通模式按参数来
    double settleMs = cfg.instantGrab ? MIN((double)cfg.tapDelayMs, 150.0) : (double)cfg.tapDelayMs;
    if (self.lastActionAt && [now timeIntervalSinceDate:self.lastActionAt] * 1000.0 < settleMs) {
        return;
    }
    // 同一福袋 8s 内只抢一次:参与成功后按钮还挂在面板上,连点会重复参与
    // (实测日志 21:45:16 与 21:45:17 同一按钮连抢两次;秒抢 150ms 节奏下会更严重)
    if (self.lastJoinSuccessAt && [now timeIntervalSinceDate:self.lastJoinSuccessAt] < 8.0) {
        return;
    }

    BOOL superBag = [FudaiScan hasVisibleViewMatching:FuSuperBagTextKeys()];
    if (superBag && !cfg.superBagAuto) {
        [self logOnce:@"超级福袋可见,但开关未开"];
        return;
    }
    if (!superBag && !cfg.normalBagAuto) {
        [self logOnce:@"普通福袋可见,但开关未开"];
        return;
    }

    // 0.7.12:口令必须在点"参与"之前抓。福袋面板上有口令文案时先缓存,
    // 点完参与按钮面板切到"已参与"态,文案就没了(此前参与后才抓,永远抓不到)。
    if (cfg.codeCommentAuto && !self.pendingCode.length) {
        [self captureCodeBeforeJoin];
    }

    if ([FudaiScan tapJoinButtonMatching:FuJoinTextKeys() minYRatio:0.35]) {
        [self didJoinBagSuper:superBag];
        return;
    }

    // 还没弹出参与按钮:点福袋入口把面板调出来,下一拍再找按钮
    // 8s 冷却:福袋入口是开/关切换,每秒连点会把刚打开的面板又关上,永远到不了参与按钮
    NSDate *entryNow = [NSDate date];
    if (self.lastEntryTapAt && [entryNow timeIntervalSinceDate:self.lastEntryTapAt] < 8.0) return;
    if ([FudaiScan tapFirstViewOfClassNameHint:@"LotteryFloatingView"] ||
        [FudaiScan tapFirstMatching:FuBagTextKeys()]) {
        self.lastEntryTapAt = entryNow;
        self.lastActionAt = now;
        [self logOnce:@"福袋面板入口已点开"];
        [self startFastLane];   // 秒抢:面板弹出后立即抢参与按钮
    } else {
        [self logOnce:@"福袋可见但没有可点按的参与入口"];
    }
}

// 参与按钮点按成功后的统一记账 + 口令流程(tick 路径与秒抢快速通道共用)
- (void)didJoinBagSuper:(BOOL)superBag {
    FudaiConfig *cfg = [FudaiConfig shared];
    self.lastActionAt = [NSDate date];
    self.lastJoinSuccessAt = [NSDate date];   // 8s 参与冷却起点
    self.joinedInRoom += 1;
    [cfg bumpJoin];
    FuLog(@"%@参与成功(本房间第 %ld 次,今日第 %ld 次)",
          superBag ? @"超级福袋" : @"普通福袋",
          (long)self.joinedInRoom, (long)cfg.todayJoin);
    [self fireStateChange];

    if (cfg.codeCommentAuto) {
        // 0.7.12:优先用参与前已缓存的口令(面板还开着时抓到的),缓存空再现场抓一次。
        NSString *code = self.pendingCode;
        NSString *source = code.length ? @"参与前缓存" : @"参与后补抓";
        self.pendingCode = nil;
        if (!code.length) code = [FudaiScan extractCode];
        // 抓不到动态口令时用用户配置的兜底模板。
        // 默认值"口令"视为未配置,不发送(否则会在公屏刷"口令"垃圾评论)。
        BOOL usedTemplate = NO;
        NSString *tpl = cfg.codeTemplate;
        if (!code.length && tpl.length && ![tpl isEqualToString:@"口令"]) {
            code = tpl;
            usedTemplate = YES;
            source = @"兜底模板";
            FuLog(@"未抓到动态口令,使用兜底模板「%@」", code);
        }
        if (code.length) {
            NSString *finalCode = code;
            NSString *src = source;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if ([FudaiScan injectComment:finalCode]) {
                    FuLog(@"口令已发送:%@(%@)%@", finalCode, src, usedTemplate ? @"·兜底" : @"");
                } else {
                    FuLog(@"口令发送失败:%@(未找到输入框或发送按钮)", finalCode);
                }
            });
        } else {
            FuLog(@"%@福袋未取到口令文本且无兜底模板,跳过评论注入",
                  superBag ? @"超级" : @"普通");
        }
    }
}

// 参与前抓口令并缓存:此时福袋面板完整展开,口令文案还在。静默抓取避免每拍刷屏。
- (void)captureCodeBeforeJoin {
    NSDate *now = [NSDate date];
    // 1s 节流:同一面板每秒最多抓一次,避免 Lynx 无障碍遍历过重。
    if (self.lastCodeExtractAt && [now timeIntervalSinceDate:self.lastCodeExtractAt] < 1.0) return;
    self.lastCodeExtractAt = now;
    NSString *code = [FudaiScan extractCodeQuiet:YES];
    if (code.length) {
        self.pendingCode = code;
        FuLog(@"参与前抓到口令:%@(已缓存,参与后发送)", code);
    } else {
        // 0.7.13:抓不到时每 4s 打一次面板文本快照,确认口令文案到底在不在 UI 树里。
        // 快照里有口令文案却抽不出 → 调正则;压根没有 → 面板是 Lynx 自绘,
        // 那时才考虑用 IDA 查 Lynx 数据类(注意:不是查"口令内容"本身)。
        if (!self.lastPanelTextDumpAt || [now timeIntervalSinceDate:self.lastPanelTextDumpAt] > 4.0) {
            self.lastPanelTextDumpAt = now;
            FuLog(@"面板文本快照:%@", [FudaiScan joinedTextsLimit:60]);
        }
    }
}

#pragma mark - 秒抢快速通道

// 福袋一出现就开 150ms 级别的连续尝试,不等 1s 节拍:
// tick 检测到福袋 → 开通道;tick 点开福袋入口 → 也开通道(面板弹出后立即抢按钮)
- (void)startFastLane {
    if (self.fastLaneActive) return;
    FudaiConfig *cfg = [FudaiConfig shared];
    if (!cfg.instantGrab) return;
    if (cfg.detectOnly || cfg.patrolMode == FuPatrolModeDetectOnly) return;
    if (cfg.dailyJoinLimit > 0 && cfg.todayJoin >= cfg.dailyJoinLimit) return;
    if (self.joinedInRoom >= cfg.maxJoinPerRoom) return;
    if (!cfg.superBagAuto && !cfg.normalBagAuto) return;
    self.fastLaneActive = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf fastLaneTryRemain:14];
    });
}

- (void)fastLaneTryRemain:(NSInteger)remain {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (!cfg.master || !self.inRoom ||
        (cfg.dailyJoinLimit > 0 && cfg.todayJoin >= cfg.dailyJoinLimit) ||
        self.joinedInRoom >= cfg.maxJoinPerRoom ||
        (self.lastJoinSuccessAt && [[NSDate date] timeIntervalSinceDate:self.lastJoinSuccessAt] < 8.0)) {
        self.fastLaneActive = NO;
        return;
    }

    BOOL superBag = [FudaiScan hasVisibleViewMatching:FuSuperBagTextKeys()];
    if (superBag && !cfg.superBagAuto) { self.fastLaneActive = NO; return; }
    if (!superBag && !cfg.normalBagAuto) { self.fastLaneActive = NO; return; }

    // 0.7.12:秒抢通道同样要在点参与前抓口令(面板开着时文案完整)
    if (cfg.codeCommentAuto && !self.pendingCode.length) {
        [self captureCodeBeforeJoin];
    }
    if ([FudaiScan tapJoinButtonMatching:FuJoinTextKeys() minYRatio:0.35]) {
        [self didJoinBagSuper:superBag];
        self.fastLaneActive = NO;
        return;
    }
    if (remain <= 0) {
        self.fastLaneActive = NO;
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf fastLaneTryRemain:remain - 1];
    });
}

#pragma mark - 红包口令

- (void)stepRedpackBagVisible:(BOOL)bagVisible {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (!cfg.redPacketAuto) return;
    if (cfg.detectOnly || cfg.patrolMode == FuPatrolModeDetectOnly) return;
    if (bagVisible) return;   // 福袋在场:口令归福袋流程,这里再发就重复评论了
    if (![FudaiScan hasVisibleViewMatching:FuRedpackTextKeys()]) return;

    // 1) 口令已可见:直接评论发送(同房间同口令只发一次)
    NSString *code = [FudaiScan extractCode];
    if (code.length >= 2) {
        if ([code isEqualToString:self.lastSentRedpackCode]) return;
        if ([FudaiScan injectComment:code]) {
            self.lastSentRedpackCode = code;
            self.redpackSentInRoom += 1;
            [cfg bumpRedpack];
            FuLog(@"红包口令已发送:%@(今日红包 %ld,本房间第 %ld 次)",
                  code, (long)cfg.todayRedpack, (long)self.redpackSentInRoom);
            [self fireStateChange];
        }
        return;
    }

    // 2) 口令还看不到:点红包入口把口令面板调出来(8s 冷却,入口是开/关切换)
    NSDate *now = [NSDate date];
    if (self.lastRedpackEntryTapAt && [now timeIntervalSinceDate:self.lastRedpackEntryTapAt] < 8.0) return;
    // 40.2.0 实测红包类是 HTSLiveRedpackActivityInfo(小写 p),用完整类名直达入口;
    // tapFirstViewOfClassNameHint 已改为大小写不敏感,Redpack/RedPacket 都能命中。
    if ([FudaiScan tapFirstViewOfClassNameHint:@"HTSLiveRedpackActivityInfo"] ||
        [FudaiScan tapFirstViewOfClassNameHint:@"Redpack"] ||
        [FudaiScan tapFirstMatching:FuRedpackEntryTextKeys()]) {
        self.lastRedpackEntryTapAt = now;
        [self logOnce:@"红包入口已点开,等待口令显示"];
    }
}

#pragma mark - 中奖

- (void)detectWin {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (![FudaiScan hasVisibleViewMatching:FuWinTextKeys()]) return;
    NSDate *now = [NSDate date];
    if (self.lastWinAt && [now timeIntervalSinceDate:self.lastWinAt] < 20.0) return;
    self.lastWinAt = now;
    [cfg bumpWin];
    FuLog(@"检测到中奖提示(今日第 %ld 次)", (long)cfg.todayWin);
    if (cfg.winBanner) {
        [FudaiBanner showWithText:[NSString stringWithFormat:@"🎉 福袋中奖 · 今日第 %ld 次", (long)cfg.todayWin]];
    }
    [self fireStateChange];
}

#pragma mark - 巡逻

- (void)maybePatrol {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (cfg.patrolMode != FuPatrolModeFullPatrol || !cfg.roomPatrolAuto) return;
    if (cfg.detectOnly) return;
    if (cfg.patrolRoomTarget > 0 && cfg.patrolRooms >= cfg.patrolRoomTarget) {
        [self logOnce:[NSString stringWithFormat:@"已达巡逻房间目标 %ld,停止切台", (long)cfg.patrolRoomTarget]];
        return;
    }
    if (!self.roomEnteredAt) self.roomEnteredAt = [NSDate date];
    NSTimeInterval stayed = [[NSDate date] timeIntervalSinceDate:self.roomEnteredAt];
    if (stayed < (NSTimeInterval)self.patrolWaitSec) {
        [self logOnce:[NSString stringWithFormat:@"本房间无福袋,%.0fs 后切台", (double)self.patrolWaitSec - stayed]];
        return;
    }
    if ([FudaiScan switchToNextRoom]) {
        [cfg bumpRoom];
        self.roomEnteredAt = [NSDate date];
        self.bagSeenInRoom = NO;
        self.joinedInRoom = 0;
        FuLog(@"无福袋切台完成,累计巡逻房间 %ld", (long)cfg.patrolRooms);
        [self fireStateChange];
    } else {
        [self logOnce:@"切台失败:当前页面不是可翻页的信息流"];
        self.roomEnteredAt = [NSDate date];
    }
}

#pragma mark - 日志节流

- (void)logOnce:(NSString *)text {
    if (!text.length) return;
    if ([text isEqualToString:self.lastLogSignature]) return;
    self.lastLogSignature = text;
    FuLog(@"%@", text);
}

#pragma mark - 对外文本

- (NSString *)engineLine {
    return [NSString stringWithFormat:@"%@ · v%@ 面板(底部 sheet 全宽)",
            [[FudaiProbe shared].result statusLine], FUDAI_VER];
}

- (NSString *)stateSummary {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (!cfg.master) return @"已停止";
    if (!self.inRoom) return @"待命(未在直播间)";
    return [NSString stringWithFormat:@"运行中 · %@", FuPatrolModeName(cfg.patrolMode)];
}

- (NSString *)diagnosticText {
    FudaiConfig *cfg = [FudaiConfig shared];
    FudaiProbeResult *probe = [FudaiProbe shared].result;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:@"===== 抖音福袋助手 诊断 ====="];
    [lines addObject:[NSString stringWithFormat:@"版本: %@ (build %@)", FUDAI_VER, FUDAI_BUILD]];
    NSString *hostVersion = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    [lines addObject:[NSString stringWithFormat:@"目标: 抖音 %@ / com.ss.iphone.ugc.Aweme / %@",
                      hostVersion ?: @"?", FuJailbreakMode()]];
    [lines addObject:[NSString stringWithFormat:@"总开关: %@   模式: %@   心跳: %@",
                      cfg.master ? @"开" : @"关",
                      FuPatrolModeName(cfg.patrolMode),
                      self.running ? @"运行" : @"停止"]];
    [lines addObject:[NSString stringWithFormat:@"当前:%@", [self stateSummary]]];
    [lines addObject:[NSString stringWithFormat:@"直播间类名链: %@", self.roomClassChain ?: @"(不在直播间)"]];
    [lines addObject:@"-- 开关 --"];
    [lines addObject:[NSString stringWithFormat:@"超级福袋自动参与:%d 普通福袋自动参与:%d 口令评论:%d",
                      cfg.superBagAuto, cfg.normalBagAuto, cfg.codeCommentAuto]];
    [lines addObject:[NSString stringWithFormat:@"自动巡逻:%d 中奖横幅:%d 仅检测:%d",
                      cfg.roomPatrolAuto, cfg.winBanner, cfg.detectOnly]];
    [lines addObject:@"-- 参数 --"];
    [lines addObject:[NSString stringWithFormat:@"切台判定 %ld~%lds  福袋等待 %lds  单房间上限 %ld  今日上限 %ld  巡逻目标 %ld",
                      (long)cfg.patrolMinSec, (long)cfg.patrolMaxSec, (long)cfg.bagWaitSec,
                      (long)cfg.maxJoinPerRoom, (long)cfg.dailyJoinLimit, (long)cfg.patrolRoomTarget]];
    [lines addObject:[NSString stringWithFormat:@"口令模板: %@", cfg.codeTemplate]];
    [lines addObject:@"-- 统计 --"];
    [lines addObject:[NSString stringWithFormat:@"今日参与 %ld · 今日中奖 %ld · 巡逻房间 %ld (归属日 %@)",
                      (long)cfg.todayJoin, (long)cfg.todayWin, (long)cfg.patrolRooms, cfg.statDay]];
    [lines addObject:[NSString stringWithFormat:@"红包口令自动发送:%d · 今日红包 %ld",
                      cfg.redPacketAuto, (long)cfg.todayRedpack]];
    [lines addObject:@"-- 类名探测 --"];
    [lines addObject:[probe reportText] ?: @"(尚未完成探测)"];
    [lines addObject:@"-- 可见文本快照 --"];
    [lines addObject:[FudaiScan joinedTextsLimit:40]];
    [lines addObject:@"-- 日志 --"];
    [lines addObject:FuLogSnapshot()];
    return [lines componentsJoinedByString:@"\n"];
}

@end
