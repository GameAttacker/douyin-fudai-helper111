//
//  FudaiScan.m
//

#import "FudaiScan.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <WebKit/WebKit.h>

static const NSInteger kMaxWalkNodes = 8000;
static const NSInteger kMaxWalkDepth = 60;

const NSInteger FudaiUITagMin = 209530;
const NSInteger FudaiUITagMax = 209539;

BOOL FuIsOwnChrome(UIView *view) {
    return view.tag >= FudaiUITagMin && view.tag <= FudaiUITagMax;
}

@interface FudaiScan (Private)
+ (void)walkFrom:(UIView *)root block:(void (^)(UIView *view, NSInteger depth, BOOL *stop))block;
+ (BOOL)matches:(NSString *)text keywords:(NSArray<NSString *> *)keywords;
+ (NSArray<UIView *> *)editableViews;
+ (UIButton *)findSendControl;
+ (BOOL)tap:(UIView *)view atPoint:(CGPoint)point;
+ (NSArray<UIView *> *)rankCandidates:(NSArray<UIView *> *)candidates;
+ (NSInteger)scoreOfCandidate:(UIView *)v screenH:(CGFloat)H;
+ (BOOL)tapAccessibilityElementMatching:(NSArray<NSString *> *)keywords;
+ (BOOL)tapA11yElementMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio;
+ (BOOL)tapJoinButtonAtPanelBottom;
+ (BOOL)tapScreenPoint:(CGPoint)screenPoint;
+ (BOOL)tapFirstViewOfClassNameHint:(NSString *)hint;
+ (NSString *)accessibilityTextsJoinedLimit:(NSInteger)limit;
// 0.7.23:H5 DOM 直点(WKWebView JS 注入)与诊断
+ (NSArray<WKWebView *> *)fuPanelWebViews;
+ (void)evalJSInPanelWebViews:(NSString *)js completion:(void (^)(NSString *desc, id result))done;
+ (BOOL)tapJoinButtonViaJS:(NSArray<NSString *> *)keywords;
+ (void)dismissLotteryResultPopupViaJS;
+ (void)dumpPanelDomOnce;
+ (BOOL)lotteryPanelShowing;
// 0.7.25 多条件福袋
+ (NSArray *)currentLotteryConditions;
+ (NSString *)lotteryUnhandledConditionText;
+ (BOOL)lotteryHasFollowCondition;
+ (BOOL)tapFollowButtonForLottery;
@end

#pragma mark - 文本提取

// 抖音把一堆容器类的类名塞进 accessibilityLabel(Layer/Container/View/Node 等),
// 这些不是口令也不是可见文案,会污染文本采集与诊断。按后缀 + 无中文判定剔除。
static BOOL FuIsContainerNoise(NSString *text) {
    if (text.length < 4 || text.length > 40) return NO;
    // 含中文的一律保留(口令可能是中文)
    for (NSInteger i = 0; i < (NSInteger)text.length; i++) {
        if ([text characterAtIndex:i] > 127) return NO;
    }
    NSArray *suffixes = @[@"Layer", @"Container", @"View", @"Node", @"Wrapper", @"View_ctrl",
                          @"view", @"layer", @"container"];
    for (NSString *s in suffixes) {
        if ([text hasSuffix:s]) return YES;
    }
    return NO;
}

@implementation FudaiScan

// 弹幕口令推断是否放行(由引擎按配置开关同步,默认 NO=关)
static BOOL fuDanmakuInferAllowed = NO;
+ (void)setDanmakuInferAllowed:(BOOL)allowed { fuDanmakuInferAllowed = allowed; }
+ (BOOL)danmakuInferAllowed { return fuDanmakuInferAllowed; }

+ (NSString *)textOfView:(UIView *)view {
    if (!view) return nil;
    NSString *text = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        text = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)view;
        text = [btn titleForState:UIControlStateNormal];
        if (!text.length) text = btn.currentTitle;
    } else if ([view isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)view;
        text = field.text.length ? field.text : field.placeholder;
    } else if ([view isKindOfClass:[UITextView class]]) {
        text = ((UITextView *)view).text;
    }
    if (!text.length) {
        NSString *label = view.accessibilityLabel;
        if ([label isKindOfClass:[NSString class]] && label.length) text = label;
    }
    return text.length ? text : nil;
}

#pragma mark - 遍历

+ (void)walkFrom:(UIView *)root block:(void (^)(UIView *view, NSInteger depth, BOOL *stop))block {
    if (!root || !block) return;
    if (FuIsOwnChrome(root)) return;
    NSMutableArray<NSArray *> *stack = [NSMutableArray array];
    [stack addObject:@[root, @0]];
    NSInteger visited = 0;
    BOOL stop = NO;
    while (stack.count) {
        NSArray *item = stack.lastObject;
        [stack removeLastObject];
        UIView *view = item[0];
        NSInteger depth = [item[1] integerValue];
        visited += 1;
        if (visited > kMaxWalkNodes || stop) break;
        block(view, depth, &stop);
        if (stop) break;
        if (depth >= kMaxWalkDepth) continue;
        NSArray<UIView *> *subviews = view.subviews;
        for (NSInteger i = (NSInteger)subviews.count - 1; i >= 0; i--) {
            UIView *sub = subviews[(NSUInteger)i];
            if (sub.hidden || sub.alpha < 0.01) continue;
            if (FuIsOwnChrome(sub)) continue;   // 插件面板/悬浮球/横幅整棵跳过
            [stack addObject:@[sub, @(depth + 1)]];
        }
    }
}

+ (BOOL)matches:(NSString *)text keywords:(NSArray<NSString *> *)keywords {
    if (!text.length || !keywords.count) return NO;
    for (NSString *key in keywords) {
        if (!key.length) continue;
        if ([text rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

#pragma mark - 环境

+ (UIWindow *)keyWindow {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *fallback = nil;
    for (UIWindow *win in app.windows) {
        if (!win.isHidden && win.alpha > 0.01) {
            if (win.isKeyWindow) return win;
            if (!fallback) fallback = win;
        }
    }
    if (fallback) return fallback;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                if (win.isKeyWindow) return win;
            }
        }
    }
    return app.windows.firstObject;
}

+ (UIViewController *)topViewController {
    UIViewController *vc = [self keyWindow].rootViewController;
    NSInteger guard = 0;
    while (vc && guard < 20) {
        guard += 1;
        if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            vc = vc.presentedViewController;
            continue;
        }
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *top = ((UINavigationController *)vc).topViewController;
            if (top) { vc = top; continue; }
        }
        if ([vc isKindOfClass:[UITabBarController class]]) {
            UIViewController *sel = ((UITabBarController *)vc).selectedViewController;
            if (sel) { vc = sel; continue; }
        }
        if ([vc isKindOfClass:[UISplitViewController class]]) {
            UIViewController *last = ((UISplitViewController *)vc).viewControllers.lastObject;
            if (last) { vc = last; continue; }
        }
        break;
    }
    // 我们的面板/横幅不算页面:面板开着时 topVC 仍要指向直播间,
    // 否则 looksLikeLiveRoom 误判「离开直播间」,引擎跟着停(实测诊断:类名链变成 FuPanelVC…)
    while (vc && [NSStringFromClass([vc class]) rangeOfString:@"FuPanelVC"].location != NSNotFound) {
        vc = vc.presentingViewController;
    }
    return vc;
}

+ (NSString *)topViewControllerClassChain {
    UIViewController *vc = [self topViewController];
    if (!vc) return @"?";
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    Class cls = [vc class];
    for (NSInteger i = 0; i < 4 && cls; i++) {
        [chain addObject:NSStringFromClass(cls)];
        cls = class_getSuperclass(cls);
    }
    return [chain componentsJoinedByString:@" < "];
}

+ (BOOL)looksLikeLiveRoom {
    NSString *chain = [self topViewControllerClassChain];
    NSArray *roomKeys = @[@"Live", @"Room", @"HTS"];
    for (NSString *key in roomKeys) {
        if ([chain rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    // 类名不含 Live 时,再看层级里有没有直播间专属视图(悬挂福袋/礼物面板/观众列表)
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block BOOL hit = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls rangeOfString:@"LiveRoom" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"HTSLive" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            hit = YES;
            *stop = YES;
        }
    }];
    return hit;
}

#pragma mark - 视图检索

+ (NSArray<UIView *> *)viewsMatching:(NSArray<NSString *> *)keywords limit:(NSInteger)limit {
    UIWindow *win = [self keyWindow];
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    if (!win || !keywords.count) return found;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *text = [self textOfView:view];
        if (![self matches:text keywords:keywords]) return;
        if (view.bounds.size.width < 1 || view.bounds.size.height < 1) {
            // 文本节点常挂在 0 尺寸容器上,取其父视图作为点击目标
            UIView *parent = view.superview;
            if (parent && parent.bounds.size.width > 8 && parent.bounds.size.height > 8) {
                [found addObject:parent];
                return;
            }
        }
        [found addObject:view];
        if (limit > 0 && (NSInteger)found.count >= limit) *stop = YES;
    }];
    return found;
}

+ (BOOL)hasVisibleViewMatching:(NSArray<NSString *> *)keywords {
    return [self viewsMatching:keywords limit:1].count > 0;
}

+ (NSString *)joinedTextsLimit:(NSInteger)limit {
    UIWindow *win = [self keyWindow];
    if (!win) return @"";
    NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSet];
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *text = [self textOfView:view];
        if (text.length > 0 && text.length < 60 && !FuIsContainerNoise(text)) [set addObject:text];
        if (limit > 0 && (NSInteger)set.count >= limit) *stop = YES;
    }];
    return [[set array] componentsJoinedByString:@" | "];
}

// Lynx/H5 福袋面板的文本不在 UILabel 里,而是挂在 accessibilityElements 上。
// 这里把这些元素的 label/value 也收集进来,供口令提取使用。
+ (NSString *)accessibilityTextsJoinedLimit:(NSInteger)limit {
    UIWindow *win = [self keyWindow];
    if (!win) return @"";
    NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSet];
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSArray *elements = view.accessibilityElements;
        if (![elements isKindOfClass:[NSArray class]]) return;
        for (id el in elements) {
            if (![el respondsToSelector:@selector(accessibilityLabel)]) continue;
            NSString *label = [el accessibilityLabel];
            if ([label isKindOfClass:[NSString class]] && label.length > 0 && label.length < 60 &&
                !FuIsContainerNoise(label)) {
                [set addObject:label];
            }
            if ([el respondsToSelector:@selector(accessibilityValue)]) {
                NSString *val = [el accessibilityValue];
                if ([val isKindOfClass:[NSString class]] && val.length > 0 && val.length < 60 &&
                    !FuIsContainerNoise(val)) {
                    [set addObject:val];
                }
            }
            if (limit > 0 && (NSInteger)set.count >= limit) { *stop = YES; return; }
        }
    }];
    return [[set array] componentsJoinedByString:@" | "];
}

#pragma mark - 交互

// 合成触摸兜底已移除(适配 40.2.0 的稳定性改动):
// 一次性 dump UITouch/UIEvent 的私有字段名。合成触摸一旦放弃就调用,
// 把当前 iOS 版本的真实字段名打进日志,便于按实际字段适配(无需 IDA,
// 因为这些字段属于系统 UIKit,不在抖音二进制里)。只打印一次,不刷屏。
static void FuDumpTouchIVarsOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class classes[] = {[UITouch class], [UIEvent class]};
        const char *labels[] = {"UITouch", "UIEvent"};
        for (size_t c = 0; c < 2; c++) {
            unsigned int n = 0;
            Ivar *ivars = class_copyIvarList(classes[c], &n);
            NSMutableArray *names = [NSMutableArray arrayWithCapacity:n];
            for (unsigned int i = 0; i < n; i++) {
                const char *nm = ivar_getName(ivars[i]);
                if (nm) [names addObject:[NSString stringWithUTF8String:nm]];
            }
            if (ivars) free(ivars);
            FuLog(@"%s 私有字段(%u): %@", labels[c], n,
                  [names componentsJoinedByString:@", "]);
        }
    });
}

// 合成触摸(最后兜底):福袋入口 IESLiveLotteryFloatingView 是 Lynx/H5 容器,
// 既不是 UIControl、accessibilityActivate 也不响应,只能伪造 UITouch 走 sendEvent:。
//
// 背景:曾因怀疑它导致闪退而移除,但已确认闪退真凶是 FudaiProbe 探测卡死
// (0.7.6 修复),与合成触摸无关;移除后实测"福袋可见但没有可点按的参与入口",
// 福袋一枚都点不进去。故恢复该兜底。
//
// 安全加固(降低字段漂移风险):
//  1) 先用 runtime 校验所需私有 ivar 真实存在,缺字段就放弃,不盲目 KVC 写入;
//  2) 坐标字段名跨 iOS 版本有差异(13+ 多为 _tapLocation,更早为 _locationInWindow),
//     按运行时实际存在的名字选用;
//  3) 写入与 sendEvent: 全部 @try 包住,字段类型不符抛出的 NSException 可捕获;
//  4) 只有字段齐全时才构造/发送事件,避免残缺 touch 进 sendEvent: 触发 SIGSEGV。
static BOOL FuSynthesizeTap(UIView *view, CGPoint point) {
    UIWindow *win = view.window ?: [FudaiScan keyWindow];
    if (!win) return NO;
    CGPoint windowPoint = [view convertPoint:point toView:win];

    Class touchCls = [UITouch class];
    const char *locKey = NULL;
    if (class_getInstanceVariable(touchCls, "_tapLocation")) locKey = "_tapLocation";
    else if (class_getInstanceVariable(touchCls, "_locationInWindow")) locKey = "_locationInWindow";
    if (!locKey) {
        FuLog(@"合成触摸跳过:UITouch 无可用坐标字段");
        FuDumpTouchIVarsOnce();
        return NO;
    }
    const char *need[] = {"_phase", "_window", "_view"};
    for (size_t i = 0; i < sizeof(need) / sizeof(need[0]); i++) {
        if (!class_getInstanceVariable(touchCls, need[i])) {
            FuLog(@"合成触摸跳过:UITouch 缺少私有字段 %s", need[i]);
            FuDumpTouchIVarsOnce();
            return NO;
        }
    }
    NSString *locKeyStr = [NSString stringWithUTF8String:locKey];

    @try {
        UITouch *touch = [[UITouch alloc] init];
        [touch setValue:[NSValue valueWithCGPoint:windowPoint] forKey:locKeyStr];
        [touch setValue:[NSDate date] forKey:@"_timestamp"];
        [touch setValue:@(1) forKey:@"_tapCount"];
        [touch setValue:@(UITouchPhaseBegan) forKey:@"_phase"];
        [touch setValue:win forKey:@"_window"];
        [touch setValue:view forKey:@"_view"];
        [touch setValue:@[] forKey:@"_gestureRecognizers"];

        UIEvent *event = [[UIEvent alloc] init];
        NSMethodSignature *sig = [event methodSignatureForSelector:@selector(_addTouch:forDelayedDelivery:)];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:event];
            [inv setSelector:@selector(_addTouch:forDelayedDelivery:)];
            id touchArg = touch;
            BOOL noDelivery = NO;
            [inv setArgument:&touchArg atIndex:2];
            [inv setArgument:&noDelivery atIndex:3];
            [inv invoke];
        } else {
            [event setValue:[NSSet setWithObject:touch] forKey:@"_touches"];
        }
        [[UIApplication sharedApplication] sendEvent:event];

        [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
        [touch setValue:[NSValue valueWithCGPoint:windowPoint] forKey:locKeyStr];
        [[UIApplication sharedApplication] sendEvent:event];
        // 每秒最多一条,避免 tick 高频触发刷屏
        static NSTimeInterval lastSynthLog = 0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - lastSynthLog > 1.0) {
            FuLog(@"已用合成触摸点按 %@ %@", NSStringFromClass([view class]),
                  NSStringFromCGPoint(windowPoint));
            lastSynthLog = now;
        }
        return YES;
    } @catch (NSException *e) {
        FuLog(@"合成触摸失败(%@),放弃", e.name);
        FuDumpTouchIVarsOnce();
        return NO;
    }
}

+ (BOOL)tap:(UIView *)view {
    if (!view) return NO;
    return [self tap:view
             atPoint:CGPointMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds))];
}

+ (BOOL)tap:(UIView *)view atPoint:(CGPoint)point {
    if (!view) return NO;
    UIView *cursor = view;
    for (NSInteger i = 0; i < 6 && cursor; i++) {
        if ([cursor isKindOfClass:[UIControl class]] && cursor.isUserInteractionEnabled) {
            [(UIControl *)cursor sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        cursor = cursor.superview;
    }
    if ([view respondsToSelector:@selector(accessibilityActivate)] && view.accessibilityActivate) {
        return YES;
    }
    if ([view respondsToSelector:@selector(sendActionsForControlEvents:)]) {
        [(UIControl *)view sendActionsForControlEvents:UIControlEventTouchUpInside];
        return YES;
    }
    return FuSynthesizeTap(view, point);
}

// 候选打分:优先「是按钮」>「屏幕靠下」>「不是超大容器」。
// 参与按钮几乎总在面板底部且是 UIControl;而「参与规则」这类纯文本在顶部,得分低。
+ (NSInteger)scoreOfCandidate:(UIView *)v screenH:(CGFloat)H {
    NSInteger score = 0;
    UIView *cur = v;
    for (NSInteger i = 0; i < 6 && cur; i++) {
        if ([cur isKindOfClass:[UIControl class]]) { score += 1000; break; }
        cur = cur.superview;
    }
    if (!v.userInteractionEnabled) score -= 300;
    CGRect f = [v convertRect:v.bounds toView:nil];
    if (f.size.height > 0) score += (NSInteger)(f.origin.y / MAX(H, 1) * 200.0);
    if (f.size.width * f.size.height > 60000) score -= 150;   // 整块容器不是按钮
    return score;
}

+ (NSArray<UIView *> *)rankCandidates:(NSArray<UIView *> *)candidates {
    UIWindow *win = [self keyWindow];
    CGFloat H = win ? win.bounds.size.height : 800.0;
    return [candidates sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        NSInteger sa = [self scoreOfCandidate:a screenH:H];
        NSInteger sb = [self scoreOfCandidate:b screenH:H];
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
}

// 无障碍元素兜底:福袋面板常是 Lynx/H5,文本不在 UILabel 里,
// 但 iOS 会把 web 内容暴露成 accessibilityElements(label + 屏幕坐标 frame)。
+ (BOOL)tapAccessibilityElementMatching:(NSArray<NSString *> *)keywords {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block BOOL done = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (done) { *stop = YES; return; }
        NSArray *elements = view.accessibilityElements;
        if (![elements isKindOfClass:[NSArray class]] || !elements.count) return;
        for (id el in elements) {
            // accessibilityElements 里的对象不一定是 UIAccessibility 对象,
            // 直接发 accessibilityLabel/accessibilityFrame 可能抛 unrecognized selector。
            if (![el respondsToSelector:@selector(accessibilityLabel)] ||
                ![el respondsToSelector:@selector(accessibilityFrame)]) continue;
            NSString *label = [el accessibilityLabel];
            if (![self matches:label keywords:keywords]) continue;
            CGRect frame = [el accessibilityFrame];
            if (frame.size.width < 8 || frame.size.height < 8) continue;
            FuLog(@"无障碍元素命中「%@」,屏幕坐标 %@", label, NSStringFromCGRect(frame));
            if ([self tapScreenPoint:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))]) {
                done = YES;
                *stop = YES;
                return;
            }
        }
    }];
    return done;
}

// accessibilityFrame 是屏幕坐标;转窗口坐标后 hitTest 拿到真实视图再点
// 按类名子串找视图并点按:抖音直播间福袋入口固定是 IESLiveLotteryFloatingView,
// 类名定位比文本匹配快且不受 Lynx/H5 渲染影响
+ (BOOL)tapFirstViewOfClassNameHint:(NSString *)hint {
    if (!hint.length) return NO;
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block UIView *hit = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (hit) { *stop = YES; return; }
        // 大小写不敏感:40.2.0 实测红包类是 HTSLiveRedpackActivityInfo(小写 p),
        // 调用方可能写 RedPacket/Redpack,大小写敏感会导致入口永远匹配不到。
        if ([[NSStringFromClass([view class]) lowercaseString] rangeOfString:[hint lowercaseString]].location != NSNotFound) {
            hit = view;
            *stop = YES;
        }
    }];
    return hit ? [self tap:hit] : NO;
}

+ (BOOL)tapScreenPoint:(CGPoint)screenPoint {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGPoint local = CGPointMake(screenPoint.x - win.frame.origin.x,
                                screenPoint.y - win.frame.origin.y);
    UIView *hit = [win hitTest:local withEvent:nil];
    if (!hit) return NO;
    return [self tap:hit atPoint:[hit convertPoint:local fromView:win]];
}

+ (BOOL)tapFirstMatching:(NSArray<NSString *> *)keywords {
    NSArray<UIView *> *candidates = [self viewsMatching:keywords limit:10];
    for (UIView *view in [self rankCandidates:candidates]) {
        if ([self tap:view]) return YES;
    }
    return [self tapAccessibilityElementMatching:keywords];
}

// 参与按钮专用:先按屏幕坐标过滤掉顶部悬浮条,再点。
// 0.7.13:顶部悬浮条有「参与人数500+」,裸文本会命中;真正的参与按钮在面板底部。
// 0.7.20:0.7.19 实测福袋面板是 Lynx 自绘,UIView 树候选恒 0,按钮永远点不到。
// 三级查找:UI 树 → 无障碍元素(带下半屏过滤,防悬浮条「参与人数」) → 面板特征坐标兜底。
+ (BOOL)tapJoinButtonMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio {
    UIWindow *win = [self keyWindow];
    CGFloat H = win ? win.bounds.size.height : 800.0;
    CGFloat minY = H * minYRatio;
    NSArray<UIView *> *candidates = [self viewsMatching:keywords limit:15];
    NSMutableArray<UIView *> *low = [NSMutableArray array];
    for (UIView *view in candidates) {
        CGRect f = [view convertRect:view.bounds toView:nil];
        CGFloat cy = CGRectGetMidY(f);
        if (cy >= minY) [low addObject:view];
    }
    // 降噪:候选恒为 0(Lynx 自绘)时每拍打印会刷屏几百条,只在计数变化时打一次。
    static NSInteger lastC = -1, lastL = -1;
    if ((NSInteger)candidates.count != lastC || (NSInteger)low.count != lastL) {
        lastC = (NSInteger)candidates.count;
        lastL = (NSInteger)low.count;
        FuLog(@"参与按钮筛选:候选 %lu → 下半屏 %lu (minY=%.0f)",
              (unsigned long)candidates.count, (unsigned long)low.count, minY);
    }
    for (UIView *view in [self rankCandidates:low]) {
        if ([self tap:view]) return YES;
    }
    // ⓪ H5 DOM 直点(0.7.23 核心):逆向确认原生侧无任何参与 API(melon 端点只有
    // check_user_right/get_candidate_state/lottery_config/lottery_info),参与请求由
    // H5 页面自身发出;福袋 JSB 通道仅 get_lottery_left_time/get_result_extra_info/
    // real_time_refresh 三个方法,均与参与无关。唯一可靠路径:找到面板的 WKWebView,
    // 注入 JS 直接点 DOM 里的「参与福袋」按钮。WKWebView 是公开类,完全可行。
    if ([self tapJoinButtonViaJS:keywords]) return YES;
    // ① 无障碍兜底:Lynx 会把面板文本暴露成 accessibilityElements(label+屏幕frame)
    if ([self tapA11yElementMatching:keywords minYRatio:minYRatio]) return YES;
    // ② 面板特征坐标兜底:按钮固定在面板底部(水平居中、距底 ~13%)
    if ([self tapJoinButtonAtPanelBottom]) return YES;
    // ③ 全部未命中且面板展开:dump H5 DOM 文本 + 无障碍树(30s 节流)
    [self dumpPanelDomOnce];
    [self dumpPanelA11yOnce];
    return NO;
}

// 收集 keyWindow 视图树里的全部 WKWebView(福袋面板的 H5 载体)
+ (NSArray<WKWebView *> *)fuPanelWebViews {
    UIWindow *win = [self keyWindow];
    if (!win) return @[];
    NSMutableArray<WKWebView *> *out = [NSMutableArray array];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
    NSInteger guard = 0;
    while (queue.count && guard++ < 4000) {
        UIView *v = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([v isKindOfClass:[WKWebView class]]) [out addObject:(WKWebView *)v];
        [queue addObjectsFromArray:v.subviews];
    }
    return out;
}

// 向面板 WKWebView 执行 JS,completion 在主队列异步回调
+ (void)evalJSInPanelWebViews:(NSString *)js
                   completion:(void (^)(NSString *desc, id result))done {
    NSArray<WKWebView *> *wvs = [self fuPanelWebViews];
    if (!wvs.count) {
        static NSDate *lastEmptyLog = nil;
        NSDate *now = [NSDate date];
        if (!lastEmptyLog || [now timeIntervalSinceDate:lastEmptyLog] > 15.0) {
            lastEmptyLog = now;
            FuLog(@"H5注入:窗口内没有 WKWebView(福袋面板未展开)");
        }
        if (done) done(@"none", nil);
        return;
    }
    for (WKWebView *wv in wvs) {
        [wv evaluateJavaScript:js
             completionHandler:^(id result, NSError *error) {
            NSString *desc = error
                ? [NSString stringWithFormat:@"err:%@", error.localizedDescription]
                : ([result isKindOfClass:[NSString class]] ? result : [result description]);
            if (done) done(desc, result);
        }];
    }
}

// H5 DOM 直点「参与福袋」:精确/包含匹配关键词,取文本最短的命中节点(按钮通常比
// 容器文本短);touchstart/touchend/mouseup/click 全事件派发(H5 可能监听任一)。
// 异步特性决定不做同步记账(返回 NO):真实参与与否由 userHasOrdered 直读确认,
// 异步 completion 打日志「H5注入:已点击参与按钮」。
+ (BOOL)tapJoinButtonViaJS:(NSArray<NSString *> *)keywords {
    if (!keywords.count) return NO;
    static NSDate *lastTry = nil;
    NSDate *now = [NSDate date];
    if (lastTry && [now timeIntervalSinceDate:lastTry] < 2.0) return NO;
    lastTry = now;
    if (![self lotteryPanelShowing]) return NO;
    NSString *kwJoined = [keywords componentsJoinedByString:@"|"];
    NSString *js = [NSString stringWithFormat:
        @"(function(){"
        "var kws='%@'.split('|');"
        "var nodes=document.querySelectorAll('button,a,div,span,p,[role=button]');"
        "var best=null,bt='';"
        "for(var i=0;i<nodes.length;i++){"
        " var e=nodes[i];"
        " var t=(e.innerText||e.textContent||'').replace(/\\s+/g,'');"
        " if(!t||t.length>16)continue;"
        " for(var j=0;j<kws.length;j++){"
        "  if(t===kws[j]||t.indexOf(kws[j])>=0){"
        "   if(!best||t.length<bt.length){best=e;bt=t;}break;"
        "  }"
        " }"
        "}"
        "if(!best)return 'nf';"
        "var r=best.getBoundingClientRect();"
        "var o={clientX:r.left+r.width/2,clientY:r.top+r.height/2,bubbles:true,cancelable:true,view:window};"
        "var evs=['touchstart','touchend','mousedown','mouseup','click'];"
        "for(var k=0;k<evs.length;k++){try{best.dispatchEvent(new Event(evs[k],o));}catch(e){}}"
        "try{best.click();}catch(e){}"
        "return 'clicked:'+bt;"
        "})()", kwJoined];
    [self evalJSInPanelWebViews:js
                     completion:^(NSString *desc, id result) {
        static NSDate *lastClickedLog = nil, *lastMissLog = nil;
        NSDate *n2 = [NSDate date];
        if ([desc hasPrefix:@"clicked"]) {
            if (!lastClickedLog || [n2 timeIntervalSinceDate:lastClickedLog] > 8.0) {
                lastClickedLog = n2;
                FuLog(@"H5注入:已点击参与按钮「%@」(等待 userHasOrdered 确认)", desc);
            }
        } else if (![desc isEqualToString:@"none"]) {
            if (!lastMissLog || [n2 timeIntervalSinceDate:lastMissLog] > 15.0) {
                lastMissLog = n2;
                FuLog(@"H5注入未命中:%@", desc);
            }
        }
    }];
    return NO;
}

// 0.7.27:开奖结果弹窗自动关闭。0.7.26 实测:福袋开奖后 H5 弹出
// 「没抽中福袋 送你一个好运气~ 100+人已参与，查看幸运观众 知道了」,
// 不自动关就挡住整个直播间——后续 H5 注入全是 nf(DOM 里只有弹窗文本),
// 福袋浮球点不到,第二个福袋也抢不了。
// 做法:JS 判定页面同时含弹窗特征词和「知道了」按钮,命中就全事件派发点击。
+ (void)dismissLotteryResultPopupViaJS {
    static NSDate *lastTry = nil;
    NSDate *now = [NSDate date];
    if (lastTry && [now timeIntervalSinceDate:lastTry] < 3.0) return;
    lastTry = now;
    NSString *js = @"(function(){"
        "var b=document.body;"
        "var t=b?(b.innerText||b.textContent||''):'';"
        "if(t.indexOf('知道了')<0)return 'nf';"
        "var popup=(t.indexOf('没抽中')>=0||t.indexOf('恭喜中奖')>=0||"
        " t.indexOf('中奖记录')>=0||t.indexOf('查看幸运观众')>=0||t.indexOf('好运气')>=0);"
        "if(!popup)return 'nf';"
        "var nodes=document.querySelectorAll('button,a,div,span,p,[role=button]');"
        "var best=null,bt='';"
        "for(var i=0;i<nodes.length;i++){"
        " var e=nodes[i];"
        " var s=(e.innerText||e.textContent||'').replace(/\\s+/g,'');"
        " if(!s||s.length>8)continue;"
        " if(s.indexOf('知道了')>=0){if(!best||s.length<bt.length){best=e;bt=s;}}"
        "}"
        "if(!best)return 'nf';"
        "var r=best.getBoundingClientRect();"
        "var o={clientX:r.left+r.width/2,clientY:r.top+r.height/2,bubbles:true,cancelable:true,view:window};"
        "var evs=['touchstart','touchend','mousedown','mouseup','click'];"
        "for(var k=0;k<evs.length;k++){try{best.dispatchEvent(new Event(evs[k],o));}catch(e){}}"
        "try{best.click();}catch(e){}"
        "return 'clicked:'+bt;"
        "})()";
    [self evalJSInPanelWebViews:js
                     completion:^(NSString *desc, id result) {
        if ([desc hasPrefix:@"clicked"]) {
            static NSDate *lastOk = nil;
            NSDate *n2 = [NSDate date];
            if (!lastOk || [n2 timeIntervalSinceDate:lastOk] > 5.0) {
                lastOk = n2;
                FuLogKey(@"已点「知道了」关闭开奖结果弹窗");
            }
        }
        // nf=无弹窗,none=无 WebView:静默,不打日志
    }];
}

// H5 面板 DOM 文本 dump(30s 节流):直接看 H5 页面里有什么文本,
// 对 WebView 面板比 a11y dump 有效得多——参与按钮的真实文案一目了然。
+ (void)dumpPanelDomOnce {    if (![self lotteryPanelShowing]) return;
    static NSDate *lastDump = nil;
    NSDate *now = [NSDate date];
    if (lastDump && [now timeIntervalSinceDate:lastDump] < 30.0) return;
    lastDump = now;
    NSString *js = @"(function(){var b=document.body;"
        "var t=b?(b.innerText||b.textContent||''):'';"
        "return t.replace(/\\s+/g,' ').substring(0,700);})()";
    [self evalJSInPanelWebViews:js
                     completion:^(NSString *desc, id result) {
        if ([result isKindOfClass:[NSString class]] && ((NSString *)result).length > 3) {
            FuLog(@"H5面板DOM文本:\n%@", result);
        } else {
            FuLog(@"H5面板DOM dump失败:%@", desc);
        }
    }];
}

// 收集一个无障碍节点的全部子元素。
// 0.7.21 关键升级:福袋面板是 WebView/H5,WebKit 把 DOM 暴露成嵌套无障碍树——
// 只看 view.accessibilityElements 数组永远拿不到按钮;必须同时走
// UIAccessibilityContainer 非正式协议(accessibilityElementCount/ElementAtIndex:)。
static NSArray *FuA11yChildrenOf(id node) {
    NSMutableArray *out = [NSMutableArray array];
    if (![node respondsToSelector:@selector(accessibilityLabel)]) return out;
    @try {
        if ([node respondsToSelector:@selector(accessibilityElements)]) {
            NSArray *arr = [node accessibilityElements];
            if ([arr isKindOfClass:[NSArray class]]) [out addObjectsFromArray:arr];
        }
        // UIAccessibilityContainer 非正式协议(WebKit H5 元素的核心暴露通道)
        if ([node respondsToSelector:@selector(accessibilityElementCount)] &&
            [node respondsToSelector:@selector(accessibilityElementAtIndex:)]) {
            NSInteger n = [(id)node accessibilityElementCount];
            if (n > 0 && n < 2000) {
                for (NSInteger i = 0; i < n; i++) {
                    id child = [(id)node accessibilityElementAtIndex:i];
                    if (child) [out addObject:child];
                }
            }
        }
    } @catch (NSException *e) { }
    return out;
}

// 无障碍元素查找(带下半屏过滤):命中即按 accessibilityFrame 中心坐标点按。
// 与 tapAccessibilityElementMatching 的区别:多了 minYRatio 过滤,
// 防止顶部悬浮条的「参与人数500+」无障碍元素被当成参与按钮误点。
+ (BOOL)tapA11yElementMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat minY = win.bounds.size.height * minYRatio;
    __block BOOL done = NO;
    // 深度遍历:根为窗口及其全部子节点,再递归 a11y 子树(0.7.21 支持嵌套容器)
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (done) { *stop = YES; return; }
        NSMutableArray *queue = [NSMutableArray arrayWithObject:view];
        NSInteger guard = 0;
        while (queue.count && !done && guard++ < 3000) {
            id node = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
            NSString *label = [node accessibilityLabel] ?: @"";
            if ([self matches:label keywords:keywords]) {
                CGRect frame = CGRectZero;
                @try {
                    if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                        frame = [(id)node accessibilityFrame];
                    }
                } @catch (NSException *e) { }
                if (frame.size.width >= 8 && frame.size.height >= 8 && CGRectGetMidY(frame) >= minY) {
                    static NSDate *lastLog = nil;
                    NSDate *now = [NSDate date];
                    if (!lastLog || [now timeIntervalSinceDate:lastLog] > 5.0) {
                        lastLog = now;
                        FuLog(@"无障碍命中参与按钮「%@」%@(节点 %@)", label,
                              NSStringFromCGRect(frame), NSStringFromClass([node class]));
                    }
                    if ([self tapScreenPoint:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))]) {
                        done = YES;
                        *stop = YES;
                        return;
                    }
                }
            }
            [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        }
    }];
    return done;
}

// 坐标兜底(最后手段):福袋面板特征文本的无障碍元素可见时,
// 「参与福袋」按钮必然在其下方固定位置(半屏弹窗底部:水平居中、距窗口底 ~13%)。
// 特征不存在绝不盲点,防止误点直播间其他区域。
+ (BOOL)tapJoinButtonAtPanelBottom {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat H = win.bounds.size.height;
    __block BOOL featFound = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (featFound) { *stop = YES; return; }
        NSMutableArray *queue = [NSMutableArray arrayWithObject:view];
        NSInteger guard = 0;
        while (queue.count && !featFound && guard++ < 3000) {
            id node = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
            NSString *label = [node accessibilityLabel] ?: @"";
            if ([self matches:label keywords:@[@"参与条件", @"人已参加", @"已参加", @"已达条件", @"参与人数"]]) {
                CGRect frame = CGRectZero;
                @try {
                    if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                        frame = [(id)node accessibilityFrame];
                    }
                } @catch (NSException *e) { }
                if (frame.size.width >= 8 && frame.size.height >= 8 && CGRectGetMidY(frame) >= H * 0.35) {
                    featFound = YES;
                    *stop = YES;
                    return;
                }
            }
            [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        }
    }];
    if (!featFound) return NO;
    CGPoint p = CGPointMake(win.bounds.size.width / 2.0, H * 0.87);
    static NSDate *lastLog = nil;
    NSDate *now = [NSDate date];
    if (!lastLog || [now timeIntervalSinceDate:lastLog] > 5.0) {
        lastLog = now;
        FuLog(@"坐标兜底:福袋面板特征可见,点按底部按钮位置 %@", NSStringFromCGPoint(p));
    }
    return [self tapScreenPoint:p];
}

#pragma mark - 口令

+ (NSString *)extractCode {
    return [self extractCodeQuiet:NO];
}

// 判断一段文本是否像口令:含中文/字母/数字,长度适中,且不是纯界面提示噪音。
static BOOL FuLooksLikeCodeCandidate(NSString *s) {
    if (s.length < 2 || s.length > 20) return NO;
    // 0.7.15:过滤对象替换字符(表情占位符￼)、@提及消息、纯标点
    if ([s rangeOfString:@"￼"].location != NSNotFound) return NO;
    if ([s hasPrefix:@"@"]) return NO;
    // 必须含中文、字母或数字之一(排除纯符号/纯空格)
    BOOL hasUseful = NO;
    for (NSInteger i = 0; i < (NSInteger)s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c > 127) {
            hasUseful = YES;
            break;
        }
    }
    if (!hasUseful) return NO;
    return YES;
}

// 0.7.15:从官方数据模型提取口令(IDA 分析结论)。
// 数据流: IESLiveLotteryFloatingView.store → IESLiveLotteryStore.currentLottery
//        → conditions/conditionsArray/conditionsDetailArray → condition.content
// 福袋参与条件模型 HTSLiveLotteryCondition/LotteryCondition 的 content 字段,
// 在「发口令」类条件(type 标识)里就是官方口令文本。LotteryUserCondition.hasCommand
// 证明抖音内部把口令叫 command。protobuf 模型无 ObjC 方法,只能 KVC + ivar 校验。
+ (NSString *)extractCodeFromLotteryModel {
    static NSDate *lastTry = nil;
    static NSString *cached = nil;
    NSDate *now = [NSDate date];
    if (cached && lastTry && [now timeIntervalSinceDate:lastTry] < 3.0) return cached;
    lastTry = now;

    Class fvCls = objc_getClass("IESLiveLotteryFloatingView");
    if (!fvCls) { cached = nil; return nil; }
    UIWindow *win = [self keyWindow];
    if (!win) { cached = nil; return nil; }

    __block UIView *fv = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if ([view isKindOfClass:fvCls]) { fv = view; *stop = YES; }
    }];
    if (!fv) { cached = nil; return nil; }

    id store = nil, lottery = nil;
    @try {
        if ([fv respondsToSelector:@selector(store)]) store = [fv valueForKey:@"store"];
    } @catch (NSException *e) { store = nil; }
    static BOOL diagDumped = NO;
    if (!store) {
        if (!diagDumped) { diagDumped = YES; FuLog(@"数据模型诊断:未取到 store(浮动视图存在但 store 属性为空)"); }
        cached = nil; return nil;
    }

    @try {
        if ([store respondsToSelector:@selector(currentLottery)]) {
            lottery = [store valueForKey:@"currentLottery"];
        }
    } @catch (NSException *e) { lottery = nil; }
    if (!lottery) {
        if (!diagDumped) { diagDumped = YES; FuLog(@"数据模型诊断:store.currentLottery 为空(无进行中抽奖,或字段名不同)"); }
        cached = nil; return nil;
    }

    // 条件数组字段名探测(0.7.18:不再要求 _conditions ivar 存在——protobuf 模型
    // 字段存在继承的 _storage 里,class_copyIvarList 只能看到 _storage 甚至为空,
    // 所以直接对宽候选键做 valueForKey: 探测,异常即跳过)
    NSArray *conds = nil;
    NSString *hitKey = nil;
    NSArray *condKeys = @[@"conditions", @"conditionsArray", @"conditionsDetailArray",
                          @"lotteryConditions", @"conditionList", @"joinConditions",
                          @"detailArray", @"conditionsList", @"extraConditions"];
    for (NSString *key in condKeys) {
        @try {
            id v = [lottery valueForKey:key];
            if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) { conds = v; hitKey = key; break; }
        } @catch (NSException *e) { }
    }
    if (!conds.count) {
        if (!diagDumped) {
            diagDumped = YES;
            // 一次性 dump:本类+父类链的 ivar 名 + property 名,定位真实条件字段
            NSMutableArray *ivNames = [NSMutableArray array];
            NSMutableArray *propNames = [NSMutableArray array];
            Class c = [lottery class];
            for (int depth = 0; c && depth < 4; depth++) {
                unsigned int cnt = 0;
                Ivar *ivs = class_copyIvarList(c, &cnt);
                for (unsigned int i = 0; i < cnt && i < 60; i++) {
                    [ivNames addObject:[NSString stringWithFormat:@"%s:%s",
                                        depth == 0 ? "self" : class_getName(c), ivar_getName(ivs[i])]];
                }
                if (ivs) free(ivs);
                unsigned int pcnt = 0;
                objc_property_t *props = class_copyPropertyList(c, &pcnt);
                for (unsigned int i = 0; i < pcnt && i < 60; i++) {
                    [propNames addObject:[NSString stringWithFormat:@"%s", property_getName(props[i])]];
                }
                if (props) free(props);
                c = class_getSuperclass(c);
            }
            FuLog(@"数据模型诊断:currentLottery(%@)候选键均无数组;ivars: %@;props: %@",
                  NSStringFromClass([lottery class]), ivNames, propNames);
        }
        cached = nil; return nil;
    }
    if (hitKey && !diagDumped) {
        diagDumped = YES;
        FuLog(@"数据模型诊断:命中条件字段「%@」(%lu 项)", hitKey, (unsigned long)conds.count);
    }

    // 逐条件读 content;type 一并打日志(首次)便于确认「发口令」条件的 type 值
    // 0.7.18:去掉 _content/_type ivar 前置条件(protobuf 模型 ivar 在 _storage 里看不到),
    // 直接 KVC 探测,异常即视为无该字段
    static BOOL dumpedConds = NO;
    NSMutableArray *candidates = [NSMutableArray array];
    for (id cond in conds) {
        if (![cond isKindOfClass:[NSObject class]]) continue;
        NSString *content = nil;
        NSNumber *type = nil;
        NSString *desc = nil;
        NSNumber *needDiamond = nil, *fansLevel = nil;
        @try { content = [cond valueForKey:@"content"]; } @catch (NSException *e) { }
        @try { type = [cond valueForKey:@"type"]; } @catch (NSException *e) { }
        // 0.7.25:Condition 模型(逆向确认 LotteryInfoRedisCache_Condition)还有
        // description_p(官方人话描述)/needDiamondCount/fansClubLevel 字段,
        // 运行时直接读官方描述,不用猜 type 数字语义。
        @try { desc = [cond valueForKey:@"description_p"]; } @catch (NSException *e) { }
        @try { needDiamond = [cond valueForKey:@"needDiamondCount"]; } @catch (NSException *e) { }
        @try { fansLevel = [cond valueForKey:@"fansClubLevel"]; } @catch (NSException *e) { }
        if (!dumpedConds) {
            FuLog(@"福袋条件: type=%@ content=%@ desc=%@ 需钻=%@ 团等级=%@",
                  type, content, desc, needDiamond, fansLevel);
        }
        if ([content isKindOfClass:[NSString class]]) {
            content = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (FuLooksLikeCodeCandidate(content) && content.length >= 2 && content.length <= 20) {
                [candidates addObject:content];
            }
        }
    }
    dumpedConds = YES;
    if (!candidates.count) { cached = nil; return nil; }

    cached = candidates.firstObject;
    // 0.7.20:只在口令内容变化时打日志(此前每 3s 缓存过期就重打,同一口令刷屏)
    static NSString *lastLoggedCode = nil;
    if (![cached isEqualToString:lastLoggedCode]) {
        lastLoggedCode = cached;
        FuLog(@"数据模型口令:「%@」(共 %lu 个条件)", cached, (unsigned long)candidates.count);
    }
    return cached;
}

#pragma mark - 多条件福袋(0.7.25)

// 当前福袋的参与条件数组(Fragment→store→currentLottery→conditionsArray,兼容多候选键)
+ (NSArray *)currentLotteryConditions {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    id lottery = nil;
    @try { lottery = [fragment valueForKeyPath:@"store.currentLottery"]; } @catch (NSException *e) { }
    if (!lottery) return nil;
    for (NSString *key in @[@"conditionsArray", @"conditions", @"conditionsDetailArray",
                            @"lotteryConditions", @"conditionList", @"joinConditions"]) {
        @try {
            id v = [lottery valueForKey:key];
            if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) return v;
        } @catch (NSException *e) { }
    }
    return nil;
}

// 单条件的官方描述串(desc 优先,content 兜底;Condition 模型逆向确认有 description_p)
static NSString *FuCondText(id cond) {
    NSString *desc = nil, *content = nil;
    @try { desc = [cond valueForKey:@"description_p"]; } @catch (NSException *e) { }
    @try { content = [cond valueForKey:@"content"]; } @catch (NSException *e) { }
    NSString *t = [desc isKindOfClass:[NSString class]] && desc.length ? desc : content;
    return [t isKindOfClass:[NSString class]] ? t : @"";
}

+ (NSString *)lotteryUnhandledConditionText {
    NSArray *conds = [self currentLotteryConditions];
    if (!conds.count) return nil;
    NSMutableArray *unhandled = [NSMutableArray array];
    for (id cond in conds) {
        if (![cond isKindOfClass:[NSObject class]]) continue;
        NSString *text = FuCondText(cond);
        NSNumber *type = nil, *fans = nil;
        @try { type = [cond valueForKey:@"type"]; } @catch (NSException *e) { }
        @try { fans = [cond valueForKey:@"fansClubLevel"]; } @catch (NSException *e) { }
        if (FuLooksLikeCodeCandidate(text)) continue;               // 口令评论:已自动完成
        if ([text containsString:@"关注"]) continue;                 // 关注:autoFollow 自动点
        if ([text containsString:@"粉丝团"] || fans.intValue > 0) {
            [unhandled addObject:[NSString stringWithFormat:@"加入粉丝团%@(需人工/可能扣钻)",
                                  fans.intValue > 0 ? [NSString stringWithFormat:@" 等级%ld", (long)fans.intValue] : @""]];
            continue;
        }
        if ([text containsString:@"分享"]) {
            [unhandled addObject:@"分享直播间(需人工分享)"];
            continue;
        }
        [unhandled addObject:[NSString stringWithFormat:@"未知条件 type=%@ desc=%@",
                              type, text.length ? text : @"?"]];
    }
    return unhandled.count ? [unhandled componentsJoinedByString:@";"] : nil;
}

+ (BOOL)lotteryHasFollowCondition {
    NSArray *conds = [self currentLotteryConditions];
    if (!conds.count) return NO;
    for (id cond in conds) {
        if (![cond isKindOfClass:[NSObject class]]) continue;
        NSString *text = FuCondText(cond);
        if (FuLooksLikeCodeCandidate(text)) continue;
        if ([text containsString:@"关注"]) return YES;
    }
    return NO;
}

// 精准点直播间主播区的「关注」按钮:精确文本匹配(排除「已关注」/评论文本/
// 勋章文案),位置限定顶部主播区(y<40%屏高)。UI 树找不到再走无障碍精确匹配。
+ (BOOL)tapFollowButtonForLottery {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat H = win.bounds.size.height;
    __block BOOL done = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (done) { *stop = YES; return; }
        if (FuIsOwnChrome(view)) return;
        NSString *text = nil;
        if ([view isKindOfClass:[UILabel class]]) text = [(UILabel *)view text];
        else if ([view isKindOfClass:[UIButton class]]) text = [(UIButton *)view currentTitle];
        if (![text isEqualToString:@"关注"]) return;   // 精确匹配,已关注/点点关注等一律排除
        CGRect f = [view convertRect:view.bounds toView:nil];
        if (f.size.width < 10 || f.size.height < 8) return;
        if (CGRectGetMidY(f) > H * 0.4) return;
        if ([self tap:view]) { done = YES; *stop = YES; }
    }];
    if (done) return YES;
    // 无障碍兜底:精确 label 匹配 + 位置过滤
    UIWindow *w2 = [self keyWindow];
    if (!w2) return NO;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:w2];
    NSInteger seen = 0;
    while (queue.count && seen++ < 3000 && !done) {
        id node = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
        [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        NSString *label = [node accessibilityLabel] ?: @"";
        if (![label isEqualToString:@"关注"]) continue;
        if (![node respondsToSelector:@selector(accessibilityFrame)]) continue;
        CGRect f = [(id)node accessibilityFrame];
        if (f.size.width < 10 || f.size.height < 8) continue;
        if (CGRectGetMidY(f) > H * 0.4) continue;
        if ([node respondsToSelector:@selector(accessibilityActivate)]) {
            @try {
                [(id)node accessibilityActivate];
                done = YES;
                FuLog(@"无障碍命中关注按钮「%@」%@", label, NSStringFromCGRect(f));
            } @catch (NSException *e) { }
        }
    }
    return done;
}

+ (NSString *)extractCodeQuiet:(BOOL)quiet {
    // 0.7.15:优先从官方数据模型取口令(最可靠,不依赖 UI 文本)。
    NSString *modelCode = [self extractCodeFromLotteryModel];
    if (modelCode.length) return modelCode;

    // 原生文本 + Lynx/H5 无障碍文本都要抓(福袋口令多在 H5 面板里)
    // 0.7.12:采集上限 220→400,口令文案常埋在弹幕后面,之前被截断。
    NSString *native = [self joinedTextsLimit:400] ?: @"";
    NSString *a11y = [self accessibilityTextsJoinedLimit:400] ?: @"";
    NSString *texts = native.length ? native : a11y;
    if (a11y.length && ![texts isEqualToString:a11y]) {
        texts = [texts stringByAppendingFormat:@" | %@", a11y];
    }
    if (!texts.length) {
        if (!quiet) FuLog(@"口令提取:无可见文本");
        return nil;
    }

    // 抖音口令文案有多种写法,按优先级依次尝试。
    // 0.7.12:每条 pattern 用「逐个候选令牌」扫描,而不是只取第一个匹配,
    // 因为第一个命中常常是噪音词(如「发送即可参与」里的「即可」)。
    NSArray<NSString *> *patterns = @[
        @"口令[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|【】\\[\\]「」]{2,16})", // 口令: 8888 / 口令 8888
        @"评论口令[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|【】\\[\\]「」]{2,16})",
        @"发送[【\\[「]?([^\\s，,。；;|】\\]」]{2,16})",          // 发送【8888】
        @"评论[^\\s]{0,4}[:：]?[^\\S\\n]*([^\\s，,。；;|]{2,16})", // 评论 8888 参与
        @"输入[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|]{2,16})",  // 输入口令 8888
        @"弹幕[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|]{2,16})",  // 弹幕 8888
        @"([A-Za-z0-9]{4,12})[^\\S\\n]*(?:参与|抽奖|口令|福袋)",   // 8888参与抽奖(码在前)
    ];
    NSArray *noise = @[@"参与", @"领取", @"开奖", @"点击", @"发送", @"评论", @"复制", @"输入",
                       @"福袋", @"即可", @"抽奖", @"口令", @"按钮", @"弹幕", @"关注", @"直播",
                       @"开始", @"结束", @"恭喜", @"输入", @"本场", @"房间", @"点赞"];

    for (NSString *pattern in patterns) {
        NSError *err = nil;
        NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                              options:0 error:&err];
        if (err || !regex) continue;
        NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:texts options:0
                                                          range:NSMakeRange(0, texts.length)];
        for (NSTextCheckingResult *match in matches) {
            if (match.numberOfRanges < 2) continue;
            NSString *code = [texts substringWithRange:[match rangeAtIndex:1]];
            code = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!FuLooksLikeCodeCandidate(code)) continue;
            BOOL bad = NO;
            for (NSString *b in noise) {
                if ([code isEqualToString:b] || [code hasPrefix:b]) { bad = YES; break; }
            }
            if (bad) continue;
            for (NSString *suffix in @[@"参与", @"领取", @"即可", @"抽奖", @"评论", @"口令"]) {
                if ([code hasSuffix:suffix] && code.length > suffix.length) {
                    code = [code substringToIndex:code.length - suffix.length];
                }
            }
            if (code.length >= 2) {
                FuLog(@"口令提取:「%@」← 模式 %@", code, pattern);
                return code;
            }
        }
    }
    // 0.7.17:弹幕推断独立开关(默认关)。关:只认官方数据模型/面板正则口令,
    // 不再从公屏聊天猜短语——热评刷屏(如主播口头禅)会被误当口令发出。
    if (fuDanmakuInferAllowed) {
        NSString *inferred = [self inferCodeFromDanmaku];
        if (inferred.length) return inferred;
    }

    // 0.7.25:不再 dump 未匹配文本(面板文本快照已移除——数据模型提取稳定后,
    // 该诊断既无用又会把 1124 字评论区内容刷进日志)
    return nil;
}

// 0.7.14:评论福袋的口令往往不是「口令:8888」这种格式,而是主播在公屏喊的一句话
// (如「交朋友，互互互」),观众刷屏参与。抖音会把相同评论聚合显示成
// 「XXX等N人在说 交朋友，互互互」,这是系统检测到的重复评论,是最强口令信号。
// 这里统计两类来源的出现次数,取频次最高且通过噪音校验的短语。
+ (NSString *)inferCodeFromDanmaku {
    NSString *texts = [self joinedTextsLimit:400] ?: @"";
    if (!texts.length) return nil;

    NSMutableDictionary<NSString *, NSNumber *> *aggFreq = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *chatFreq = [NSMutableDictionary dictionary];

    // 来源1:「等N人在说 XXX」聚合提示 —— 权重 3(系统已确认是重复评论)
    NSArray *aggPatterns = @[
        @"等\\d+人在说\\s*([^|]{2,20})",   // 天马星河等10人在说 交朋友，互互互
        @"等\\d+人[^|]{0,6}说\\s*([^|]{2,20})",
    ];
    for (NSString *pat in aggPatterns) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
        for (NSTextCheckingResult *m in [re matchesInString:texts options:0 range:NSMakeRange(0, texts.length)]) {
            if (m.numberOfRanges < 2) continue;
            NSString *phrase = [[texts substringWithRange:[m rangeAtIndex:1]]
                                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            // 截掉尾部的「 荣誉等级N级勋章」「 来了」等 UI 附加文本
            NSRange r = [phrase rangeOfString:@" 荣誉等级"];
            if (r.location != NSNotFound) phrase = [phrase substringToIndex:r.location];
            NSRange r2 = [phrase rangeOfString:@"荣誉等级"];
            if (r2.location != NSNotFound) phrase = [phrase substringToIndex:r2.location];
            phrase = [phrase stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (phrase.length >= 2 && phrase.length <= 16) {
                NSInteger old = aggFreq[phrase] ? [aggFreq[phrase] integerValue] : 0;
                aggFreq[phrase] = @(old + 3);
            }
        }
    }

    // 来源2:「用户名：评论」单条弹幕 —— 权重 1
    NSRegularExpression *re2 = [NSRegularExpression regularExpressionWithPattern:
                                @"[^|：:]{1,16}[：:]\\s*([^|]{2,20})" options:0 error:nil];
    for (NSTextCheckingResult *m in [re2 matchesInString:texts options:0 range:NSMakeRange(0, texts.length)]) {
        if (m.numberOfRanges < 2) continue;
        NSString *phrase = [[texts substringWithRange:[m rangeAtIndex:1]]
                            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange r = [phrase rangeOfString:@" 荣誉等级"];
        if (r.location != NSNotFound) phrase = [phrase substringToIndex:r.location];
        NSRange r2 = [phrase rangeOfString:@"荣誉等级"];
        if (r2.location != NSNotFound) phrase = [phrase substringToIndex:r2.location];
        phrase = [phrase stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (phrase.length >= 2 && phrase.length <= 16) {
            NSInteger old = chatFreq[phrase] ? [chatFreq[phrase] integerValue] : 0;
            chatFreq[phrase] = @(old + 1);
        }
    }

    // 噪音:系统提示、礼物动作、通用寒暄,不能当口令
    NSArray *noise = @[@"来了", @"送人气票", @"送出", @"加入了直播间", @"分享了直播", @"点赞了",
                       @"本场点赞", @"关注", @"说点什么", @"荣誉等级", @"互互互互互", @"交朋友交朋友",
                       @"加粉丝团", @"关注主播", @"感谢", @"收到", @"好的", @"哈哈哈",
                       @"欢迎", @"早哇", @"早上好", @"下午好", @"晚上好", @"晚安", @"贴贴",
                       @"好看", @"漂亮", @"姐姐", @"美女", @"帅哥", @"点关注", @"不迷路",
                       @"一炮打响", @"热闹", @"捧场", @"支持", @"666", @"加油", @"点赞"];

    // 0.7.15:只有「等N人在说」聚合信号(aggFreq)才可信——普通聊天偶尔重复很常见,
    // 0.7.14 只靠普通弹幕重复就放行,抓到的全是「@xxx 欢迎呀」「哈哈」这类垃圾。
    // 聚合提示权重3/次,要求至少一次聚合(>=3);普通弹幕频次只作同分时的次序参考。
    NSString *best = nil;
    NSInteger bestScore = 0;
    for (NSString *phrase in aggFreq) {
        NSInteger score = [aggFreq[phrase] integerValue];
        if (score < 3) continue;                       // 至少出现一次聚合提示
        BOOL bad = NO;
        for (NSString *n in noise) {
            if ([phrase rangeOfString:n].location != NSNotFound) { bad = YES; break; }
        }
        if (bad) continue;
        if (!FuLooksLikeCodeCandidate(phrase)) continue;
        NSInteger chat = chatFreq[phrase] ? [chatFreq[phrase] integerValue] : 0;
        NSInteger total = score + chat;
        if (total > bestScore) { bestScore = total; best = phrase; }
    }
    if (best.length) {
        FuLog(@"弹幕口令推断:「%@」(权重 %ld)", best, (long)bestScore);
        return best;
    }
    // 0.7.18:无候选不再静默——节流打一条原因,方便用户理解为什么公屏刷屏却没有口令
    static NSTimeInterval lastNoCandLog = 0;
    NSTimeInterval now2 = [[NSDate date] timeIntervalSince1970];
    if (now2 - lastNoCandLog > 30.0) {
        lastNoCandLog = now2;
        FuLog(@"弹幕推断:无候选(本房间无「等N人在说」聚合信号,普通弹幕重复不单独放行)");
    }
    return nil;
}

#pragma mark - 评论注入

+ (NSArray<UIView *> *)editableViews {
    UIWindow *win = [self keyWindow];
    NSMutableArray<UIView *> *result = [NSMutableArray array];
    if (!win) return result;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if ([view isKindOfClass:[UITextField class]]) {
            UITextField *f = (UITextField *)view;
            if (f.isUserInteractionEnabled && !f.secureTextEntry) [result addObject:f];
        } else if ([view isKindOfClass:[UITextView class]]) {
            UITextView *t = (UITextView *)view;
            if (t.isEditable && t.isUserInteractionEnabled) [result addObject:t];
        }
    }];
    return result;
}

#pragma mark - 评论注入(0.7.19 全异步:主线程零 runMode 忙等)

// 0.7.18 实测惨案:同步版在主线程 [[NSRunLoop mainRunLoop] runMode:beforeDate:]
// 忙等(等输入框 8×0.15s + 发送验证 0.8s + 收起复查 0.6s×2,单次最长 ~3.2s)。
// 引擎 tick 是挂在 Default mode 的 1s NSTimer,runMode 等待期间被重入 → tick 又发
// 评论 → 再次 runMode 忙等 → 无限递归,主线程永久卡死(用户看到的是:滑动/点击/
// 悬浮球全部无响应,只有直播画面还在动——渲染线程不归主线程管)。
// 0.7.19 铁律:评论链路任何等待一律 dispatch_after 轮询,主线程绝不忙等;
// 另加 busy 重入守卫双保险。

static BOOL sCommentBusy = NO;

+ (void)injectComment:(NSString *)text completion:(void (^)(BOOL ok))completion {
    if (!text.length) { if (completion) completion(NO); return; }
    if (sCommentBusy) {
        FuLog(@"评论注入进行中,本次调用跳过(防重入守卫)");
        if (completion) completion(NO);
        return;
    }
    sCommentBusy = YES;

    if ([self editableViews].count) {
        [self writeAndSendComment:text
                       completion:^(BOOL ok) {
                           sCommentBusy = NO;
                           if (completion) completion(ok);
                       }];
        return;
    }

    // 输入框未展开:点「说点什么」入口,输入面板弹出后 UITextView 才出现。
    UIView *entry = nil;
    for (UIView *v in [self viewsMatching:@[@"说点什么", @"说点什么...", @"聊两句", @"发弹幕"] limit:6]) {
        if ([self tap:v]) { entry = v; break; }
    }
    BOOL tappedA11y = NO;
    if (!entry) {
        tappedA11y = [self tapAccessibilityElementMatching:@[@"说点什么", @"聊两句"]];
    }
    if (!entry && !tappedA11y) {
        FuLog(@"评论注入失败:没有可编辑输入框,且未找到「说点什么」入口");
        [self dumpInputDiagnosticsOnce];
        sCommentBusy = NO;
        if (completion) completion(NO);
        return;
    }
    FuLog(@"已点评论入口展开输入框,异步等待输入面板…");
    // 异步轮询(0.15s×8)等输入框出现,每拍之间主线程照常处理事件/tick
    [self pollEditableRemain:8
                        then:^{
                            if (![self editableViews].count) {
                                FuLog(@"评论注入失败:点了入口但输入框仍未出现");
                                [self dumpInputDiagnosticsOnce];
                                sCommentBusy = NO;
                                if (completion) completion(NO);
                                return;
                            }
                            [self writeAndSendComment:text
                                           completion:^(BOOL ok) {
                                               sCommentBusy = NO;
                                               if (completion) completion(ok);
                                           }];
                        }];
}

// dispatch_after 轮询:输入框出现或拍数用尽时回调(主线程零忙等)
+ (void)pollEditableRemain:(NSInteger)remain then:(void (^)(void))then {
    if (!then) return;
    if ([self editableViews].count || remain <= 0) { then(); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self pollEditableRemain:remain - 1 then:then];
    });
}

// 输入框已出现:写文本 + 点发送(同步无等待),发送结果异步验证
+ (void)writeAndSendComment:(NSString *)text completion:(void (^)(BOOL ok))completion {
    NSArray *editables = [self editableViews];
    NSArray *preferredKeys = @[@"说点什么", @"评论", @"聊", @"发弹幕"];
    UIView *target = nil;
    for (UIView *view in editables) {
        NSString *hint = nil;
        if ([view isKindOfClass:[UITextField class]]) hint = ((UITextField *)view).placeholder;
        if (!hint.length) hint = view.accessibilityLabel;
        if ([self matches:hint keywords:preferredKeys]) { target = view; break; }
    }
    if (!target) target = editables.firstObject;

    // 0.7.16:写入文本后用合成触摸真实点「发送」按钮(真实事件链)
    if ([target isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)target;
        field.text = text;
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
    } else {
        UITextView *textView = (UITextView *)target;
        textView.text = text;
        // textViewDidChange: 是可选协议方法,delegate 没实现时直接发消息会 unrecognized selector
        if ([textView.delegate respondsToSelector:@selector(textViewDidChange:)]) {
            [textView.delegate textViewDidChange:textView];
        }
    }
    // 验证写入(自定义输入框可能吞掉 text setter)
    NSString *written = nil;
    if ([target isKindOfClass:[UITextField class]]) written = ((UITextField *)target).text;
    else written = ((UITextView *)target).text;
    if (![written isEqualToString:text]) {
        FuLog(@"评论注入失败:文本未真正写入输入框");
        if (completion) completion(NO);
        return;
    }

    BOOL tapped = NO;
    UIButton *send = [self findSendControl];
    if (send) tapped = [self tap:send];
    if (!tapped) {
        for (UIView *view in [self viewsMatching:@[@"发送"] limit:4]) {
            if ([self tap:view]) { tapped = YES; break; }
        }
    }
    if (!tapped && [target isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)target;
        UIResponder *delegate = (UIResponder *)field.delegate;
        if ([delegate respondsToSelector:@selector(textFieldShouldReturn:)]) {
            [(id<UITextFieldDelegate>)field.delegate textFieldShouldReturn:field];
            tapped = YES;
        }
    }
    if (!tapped) {
        FuLog(@"评论注入失败:文本已填但未找到发送按钮");
        [self dismissCommentComposerRemain:2 done:nil];
        if (completion) completion(NO);
        return;
    }

    // 0.7.19:发送验证异步化——0.8s 后查输入框是否清空(发送成功会被清空),
    // 等待期间主线程照常跑,tick/触摸/渲染互不阻塞。
    __weak UIView *wTarget = target;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *t = wTarget;
        NSString *after = nil;
        if (t) {
            if ([t isKindOfClass:[UITextField class]]) after = ((UITextField *)t).text;
            else if ([t isKindOfClass:[UITextView class]]) after = ((UITextView *)t).text;
        }
        BOOL ok = (after.length == 0);
        if (ok) {
            FuLog(@"评论已真实发送(输入框已清空)");
        } else {
            FuLog(@"评论发送存疑:输入框文本未清空,可能未真正发出");
        }
        [self dismissCommentComposerRemain:2 done:nil];
        if (completion) completion(ok);
    });
}

// 0.7.19 异步收起评论输入面板:点一次「取消」,0.6s 后复查,仍展开且还有轮次就再点。
// 每轮之间主线程空闲。关键词去掉「关闭」(此前易误伤弹幕开关等同类文案)。
+ (void)dismissCommentComposerRemain:(NSInteger)remain done:(void (^)(void))done {
    if (![self editableViews].count) { if (done) done(); return; }
    BOOL closed = NO;
    for (UIView *v in [self viewsMatching:@[@"取消", @"收起"] limit:6]) {
        if ([self tap:v]) { closed = YES; break; }
    }
    if (!closed) closed = [self tapAccessibilityElementMatching:@[@"取消", @"收起"]];
    if (!closed) {
        FuLog(@"提示:未找到收起按钮,评论输入面板请手动点「取消」关闭");
        if (done) done();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([self editableViews].count && remain > 1) {
            [self dismissCommentComposerRemain:remain - 1 done:done];
        } else {
            if ([self editableViews].count) {
                FuLog(@"提示:评论输入面板未能自动收起,请手动点「取消」关闭");
            }
            if (done) done();
        }
    });
}

// 0.7.15:输入框定位失败时,节流 dump 视图树里疑似输入控件的类名,
// 用于确认抖音评论框的真实类型(自定义控件时据此扩展 editableViews)。
+ (void)dumpInputDiagnosticsOnce {
    static NSDate *lastDump = nil;
    NSDate *now = [NSDate date];
    if (lastDump && [now timeIntervalSinceDate:lastDump] < 10.0) return;
    lastDump = now;
    UIWindow *win = [self keyWindow];
    if (!win) return;
    NSMutableSet *names = [NSMutableSet set];
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls rangeOfString:@"ext" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"ield"].location != NSNotFound ||
            [cls rangeOfString:@"nput"].location != NSNotFound ||
            [cls rangeOfString:@"omment"].location != NSNotFound ||
            [cls rangeOfString:@"ompose"].location != NSNotFound) {
            [names addObject:cls];
        }
    }];
    if (names.count) {
        FuLog(@"输入框诊断:疑似控件类 %@", [names allObjects]);
    } else {
        FuLog(@"输入框诊断:视图树中无 text/field/input/compose 类控件");
    }
}

+ (UIButton *)findSendControl {
    UIWindow *win = [self keyWindow];
    if (!win) return nil;
    __block UIButton *hit = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (![view isKindOfClass:[UIButton class]]) return;
        UIButton *btn = (UIButton *)view;
        NSString *title = [btn titleForState:UIControlStateNormal] ?: btn.currentTitle;
        NSString *label = btn.accessibilityLabel;
        if ([self matches:title keywords:@[@"发送", @"Send"]] || [self matches:label keywords:@[@"发送", @"Send"]]) {
            if (btn.isUserInteractionEnabled && !btn.hidden) {
                hit = btn;
                *stop = YES;
            }
        }
    }];
    return hit;
}

#pragma mark - 福袋原生通道(0.7.21)

// 方法⑤数据源:Tweak.x hook IESLiveLotteryFragment 时登记实例。
// Fragment 是直播间福袋业务组件,持有 store(currentLottery 口令/参与状态)与
// lotteryItemClick(官方"点福袋"入口)。进新房间会触发新的 componentMount,自然更新。
static NSMutableArray *sLotteryFragments = nil;

+ (void)noteLotteryFragment:(id)fragment {
    if (!fragment) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sLotteryFragments = [NSMutableArray array]; });
    @try {
        if (![fragment isKindOfClass:objc_getClass("IESLiveLotteryFragment")]) return;
        if (![sLotteryFragments containsObject:fragment]) {
            [sLotteryFragments insertObject:fragment atIndex:0];   // 最新的排最前
            if (sLotteryFragments.count > 4) [sLotteryFragments removeLastObject];
            FuLog(@"已登记福袋Fragment实例(共 %lu 个)", (unsigned long)sLotteryFragments.count);
        }
    } @catch (NSException *e) { }
}

+ (id)currentLotteryFragment {
    // 取第一个还持有 store 的实例
    for (id f in sLotteryFragments) {
        @try {
            if ([f respondsToSelector:@selector(store)] && [f valueForKey:@"store"]) return f;
        } @catch (NSException *e) { }
    }
    return nil;
}

// 方法④:悬浮球按钮本体。比合成触摸点整个 FloatingView 更精准
// (FloatingView 自身点按坐标在图标区,lotteryButton 才是可点热区)
+ (UIView *)lotteryFloatingButton {
    Class fvCls = objc_getClass("IESLiveLotteryFloatingView");
    if (!fvCls) return nil;
    UIWindow *win = [self keyWindow];
    if (!win) return nil;
    __block UIView *button = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (![view isKindOfClass:fvCls]) return;
        @try {
            id btn = [view valueForKey:@"lotteryButton"];
            if ([btn isKindOfClass:[UIView class]] && ![(UIView *)btn isHidden]) {
                button = (UIView *)btn;
                *stop = YES;
            }
        } @catch (NSException *e) { }
    }];
    return button;
}

// 面板显示状态直读:Fragment.lotteryPannelViewShowing(YES=福袋面板已展开)
+ (BOOL)lotteryPanelShowing {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    @try {
        // 0.7.23 关键修正:0.7.22 日志显示 lotteryPannelViewShowing 在面板打开时
        // 不置位(直调 3 次后「跳过直调」日志一次没出现)。真正持有面板控制器的是
        // Fragment 的 hybridLotteryPanel 属性(IESHYControllerProtocol,H5 面板)。
        // 非 nil 还要验证其 view 挂在 window 上,防关闭后引用残留导致误判。
        id hybrid = nil;
        @try { hybrid = [fragment valueForKey:@"hybridLotteryPanel"]; } @catch (NSException *e) { }
        if (hybrid) {
            UIView *hv = nil;
            @try {
                if ([hybrid respondsToSelector:@selector(view)]) {
                    hv = [hybrid performSelector:@selector(view)];
                }
            } @catch (NSException *e) { }
            if (!hv || hv.window) return YES;   // 拿不到 view 就保守认为展开
        }
        NSString *flags[2] = { @"lotteryPannelViewShowing", @"lotteryActivityIsShowing" };
        for (NSUInteger i = 0; i < 2; i++) {
            id v = nil;
            @try { v = [fragment valueForKey:flags[i]]; } @catch (NSException *e) { }
            if ([v isKindOfClass:[NSNumber class]] && [v boolValue]) return YES;
        }
    } @catch (NSException *e) { }
    return NO;
}

// 方法⑤:直调 Fragment.lotteryItemClick——官方"点福袋"完整入口
// (逆向:lotteryItemClick → lotteryItemDidClick → p_checkAuthorization... → 打开面板),
// 比合成触摸猜坐标可靠得多,也不受 Lynx 渲染时序影响。
// 0.7.22 关键修正:lotteryItemClick 是【开/关切换】——面板已开时再调会把面板关掉
// (0.7.21 实测:3 次直调 = 开→关→开,面板永远关着,参与按钮永远碰不上)。
// 直调前必须先读 lotteryPannelViewShowing,已开就跳过。
+ (BOOL)invokeFragmentLotteryItemClick {
    if ([self lotteryPanelShowing]) {
        static NSDate *lastSkipLog = nil;
        NSDate *now = [NSDate date];
        if (!lastSkipLog || [now timeIntervalSinceDate:lastSkipLog] > 5.0) {
            lastSkipLog = now;
            FuLog(@"福袋面板已展开,跳过 lotteryItemClick 直调(防开关切换)");
        }
        return NO;
    }
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    SEL sel = NSSelectorFromString(@"lotteryItemClick");
    if (![fragment respondsToSelector:sel]) return NO;
    @try {
        ((void (*)(id, SEL))objc_msgSend)(fragment, sel);
        FuLog(@"已直调 Fragment.lotteryItemClick 打开福袋面板");
        return YES;
    } @catch (NSException *e) {
        FuLog(@"lotteryItemClick 直调失败:%@", e.name);
        return NO;
    }
}

// 面板展开时的无障碍树 dump(节流 30s):
// 0.7.21 实测 a11y 深度遍历从未命中「参与福袋」——H5 元素的真实 label/载体形态未知。
// dump 前 60 个节点(label+类名),直接看清 WebView 把参与按钮暴露成了什么。
+ (void)dumpPanelA11yOnce {
    if (![self lotteryPanelShowing]) return;
    static NSDate *lastDump = nil;
    NSDate *now = [NSDate date];
    if (lastDump && [now timeIntervalSinceDate:lastDump] < 30.0) return;
    lastDump = now;
    UIWindow *win = [self keyWindow];
    if (!win) return;
    NSMutableString *out = [NSMutableString string];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
    NSInteger seen = 0;
    NSInteger labeled = 0;
    while (queue.count && seen < 3000 && labeled < 60) {
        id node = queue.firstObject;
        [queue removeObjectAtIndex:0];
        seen += 1;
        if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
        [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        NSString *label = [node accessibilityLabel];
        if (!label.length) continue;
        labeled += 1;
        CGRect frame = CGRectZero;
        @try {
            if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                frame = [(id)node accessibilityFrame];
            }
        } @catch (NSException *e) { }
        [out appendFormat:@"「%@」%@ %@\n", label,
              NSStringFromClass([node class]), NSStringFromCGRect(frame)];
    }
    if (labeled) {
        FuLog(@"面板无障碍树dump(%ld个带标签节点):\n%@", (long)labeled, out);
    } else {
        FuLog(@"面板无障碍树dump:遍历 %ld 节点无一有 label(H5 自绘/未暴露)", (long)seen);
    }
}

// 参与状态直读:store.currentLottery.userHasOrdered(YES=已参与过本福袋)
+ (NSNumber *)lotteryUserHasOrdered {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        id ordered = [lottery valueForKey:@"userHasOrdered"];
        if ([ordered isKindOfClass:[NSNumber class]]) return ordered;
    } @catch (NSException *e) { }
    return nil;
}

+ (NSNumber *)lotteryCandidateState {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        id st = [lottery valueForKey:@"candidateState"];
        if ([st isKindOfClass:[NSNumber class]]) return st;
    } @catch (NSException *e) { }
    return nil;
}

// 0.7.26:当前福袋距开奖剩余秒数。逆向 LotteryInfo 有 remainTime 字段
// (protobuf Int64 秒),福袋一出现就能读到,不再需要等 JSB 或解析面板倒计时文本。
+ (NSNumber *)lotteryRemainSeconds {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        id remain = [lottery valueForKey:@"remainTime"];
        if ([remain isKindOfClass:[NSNumber class]] && [remain longLongValue] > 0) {
            long long v = [remain longLongValue];
            // 单位防御:福袋最长约 10 分钟,超过 24h 必然不是秒(按毫秒折算)
            if (v > 86400) v /= 1000;
            return @(v);
        }
        // 兜底:drawTime(Unix 秒时间戳)- 当前时间
        id draw = [lottery valueForKey:@"drawTime"];
        if ([draw isKindOfClass:[NSNumber class]] && [draw longLongValue] > 0) {
            long long diff = [draw longLongValue] - (long long)[NSDate date].timeIntervalSince1970;
            if (diff > 0) return @(diff);
        }
    } @catch (NSException *e) { }
    return nil;
}

// 0.7.26:开奖判定。只认 realDrawTime(NSDate 或 Unix 时间戳)——
// 0.7.27 修正:去掉 status>=2 判定,实测出现 candidateState=2(语义未知),
// status 字段语义未确认,避免把"进行中"误判成"已开奖"而误报未中奖。
+ (BOOL)lotteryHasDrawn {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return NO;
        id drawn = [lottery valueForKey:@"realDrawTime"];
        if ([drawn isKindOfClass:[NSDate class]]) return YES;
        if ([drawn isKindOfClass:[NSNumber class]] && [drawn longLongValue] > 0) return YES;
    } @catch (NSException *e) { }
    return NO;
}

// 0.7.26:开奖摘要。luckyUsersArray 是中奖名单,数量可直读;
// 名单元素是否有可与自己比对的 userId 字段待实测确认(先只报数量)。
+ (NSString *)lotteryDrawSummary {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        NSArray *lucky = [lottery valueForKey:@"luckyUsersArray"];
        id realCnt = [lottery valueForKey:@"realLuckyCount"];
        if ([realCnt isKindOfClass:[NSNumber class]] && [realCnt integerValue] > 0) {
            return [NSString stringWithFormat:@"(中奖名单 %ld 人)", (long)[realCnt integerValue]];
        }
        if ([lucky isKindOfClass:[NSArray class]] && lucky.count > 0) {
            return [NSString stringWithFormat:@"(中奖名单 %lu 人)", (unsigned long)lucky.count];
        }
        return @"(中奖名单为空)";
    } @catch (NSException *e) { }
    return nil;
}

#pragma mark - 切台

+ (BOOL)switchToNextRoom {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block UIScrollView *best = nil;
    __block CGFloat bestArea = 0;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (![view isKindOfClass:[UIScrollView class]]) return;
        UIScrollView *sv = (UIScrollView *)view;
        CGSize size = sv.bounds.size;
        if (size.width < 200 || size.height < 200) return;
        if (sv.contentSize.height <= size.height * 1.2) return;
        // 只认纵向信息流:横向内容更宽的是轮播/横滑分页器,在它身上动 y 会把画面左右扯歪
        if (sv.contentSize.width > size.width * 1.05) return;
        CGFloat area = size.width * size.height;
        if (area > bestArea) {
            bestArea = area;
            best = sv;
        }
    }];
    if (!best) {
        FuLog(@"切台失败:未找到可翻页的信息流容器");
        return NO;
    }

    CGFloat pageH = best.bounds.size.height > 100 ? best.bounds.size.height : 600.0;
    CGFloat pageW = best.bounds.size.width;
    CGFloat maxY = MAX(0, best.contentSize.height - best.bounds.size.height);

    // x 归位到最近的横向分页边界:切台前若有横向半滑/亚像素残留,pager 回弹会让画面左右歪
    CGFloat targetX = best.contentOffset.x;
    if (pageW > 1) {
        targetX = round(best.contentOffset.x / pageW) * pageW;
        targetX = MAX(0, MIN(targetX, MAX(0, best.contentSize.width - pageW)));
    }

    // y 落整页边界,而不是当前 offset + 一屏:半滑状态下那样加会落在两页中间,回弹画面就是斜的
    NSInteger pageIdx = (NSInteger)ceil(best.contentOffset.y / pageH);
    CGFloat nextY = (CGFloat)(pageIdx + 1) * pageH;
    if (nextY > maxY) nextY = maxY;
    if (nextY <= best.contentOffset.y + 1) {
        nextY = best.contentOffset.y + pageH;   // 已到 maxY:强翻一屏,由 pager 自行 clamp
    }

    FuLog(@"切台:偏移 (%.0f,%.0f) → (%.0f,%.0f)",
          best.contentOffset.x, best.contentOffset.y, targetX, nextY);
    [best setContentOffset:CGPointMake(targetX, nextY) animated:YES];
    return YES;
}

@end
