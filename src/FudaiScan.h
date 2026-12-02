//
//  FudaiScan.h
//  视图层级武器库:窗口/顶层 VC 探测、关键词取视图、点按、口令提取、评论注入、切台
//
//  设计取向:全部走公开 UIKit 语义(递归取视图 + target-action / accessibilityActivate),
//  不依赖抖音私有 API,版本升级不会因方法签名变化而崩;找不到就返回 NO,由引擎降级。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FudaiConfig.h"

#ifndef FudaiScan
#define FudaiScan   Fu4
#endif

/// 插件自有 UI(面板/悬浮球/横幅)的保留 tag 区间。
/// 面板开着时,自家文案(「评论口令自动发送」「口令已发送:xxx」日志等)
/// 会被扫描器当成直播间文本,进而误抽口令/误判中奖;walkFrom 会整棵跳过这个区间的子树。
extern const NSInteger FudaiUITagMin;
extern const NSInteger FudaiUITagMax;
extern BOOL FuIsOwnChrome(UIView *view);

@interface FudaiScan : NSObject

#pragma mark - 环境

/// keyWindow(iOS13+ 多 scene,遍历所有 window 取 isKeyWindow)
+ (UIWindow *)keyWindow;

/// 当前顶层控制器(穿透 presentedViewController / 导航栈 / tab)
+ (UIViewController *)topViewController;

/// 顶层 VC 的类名链(自身 → 父类,最多 4 层),用于直播间判定与日志
+ (NSString *)topViewControllerClassChain;

/// 疑似身处抖音直播间(类名链含 Live/Room,或层级里出现直播间专属视图类)
+ (BOOL)looksLikeLiveRoom;

#pragma mark - 视图检索

/// 递归匹配文本(标题/label/占位/无障碍标签)包含任一关键词的视图;limit<=0 表示不限
+ (NSArray<UIView *> *)viewsMatching:(NSArray<NSString *> *)keywords limit:(NSInteger)limit;

/// 当前窗口可见文本快照(去重,限 limit 条)
+ (NSString *)joinedTextsLimit:(NSInteger)limit;

/// 是否还有匹配关键词的可见视图
+ (BOOL)hasVisibleViewMatching:(NSArray<NSString *> *)keywords;

#pragma mark - 交互

/// 点按:优先最近的 UIControl(target-action),其次 accessibilityActivate
+ (BOOL)tap:(UIView *)view;

/// 找到并点按第一个匹配关键词的可交互视图
+ (BOOL)tapFirstMatching:(NSArray<NSString *> *)keywords;

/// 参与按钮专用:只点屏幕下半部分的候选(排除顶部悬浮条「参与人数N」)。
/// minYRatio 为屏幕高度比例(如 0.35 表示只认 y>35% 屏幕高度的按钮)。
+ (BOOL)tapJoinButtonMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio;

/// 从可见文本里抽口令(形如「口令:8888」),抽不到返回 nil
+ (NSString *)extractCode;

#pragma mark - 福袋原生通道(0.7.21 逆向成果,四层兜底的④⑤级)

/// Tweak.x hook IESLiveLotteryFragment 后登记实例(setLotteryFloatingView:/componentMount 时调用)
+ (void)noteLotteryFragment:(id)fragment;

/// 方法④:KVC 直取 IESLiveLotteryFloatingView.lotteryButton(悬浮球按钮本体,真实 UIView)
+ (UIView *)lotteryFloatingButton;

/// 方法⑤:直调已登记 Fragment 的 lotteryItemClick(官方"点福袋"入口,含埋点+打开面板)
+ (BOOL)invokeFragmentLotteryItemClick;

/// 参与状态直读:fragment.store.currentLottery.userHasOrdered(YES=已参与,nil=未知)
+ (NSNumber *)lotteryUserHasOrdered;

/// 参与状态直读:candidateState 原始值(nil=未知;逆向参考:==3 为候选/已参与态)
+ (NSNumber *)lotteryCandidateState;
/// 当前福袋距开奖剩余秒数(数据模型 remainTime;nil=字段未就绪)
+ (NSNumber *)lotteryRemainSeconds;
/// 本福袋是否已开奖(realDrawTime 出现或 status 进入开奖态)
+ (BOOL)lotteryHasDrawn;
/// 开奖摘要(如「中奖名单 12 人」;未开奖返回 nil)
+ (NSString *)lotteryDrawSummary;
/// H5 自动点「知道了」关闭开奖结果弹窗(防弹窗挡住后续福袋参与;3s 节流)
+ (void)dismissLotteryResultPopupViaJS;

/// 0.7.25 多条件福袋:当前福袋无法自动完成的条件描述(nil=全部可自动处理或字段未就绪)。
/// 分类依据官方 description_p/内容:口令评论→自动发;关注→自动点(看 autoFollow 开关);
/// 分享/粉丝团/未知类型→无法自动完成,如实报告。
+ (NSString *)lotteryUnhandledConditionText;

/// 当前福袋条件里是否含「关注」类条件(供引擎按 autoFollow 开关自动点关注)
+ (BOOL)lotteryHasFollowCondition;

/// 精准点直播间主播区的「关注」按钮(精确文本匹配,排除「已关注」/评论/勋章文本)
+ (BOOL)tapFollowButtonForLottery;

/// 静默版:抽不到不打「未匹配」日志(供参与前每拍抓取,避免刷屏)
+ (NSString *)extractCodeQuiet:(BOOL)quiet;

/// 弹幕口令推断放行开关(默认关;引擎按配置同步。关时只认官方数据模型/面板正则口令)
+ (void)setDanmakuInferAllowed:(BOOL)allowed;
+ (BOOL)danmakuInferAllowed;

/// 从公屏弹幕的高频短语推断口令(评论福袋口令常是主播喊的一句话,
/// 如「交朋友互互互」,被大量观众重复,并出现在「等N人在说」聚合提示里)。
+ (NSString *)inferCodeFromDanmaku;

/// 把文字灌进直播间评论输入框并发送(异步;0.7.19 起主线程零阻塞)。
/// 结果经 completion 回调(主线程),ok=YES 表示输入框已清空、评论真实发出。
/// 0.7.18 实测:同步版在主线程 runMode 忙等(最长 ~3s),期间 1s tick 被
/// runloop 重入 → tick 再调注入 → 无限递归,整个 UI 永久卡死(画面能动因为
/// 渲染线程还活着)。0.7.19 全链路改 dispatch_after 轮询,主线程绝不忙等。
+ (void)injectComment:(NSString *)text completion:(void (^)(BOOL ok))completion;

/// 切到下一个直播(inertia 滚动信息流);失败返回 NO
+ (BOOL)switchToNextRoom;
+ (BOOL)tapFirstViewOfClassNameHint:(NSString *)hint;

#pragma mark - 文本提取

/// 视图自身承载的文本(label.text / button title / 输入框文本 / 无障碍标签)
+ (NSString *)textOfView:(UIView *)view;

@end
