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
    return @[@"参与福袋", @"立即参与", @"我要参与", @"去参与", @"立即参加", @"抢福袋", @"参与抽奖",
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
@property (assign, nonatomic) BOOL skipThisRound;       // 0.7.26:本轮跳过(剩余时间超限/条件无法自动完成)
@property (strong, nonatomic) NSDate *bagAbsentSince;   // 0.7.24:福袋消失起点(连续消失10s判定一轮结束)
@property (assign, nonatomic) NSInteger bagRoundCount;  // 0.7.24:本房间福袋轮次
@property (strong, nonatomic) NSDate *drawWaitUntil;    // 0.7.26:开奖后等待截止时刻
@property (assign, nonatomic) BOOL drawReported;        // 0.7.26:本福袋开奖结果已输出
@property (assign, nonatomic) BOOL roomWinSeen;         // 0.7.26:本房间 detectWin 文本命中过(中奖依据)
@property (assign, nonatomic) NSInteger joinedInRoom;
@property (assign, nonatomic) NSInteger patrolWaitSec;      // 本房间「无福袋」判定时长(15~45 随机)
@property (strong, nonatomic) NSDate *roomEnteredAt;
@property (strong, nonatomic) NSDate *lastActionAt;
@property (strong, nonatomic) NSDate *lastEntryTapAt;
@property (assign, nonatomic) NSInteger entryTapCount;   // 本房间入口点按次数(熔断计数)
@property (strong, nonatomic) NSDate *lastRedpackEntryTapAt;
@property (copy, nonatomic) NSString *lastSentRedpackCode;
// 评论口令:必须在点"参与"之前抓(点完面板即切换到已参与态,口令文案消失)。
// 抓到后缓存,参与成功后再发送。0.7.12 修复此前"参与后才抓"导致永远抓不到的时序 bug。
@property (copy, nonatomic) NSString *pendingCode;
@property (strong, nonatomic) NSDate *lastCodeExtractAt;
@property (strong, nonatomic) NSDate *lastPanelTextDumpAt;
// 0.7.14:评论福袋「发评论即参与」,面板参与按钮是 Lynx 自绘(UI 树里候选恒为 0),
// 不能等点按钮成功才发评论。抓到口令后直接发;同一口令本房间只发一次防刷屏。
@property (copy, nonatomic) NSString *lastSentCommentCode;
@property (strong, nonatomic) NSDate *lastCommentSentAt;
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
    // 弹幕口令推断开关(默认关):关时只认官方数据模型/面板正则口令,不从公屏聊天猜
    [FudaiScan setDanmakuInferAllowed:[FudaiConfig shared].danmakuInfer];
    FuSetQuietLog([FudaiConfig shared].quietLog);   // 0.7.26:日志静默模式同步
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
    [FudaiScan setDanmakuInferAllowed:[FudaiConfig shared].danmakuInfer];
    FuSetQuietLog([FudaiConfig shared].quietLog);   // 0.7.26:日志静默模式同步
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
    [self stepDrawMonitor];   // 0.7.26:开奖监控(参与过的福袋开奖后输出中奖/未中奖)
    // 0.7.27:开奖结果弹窗自动关闭(H5 点「知道了」)——弹窗不关会挡住
    // 福袋浮球与后续参与,0.7.26 实测第二个福袋抢不了的直接原因
    [FudaiScan dismissLotteryResultPopupViaJS];

    BOOL detectOnly = cfg.detectOnly || cfg.patrolMode == FuPatrolModeDetectOnly;
    BOOL bagVisible = [FudaiScan hasVisibleViewMatching:FuBagTextKeys()];
    [self stepRedpackBagVisible:bagVisible];

    if (bagVisible) {
        self.bagAbsentSince = nil;
        if (!self.bagSeenInRoom) {
            self.bagSeenInRoom = YES;
            self.bagRoundCount += 1;
            self.skipThisRound = NO;
            self.drawReported = NO;
            self.drawWaitUntil = nil;
            self.roomWinSeen = NO;
            self.entryTapCount = 0;   // 0.7.27:上一轮的熔断计数不带入新轮次(弹窗期熔断后新福袋要能继续点入口)
            if (self.bagRoundCount > 1) {
                // 0.7.24 关键修复:新一轮福袋必须重新发评论才算本轮参与——
                // 每轮的口令条件独立判定,同口令去重标记必须清零,否则
                // 第二轮永远不发评论、参与永远失效(0.7.22 日志 07:49:48 新一轮实测暴露)。
                self.lastSentCommentCode = nil;
                self.lastSentRedpackCode = nil;
                self.pendingCode = nil;
                self.lastCommentSentAt = nil;
                FuLogKey(@"发现福袋(第 %ld 轮,口令去重已重置)", (long)self.bagRoundCount);
            } else {
                FuLogKey(@"发现福袋(第 1 轮)");
            }
            // 0.7.26 只抢 N 秒内开奖的福袋:数据模型 remainTime 直读,
            // 超过上限的福袋等开奖太久(用户要求只抢 5 分钟内开奖的),直接划走。
            NSNumber *remain = [FudaiScan lotteryRemainSeconds];
            if (cfg.maxDrawWaitSec > 0 && remain.intValue > (int)cfg.maxDrawWaitSec) {
                self.skipThisRound = YES;
                FuLog(@"福袋剩余 %lds 超过只抢设置(%lds),本轮跳过",
                      (long)remain.intValue, (long)cfg.maxDrawWaitSec);
            }
            // 0.7.25 多条件福袋:无法自动完成的条件(分享/粉丝团/未知类型)如实报告;
            // 0.7.26 按用户要求:条件不成立就划走,不再干等。
            NSString *unhandled = [FudaiScan lotteryUnhandledConditionText];
            if (unhandled.length) {
                FuLog(@"第 %ld 轮存在无法自动完成的条件:%@", (long)self.bagRoundCount, unhandled);
                self.skipThisRound = YES;
            }
            // 0.7.26 关注条件受开关控制:开关(autoFollow)关闭时,含关注条件的福袋也划走
            if (!cfg.autoFollow && [FudaiScan lotteryHasFollowCondition]) {
                FuLog(@"福袋需关注主播,但「关注自动点」开关未开,本轮跳过");
                self.skipThisRound = YES;
            }
            if (self.skipThisRound && cfg.patrolMode == FuPatrolModeFullPatrol && cfg.roomPatrolAuto
                && !cfg.detectOnly) {
                // 划走:把进房时刻拨到过去,maybePatrol 立即判定切台
                FuLogKey(@"条件不满足,划走下一间");
                self.roomEnteredAt = [NSDate distantPast];
                [self maybePatrol];
                return;
            }
            if (cfg.autoFollow && [FudaiScan lotteryHasFollowCondition]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if ([FudaiScan tapFollowButtonForLottery]) {
                        FuLog(@"已为福袋条件自动点关注");
                    }
                });
            }
            [self startFastLane];   // 秒抢:福袋一出现就开 150ms 快速通道
        }
    } else {
        // 0.7.24:bagSeenInRoom 此前只在进出房间时重置,福袋结束→新一轮出现
        // 不会重新报告(07:49:48 新福袋没打"检测到福袋出现"的根因)。
        // 连续消失 10s 判定本轮结束,重置检测标记。
        if (!self.bagAbsentSince) self.bagAbsentSince = [NSDate date];
        if (self.bagSeenInRoom &&
            [[NSDate date] timeIntervalSinceDate:self.bagAbsentSince] >= 10.0) {
            self.bagSeenInRoom = NO;
            FuLog(@"福袋已结束(消失超10s),等待新一轮");
        }
        // 0.7.26 开奖等待期:挡切台;到期仍无新福袋才切下一间
        if (self.drawWaitUntil) {
            NSDate *nowD = [NSDate date];
            if ([nowD timeIntervalSinceDate:self.drawWaitUntil] >= 0) {
                if (self.bagSeenInRoom) {
                    self.drawWaitUntil = nil;   // 等待期间有新福袋,继续抢(轮报告处会重置)
                } else {
                    FuLogKey(@"开奖等待结束,无新福袋,切下一间");
                    self.drawWaitUntil = nil;
                    self.drawReported = NO;
                    self.roomWinSeen = NO;
                    self.roomEnteredAt = [NSDate distantPast];
                    [self maybePatrol];
                }
            }
            if (self.drawWaitUntil) {
                [self logOnce:[NSString stringWithFormat:@"开奖等待中(剩 %.0fs),暂不切台",
                               [self.drawWaitUntil timeIntervalSinceDate:nowD]]];
            }
            return;
        }
        [self maybePatrol];
        return;
    }

    // 0.7.26:本轮跳过(剩余时间超限/条件不成立)——不发评论不点参与
    if (self.skipThisRound) return;

    if (detectOnly) {
        [self logOnce:@"仅检测模式:福袋可见,不参与"];
        return;
    }

    // 0.7.14:评论口令独立于「参与按钮」流程。评论福袋发评论即参与,而面板参与按钮
    // 是 Lynx 自绘(UI 树候选恒为 0,点不中),所以不能等 stepJoin 点按钮成功才发评论。
    // 放在这里每拍都抓一次(内部有 1s 抓取节流 + 同口令房间去重 + 8s 发送节流)。
    if (cfg.codeCommentAuto) [self captureCodeBeforeJoin];

    [self stepJoin];
}

- (void)enterRoom {
    FudaiConfig *cfg = [FudaiConfig shared];
    self.inRoom = YES;
    self.bagSeenInRoom = NO;
    self.skipThisRound = NO;
    self.bagAbsentSince = nil;
    self.bagRoundCount = 0;
    self.drawWaitUntil = nil;
    self.drawReported = NO;
    self.roomWinSeen = NO;
    self.joinedInRoom = 0;
    self.roomEnteredAt = [NSDate date];
    self.lastLogSignature = nil;
    self.lastSentRedpackCode = nil;
    self.pendingCode = nil;
    self.lastCodeExtractAt = nil;
    self.lastPanelTextDumpAt = nil;
    self.entryTapCount = 0;
    self.lastSentCommentCode = nil;
    self.lastCommentSentAt = nil;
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
    self.skipThisRound = NO;
    self.bagAbsentSince = nil;
    self.bagRoundCount = 0;
    self.drawWaitUntil = nil;
    self.drawReported = NO;
    self.roomWinSeen = NO;
    self.joinedInRoom = 0;
    self.roomClassChain = nil;
    self.lastLogSignature = nil;
    self.pendingCode = nil;
    self.lastCodeExtractAt = nil;
    self.lastSentCommentCode = nil;
    self.lastCommentSentAt = nil;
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
    // 0.7.22:数据模型直读——本福袋已参与就不再点(userHasOrdered=YES)
    NSNumber *ordered = [FudaiScan lotteryUserHasOrdered];
    if (ordered.boolValue) {
        [self logOnce:@"数据模型直读:本福袋已参与(userHasOrdered=1),跳过参与点击"];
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

    // 0.7.14:口令抓取已移到 tick 里独立执行(见 tick 的 bagVisible 分支),
    // 不再依赖参与按钮是否点中;这里只管点参与按钮。

    if ([FudaiScan tapJoinButtonMatching:FuJoinTextKeys() minYRatio:0.35]) {
        [self didJoinBagSuper:superBag];
        return;
    }

    // 还没弹出参与按钮:点福袋入口把面板调出来,下一拍再找按钮
    // 8s 冷却:福袋入口是开/关切换,每秒连点会把刚打开的面板又关上,永远到不了参与按钮
    // 0.7.18 熔断:连续点 3 次入口仍找不到参与按钮(面板是 Lynx 自绘,UI 树里没有按钮),
    // 停止再点入口——继续点只会反复开关面板:半透明遮罩挡住整个直播间,福袋倒计时也会
    // 因面板反复重建而冻结。评论福袋发评论即参与,本来就不需要这个面板。
    NSDate *entryNow = [NSDate date];
    if (self.entryTapCount >= 3) {
        [self logOnce:@"面板参与按钮不可寻,已熔断入口点击(参与按钮查找继续:UI树→H5注入→无障碍→坐标)"];
        // 一次性直读参与状态,确认 userHasOrdered/candidateState 字段语义
        static BOOL stateLogged = NO;
        if (!stateLogged) {
            stateLogged = YES;
            FuLog(@"参与状态直读:userHasOrdered=%@ candidateState=%@(nil=字段/实例未就绪)",
                  [FudaiScan lotteryUserHasOrdered], [FudaiScan lotteryCandidateState]);
        }
        return;
    }
    if (self.lastEntryTapAt && [entryNow timeIntervalSinceDate:self.lastEntryTapAt] < 8.0) return;
    // 0.7.21 入口三级:④KVC 直取 lotteryButton 精准点按 → ⑤Fragment.lotteryItemClick
    // 官方入口直调 → 原视觉匹配兜底。前两级来自逆向(IESLiveLotteryFragment/FloatingView),
    // 不受 Lynx 渲染时序与坐标猜测影响。计熔断数防面板反复重建。
    BOOL opened = NO;
    UIView *lotBtn = [FudaiScan lotteryFloatingButton];
    if (lotBtn) {
        opened = [FudaiScan tap:lotBtn];
        if (opened) [self logOnce:@"福袋入口已点开(KVC lotteryButton 直取)"];
    }
    if (!opened) opened = [FudaiScan invokeFragmentLotteryItemClick];
    if (!opened) {
        opened = [FudaiScan tapFirstViewOfClassNameHint:@"LotteryFloatingView"] ||
                 [FudaiScan tapFirstMatching:FuBagTextKeys()];
    }
    if (opened) {
        self.lastEntryTapAt = entryNow;
        self.entryTapCount += 1;
        self.lastActionAt = now;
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
    FuLogKey(@"已点击参与福袋(本房间第 %ld 次,今日第 %ld 次)",
          (long)self.joinedInRoom, (long)cfg.todayJoin);
    [self fireStateChange];

    if (cfg.codeCommentAuto) {
        // 0.7.14:参与前抓到口令时通常已发过(评论即参与);这里只处理尚未发送的情况。
        NSString *code = self.pendingCode;
        NSString *source = @"参与前缓存";
        self.pendingCode = nil;
        if (!code.length) { code = [FudaiScan extractCode]; source = @"参与后补抓"; }
        BOOL usedTemplate = NO;
        NSString *tpl = cfg.codeTemplate;
        if (!code.length && tpl.length && ![tpl isEqualToString:@"口令"]) {
            code = tpl;
            usedTemplate = YES;
            source = @"兜底模板";
            FuLog(@"未抓到动态口令,使用兜底模板「%@」", code);
        }
        if (code.length) {
            [self sendCommentCode:code source:source usedTemplate:usedTemplate];
        } else {
            FuLog(@"%@福袋未取到口令文本且无兜底模板,跳过评论注入",
                  superBag ? @"超级" : @"普通");
        }
    }
}

// 发送评论口令的统一入口(去重 + 节流 + 延迟注入)。
// 0.7.14:评论福袋「发评论即参与」,这是参与动作本身,不再依赖点中 Lynx 参与按钮。
- (void)sendCommentCode:(NSString *)code source:(NSString *)source usedTemplate:(BOOL)usedTemplate {
    if (!code.length) return;
    // 同一口令本房间只发一次;且两次发送间隔至少 8s,防抖。
    if ([code isEqualToString:self.lastSentCommentCode]) return;
    NSDate *now = [NSDate date];
    if (self.lastCommentSentAt && [now timeIntervalSinceDate:self.lastCommentSentAt] < 8.0) return;
    self.lastSentCommentCode = code;
    self.lastCommentSentAt = now;
    NSString *finalCode = code;
    NSString *src = source ?: @"口令";
    BOOL tpl = usedTemplate;
    // 0.7.19:injectComment 改异步(主线程零忙等,防 tick 重入卡死),记账挪进回调
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [FudaiScan injectComment:finalCode
                      completion:^(BOOL ok) {
            if (ok) {
                FuLogKey(@"发送口令:%@(%@)%@", finalCode, src, tpl ? @"·兜底" : @"");
            } else {
                // 发送失败:清掉去重标记,下一拍可重试(否则被标记卡住永不重试)
                if ([finalCode isEqualToString:self.lastSentCommentCode]) self.lastSentCommentCode = nil;
                FuLog(@"口令发送失败:%@(未找到输入框或发送按钮)", finalCode);
            }
        }];
    });
}

// 参与前抓口令:抓到后【直接发评论】(评论福袋的参与动作),同时缓存供记账用。
- (void)captureCodeBeforeJoin {
    NSDate *now = [NSDate date];
    // 1s 节流:同一面板每秒最多抓一次,避免 Lynx 无障碍遍历过重。
    if (self.lastCodeExtractAt && [now timeIntervalSinceDate:self.lastCodeExtractAt] < 1.0) return;
    self.lastCodeExtractAt = now;
    NSString *code = [FudaiScan extractCodeQuiet:YES];
    if (code.length) {
        // 0.7.20:同一口令已发送过就不再打"抓到福袋口令"(此前每 2s 刷屏一条)
        if (![code isEqualToString:self.lastSentCommentCode]) {
            self.pendingCode = code;
            BOOL danmaku = [FudaiScan danmakuInferAllowed];
            FuLog(@"抓到福袋口令:%@(%@)", code, danmaku ? @"弹幕/面板口令" : @"官方口令");
            // 0.7.14:评论福袋发评论即参与,直接发,不等参与按钮。
            [self sendCommentCode:code
                           source:(danmaku ? @"弹幕/面板口令" : @"官方口令")
                     usedTemplate:NO];
        }
    }
    // 0.7.25:面板文本快照已彻底移除——它是 0.7.14 时代的诊断工具(口令提取失败时
    // 看屏上有什么文本),数据模型提取稳定后已无用;且评论区内容一直在变,
    // 每 4s 比对都判"变化",每 5s 刷一条,被用户当成"复制评论区"。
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

    // 0.7.14:口令抓取已移到 tick 独立执行,秒抢通道只管抢参与按钮。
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
    // 0.7.19:injectComment 异步化,成功后再记账(失败/被守卫拒绝则下一拍 tick 重试)
    NSString *code = [FudaiScan extractCode];
    if (code.length >= 2) {
        if ([code isEqualToString:self.lastSentRedpackCode]) return;
        // 0.7.20:福袋路径已发过同一口令就不再重发(0.7.19 实测同一条评论发了两遍)
        if ([code isEqualToString:self.lastSentCommentCode]) return;
        NSString *rp = code;
        FudaiConfig *cfgRef = cfg;
        [FudaiScan injectComment:rp
                      completion:^(BOOL ok) {
            if (!ok) return;
            self.lastSentRedpackCode = rp;
            self.lastSentCommentCode = rp;   // 双路径共享去重
            self.redpackSentInRoom += 1;
            [cfgRef bumpRedpack];
            FuLogKey(@"红包口令已发送:%@(今日红包 %ld,本房间第 %ld 次)",
                  rp, (long)cfgRef.todayRedpack, (long)self.redpackSentInRoom);
            [self fireStateChange];
        }];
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
    self.roomWinSeen = YES;   // 0.7.26:开奖监控的中奖依据
    [cfg bumpWin];
    FuLogKey(@"检测到中奖提示(今日第 %ld 次)", (long)cfg.todayWin);
    if (cfg.winBanner) {
        [FudaiBanner showWithText:[NSString stringWithFormat:@"🎉 福袋中奖 · 今日第 %ld 次", (long)cfg.todayWin]];
    }
    [self fireStateChange];
}

// 0.7.26:开奖监控。本房间参与过的福袋,数据模型直读 realDrawTime/status,
// 开奖后输出「中奖/未中奖」关键日志(静默模式下也输出),然后进入开奖等待期
// (drawWaitSec 参数,默认 60s):期间无新福袋自动切下一间。
- (void)stepDrawMonitor {
    if (!self.joinedInRoom) return;           // 本房间参与过才有监控意义
    if (self.drawReported) return;            // 结果已输出
    if (![FudaiScan lotteryHasDrawn]) return; // 数据模型:未开奖
    self.drawReported = YES;
    FudaiConfig *cfg = [FudaiConfig shared];
    if (self.roomWinSeen) {
        FuLogKey(@"开奖结果:🎉 中奖!");
    } else {
        FuLogKey(@"开奖结果:未中奖%@", [FudaiScan lotteryDrawSummary] ?: @"");
    }
    NSInteger wait = MAX(10, cfg.drawWaitSec);
    self.drawWaitUntil = [[NSDate date] dateByAddingTimeInterval:(NSTimeInterval)wait];
    FuLog(@"已进入开奖等待期 %lds,期间无新福袋切下一间", (long)wait);
    // 0.7.27:开奖后立即重新判定房间福袋——同房间第二个福袋已出现时,
    // 下一拍就触发「发现福袋(第N+1轮)」重新参与,不等 10s 消失判定;
    // 若无新福袋,轮次保持重置,开奖等待期到期后正常切台。
    self.bagSeenInRoom = NO;
    self.bagAbsentSince = nil;
    [self fireStateChange];
}

#pragma mark - 巡逻

- (void)maybePatrol {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (self.drawWaitUntil) return;   // 0.7.26:开奖等待期不切台(到期处理在 tick 里)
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
    [lines addObject:[NSString stringWithFormat:@"自动巡逻:%d 中奖横幅:%d 仅检测:%d 弹幕推断:%d 关注自动点:%d 日志静默:%d",
                      cfg.roomPatrolAuto, cfg.winBanner, cfg.detectOnly, cfg.danmakuInfer,
                      cfg.autoFollow, cfg.quietLog]];
    [lines addObject:@"-- 参数 --"];
    [lines addObject:[NSString stringWithFormat:@"切台判定 %ld~%lds  福袋等待 %lds  单房间上限 %ld  今日上限 %ld  巡逻目标 %ld",
                      (long)cfg.patrolMinSec, (long)cfg.patrolMaxSec, (long)cfg.bagWaitSec,
                      (long)cfg.maxJoinPerRoom, (long)cfg.dailyJoinLimit, (long)cfg.patrolRoomTarget]];
    [lines addObject:[NSString stringWithFormat:@"只抢 %lds 内开奖(0=不限)  开奖后等待 %lds",
                      (long)cfg.maxDrawWaitSec, (long)cfg.drawWaitSec]];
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
