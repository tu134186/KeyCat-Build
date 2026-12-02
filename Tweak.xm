// KeyCat 键盘猫 v0.1
// 在键盘上方叠一只会自动敲键、溅黄色墨点的小黑猫。
// 只做画面效果：不拦截触摸、不读取输入内容。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <substrate.h>
#import <notify.h>
#import <objc/runtime.h>
#import <math.h>

#define KC_VER "0.6"
#define KC_PREF "com.minis.keycat"

static NSString *gHostName = @"none";
static UIView *gHud = nil;
static BOOL gAttached = NO;
static CGRect gKB = CGRectZero;

#pragma mark - 偏好

static id KCPref(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR(KC_PREF));
    return v ? (__bridge_transfer id)v : nil;
}
static BOOL KCBool(NSString *key, BOOL dflt) {
    id v = KCPref(key);
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v boolValue];
    return dflt;
}
static double KCNum(NSString *key, double dflt) {
    id v = KCPref(key);
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v doubleValue];
    return dflt;
}

static BOOL KCEnabled(void) {
    return KCBool(@"enabled", YES);
}

static NSArray *KCWindows(void) {
    NSMutableArray *arr = [NSMutableArray array];
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return arr;
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) if (![arr containsObject:w]) [arr addObject:w];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *w in app.windows) if (![arr containsObject:w]) [arr addObject:w];
#pragma clang diagnostic pop
    return arr;
}

#pragma mark - 墨点

@interface KCInk : NSObject
@property (nonatomic) CGPoint p;
@property (nonatomic) CFTimeInterval born;
@property (nonatomic) CGFloat r;
@end

@implementation KCInk
@end

static NSArray *KCWindows(void);

#pragma mark - 猫视图

@interface KeyCatView : UIView
@property (nonatomic) CGRect kbRect;
@property (nonatomic, weak) UIView *handle;
@property (nonatomic) BOOL autoKB;   // 挂在键盘扩展里时，键盘范围 = 自己的 bounds
- (void)startAnim;
- (void)stopAnim;
- (CGRect)catRect;
- (void)moveBy:(CGPoint)d;
- (void)toggleSize;
- (void)syncHandle;
- (void)pokeAt:(CGPoint)p;
- (void)reloadPrefs;
@end

@implementation KeyCatView {
    CFTimeInterval _now;
    CFTimeInterval _nextHit;
    CFTimeInterval _swingStart;
    CFTimeInterval _exprUntil;
    CFTimeInterval _nextBlink;
    CGPoint _tip;
    CGPoint _tipFrom;
    CGPoint _tipTo;
    NSMutableArray<KCInk *> *_inks;
    NSInteger _expr;          // 0 正常 1 开心 2 用力 3 眨眼
    CGFloat _bounce;          // 敲击时轻微弹一下
    CGFloat _sc;              // 整只猫的缩放
    CGFloat _posXFrac;        // 猫中心在键盘宽度的哪一段
    CGFloat _posY;            // 猫身体中线距键盘顶多少 pt
    CADisplayLink *_link;
    BOOL _running;
    BOOL _debug;
    BOOL _follow;
    BOOL _swingManual;
    CGFloat _speed;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        _inks = [NSMutableArray array];
        _expr = 0;
        _sc = 0.85;
        _posXFrac = 0.185;
        _posY = 128.0;
        _now = CACurrentMediaTime();
        _nextHit = _now + 0.4;
        _tip = CGPointMake(-1, -1);
        _nextBlink = _now + 2.0;
    }
    return self;
}

#pragma mark 生命周期

- (void)startAnim {
    if (_running) return;
    _running = YES;
    [self reloadPrefs];
    _bounce = 1.0;
    _nextHit = CACurrentMediaTime() + 0.25;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) { _link.preferredFrameRateRange = CAFrameRateRangeMake(24, 30, 30); }
    else { _link.preferredFramesPerSecond = 30; }
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)reloadPrefs {
    _sc = MAX(0.4, MIN(1.5, KCNum(@"size", 0.85)));
    _posXFrac = KCNum(@"posXFrac", 0.185);
    _posY = KCNum(@"posY", 128.0);
    _debug = KCBool(@"debug", NO);
    _follow = KCBool(@"followTyping", YES);
    _speed = MAX(0.3, MIN(2.0, KCNum(@"speed", 1.0)));
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)pokeAt:(CGPoint)p {
    if (!_running || p.y < _kbRect.origin.y) return;
    _tipFrom = _tip.x < 0 ? CGPointMake(_kbRect.origin.x + _kbRect.size.width * 0.3, _kbRect.origin.y + 20) : _tip;
    _tipTo = p;
    _swingStart = _now;
    _swingManual = YES;
    _nextHit = _now + 0.5;
}

- (void)stopAnim {
    _running = NO;
    [_link invalidate];
    _link = nil;
    [_inks removeAllObjects];
}

// 猫的位置：默认坐在工具栏那一行，x 在键盘宽度 18.5% 处，身体中线在键盘顶下方 128pt
- (CGRect)catRect {
    CGFloat w = 104.0 * _sc;
    CGFloat h = 133.0 * _sc;
    CGFloat u = w / 100.0;
    CGFloat cxf = _posXFrac;
    CGFloat by = _posY;
    CGFloat cx = _kbRect.origin.x + _kbRect.size.width * cxf;
    return CGRectMake(cx - w * 0.5, _kbRect.origin.y + by - 58.0 * u, w, h);
}

#pragma mark 动画

- (void)pickTarget {
    CGRect cr = [self catRect];
    CGFloat top = _kbRect.origin.y + _kbRect.size.height * 0.45;
    CGFloat bottom = _kbRect.origin.y + _kbRect.size.height * 0.84;
    CGFloat left = MAX(_kbRect.origin.x + 22, cr.origin.x - 30);
    CGFloat right = MIN(_kbRect.origin.x + _kbRect.size.width - 22, cr.origin.x + cr.size.width + 150);
    if (right <= left) right = left + 1;
    if (bottom <= top) bottom = top + 1;
    CGFloat x = left + (CGFloat)(arc4random_uniform(1000)) / 1000.0 * (right - left);
    CGFloat y = top + (CGFloat)(arc4random_uniform(1000)) / 1000.0 * (bottom - top);
    _tipFrom = _tip;
    if (_tipFrom.x < 0) _tipFrom = CGPointMake(_kbRect.origin.x + _kbRect.size.width * 0.62, _kbRect.origin.y - 6);
    _tipTo = CGPointMake(x, y);
    _swingStart = _now;
}

- (void)splashAt:(CGPoint)p {
    NSInteger n = 3 + arc4random_uniform(3);
    for (NSInteger i = 0; i < n; i++) {
        KCInk *k = [KCInk new];
        CGFloat ang = (CGFloat)(arc4random_uniform(628)) / 100.0;
        CGFloat dist = 2 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 13.0;
        k.p = CGPointMake(p.x + cosf(ang) * dist, p.y + sinf(ang) * dist * 0.8);
        k.r = 3.0 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 5.0;
        k.born = _now;
        [_inks addObject:k];
    }
    if (_inks.count > 26) [_inks removeObjectsInRange:NSMakeRange(0, _inks.count - 26)];
}

- (void)tick:(CADisplayLink *)link {
    if (!_running) return;
    _now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime();

    // 收掉过期墨点
    NSMutableIndexSet *dead = nil;
    for (NSUInteger i = 0; i < _inks.count; i++) {
        if (_now - _inks[i].born > 1.15) {
            if (!dead) dead = [NSMutableIndexSet indexSet];
            [dead addIndex:i];
        }
    }
    if (dead) [_inks removeObjectsAtIndexes:dead];

    // 敲键节奏
    if (_swingStart <= 0 && _now >= _nextHit && !(_follow && arc4random_uniform(100) < 55)) {
        [self pickTarget];
        _swingStart = _now;
    }
    if (_swingStart > 0) {
        CGFloat dur = 0.17;
        CGFloat t = (CGFloat)((_now - _swingStart) / dur);
        if (t >= 1.0) {
            t = 1.0;
        }
        CGFloat e = 1.0 - powf(1.0 - t, 3.0);       // ease-out
        _tip = CGPointMake(_tipFrom.x + (_tipTo.x - _tipFrom.x) * e,
                           _tipFrom.y + (_tipTo.y - _tipFrom.y) * e);
        if (t >= 1.0) {
            [self splashAt:_tipTo];
            _bounce = 1.0;
            // 表情变化
            NSInteger r = arc4random_uniform(100);
            if (r < 26) { _expr = 2; _exprUntil = _now + 0.28; }
            else if (r < 48) { _expr = 1; _exprUntil = _now + 0.22; }
            _swingStart = 0;
            if (_swingManual) { _swingManual = NO; _nextHit = _now + 0.55; }
            else _nextHit = _now + (0.24 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 0.45) / _speed;
        }
    } else {
        // 休息位置：棍子斜着搭在键盘上（设计稿坐标 10,150）
    CGRect cr = [self catRect];
        CGFloat uu = cr.size.width / 100.0;
        CGFloat restX = cr.origin.x + 10 * uu;
        CGFloat restY = cr.origin.y + 150 * uu;
        if (_tip.x < 0) _tip = CGPointMake(restX, restY);
        _tip.x += (restX - _tip.x) * 0.25;
        _tip.y += (restY - _tip.y) * 0.25;
    }

    if (_exprUntil > 0 && _now > _exprUntil) { _expr = 0; _exprUntil = 0; }
    // 眨眼（每 2.4~4.6 秒一次）
    if (_expr == 0 && _now >= _nextBlink) { _expr = 3; _exprUntil = _now + 0.12; _nextBlink = _now + 2.4 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 2.2; }
    if (_bounce > 0) _bounce = MAX(0, _bounce - 0.12);

    [self setNeedsDisplay];
}

#pragma mark 绘制

- (void)drawInk:(CGContextRef)c {
    CGContextSetRGBFillColor(c, 0.95, 0.83, 0.16, 1.0);
    for (KCInk *k in _inks) {
        CGFloat age = (CGFloat)(_now - k.born) / 1.15;
        if (age >= 1.0) continue;
        CGFloat a = powf(1.0 - age, 0.75) * 0.92;
        CGFloat r = k.r * (0.86 + 0.22 * age);
        CGContextSetAlpha(c, a);
        CGContextFillEllipseInRect(c, CGRectMake(k.p.x - r, k.p.y - r * 0.86, r * 2, r * 1.72));
    }
    CGContextSetAlpha(c, 1.0);
}

- (UIBezierPath *)earLeft {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(16, 30)];
    [p addQuadCurveToPoint:CGPointMake(20, 5) controlPoint:CGPointMake(13, 12)];
    [p addQuadCurveToPoint:CGPointMake(40, 22) controlPoint:CGPointMake(34, 8)];
    [p closePath];
    return p;
}
- (UIBezierPath *)earRight {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(84, 30)];
    [p addQuadCurveToPoint:CGPointMake(80, 5) controlPoint:CGPointMake(87, 12)];
    [p addQuadCurveToPoint:CGPointMake(60, 22) controlPoint:CGPointMake(66, 8)];
    [p closePath];
    return p;
}

- (void)drawCat:(CGContextRef)c rect:(CGRect)r {
    CGFloat bounce = 1.0 + _bounce * 0.05;
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, CGRectGetMidX(r), CGRectGetMaxY(r));
    CGContextScaleCTM(c, bounce, bounce);
    CGContextTranslateCTM(c, -CGRectGetMidX(r), -CGRectGetMaxY(r));

    CGFloat u = r.size.width / 100.0;      // 设计稿 100 x 128
    CGContextTranslateCTM(c, r.origin.x, r.origin.y);
    CGContextScaleCTM(c, u, u);

    // 身体 + 耳朵
    [[UIColor colorWithWhite:0.10 alpha:1.0] setFill];
    UIBezierPath *body = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(6, 16, 88, 84) cornerRadius:33];
    [body fill];
    [[self earLeft] fill];
    [[self earRight] fill];

    // 垂下来的两条小腿
    UIBezierPath *leg1 = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(24, 88, 16, 38) cornerRadius:8];
    UIBezierPath *leg2 = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(58, 88, 16, 38) cornerRadius:8];
    [leg1 fill];
    [leg2 fill];

    // 会伸长的手（从肚子底下伸出去，末端是一只爪子）
    CGPoint shoulder = CGPointMake(64, 86);
    CGPoint tip;
    if (_tip.x < 0) tip = CGPointMake(30, 150);
    else tip = CGPointMake((_tip.x - r.origin.x) / u, (_tip.y - r.origin.y) / u);

    UIBezierPath *arm = [UIBezierPath bezierPath];
    [arm moveToPoint:shoulder];
    CGPoint ctrl = CGPointMake((shoulder.x + tip.x) * 0.5 + (tip.x > shoulder.x ? 8.0 : -8.0),
                               (shoulder.y + tip.y) * 0.5 + 4.0);
    [arm addQuadCurveToPoint:tip controlPoint:ctrl];
    arm.lineWidth = 13.0;
    arm.lineCapStyle = kCGLineCapRound;
    [[UIColor colorWithWhite:0.10 alpha:1.0] setStroke];
    [arm stroke];

    // 爪子：一个圆 + 三个脚趾
    [[UIColor colorWithWhite:0.10 alpha:1.0] setFill];
    [[UIBezierPath bezierPathWithArcCenter:tip radius:9.0 startAngle:0 endAngle:M_PI * 2 clockwise:YES] fill];
    for (NSInteger i = -1; i <= 1; i++) {
        CGPoint tp = CGPointMake(tip.x + i * 6.5, tip.y + 8.0);
        [[UIBezierPath bezierPathWithArcCenter:tp radius:3.0 startAngle:0 endAngle:M_PI * 2 clockwise:YES] fill];
    }

    // 身体 + 耳朵
    [[UIColor colorWithWhite:0.10 alpha:1.0] setFill];
    UIBezierPath *body = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(6, 16, 88, 84) cornerRadius:33];
    [body fill];
    [[self earLeft] fill];
    [[self earRight] fill];

    // 垂下来的两条小腿
    UIBezierPath *leg1 = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(24, 88, 16, 38) cornerRadius:8];
    UIBezierPath *leg2 = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(58, 88, 16, 38) cornerRadius:8];
    [leg1 fill];
    [leg2 fill];

    // 手里的棍子（画在最前面，从肚子底下伸出去）
    CGPoint hand = CGPointMake(66, 92);
    CGPoint tip;
    if (_tip.x < 0) tip = CGPointMake(40, 118);
    else {
        tip = CGPointMake((_tip.x - r.origin.x) / u, (_tip.y - r.origin.y) / u);
    }
    UIBezierPath *stick = [UIBezierPath bezierPath];
    [stick moveToPoint:hand];
    [stick addLineToPoint:tip];
    stick.lineWidth = 6.0;
    stick.lineCapStyle = kCGLineCapRound;
    [[UIColor colorWithWhite:0.09 alpha:1.0] setStroke];
    [stick stroke];

    // 腮红
    CGContextSetRGBFillColor(c, 0.98, 0.55, 0.60, 0.55);
    CGContextFillEllipseInRect(c, CGRectMake(14, 66, 20, 11));
    CGContextFillEllipseInRect(c, CGRectMake(66, 66, 20, 11));

    // 眼睛
    CGContextSetRGBFillColor(c, 1.0, 1.0, 1.0, 1.0);
    UIBezierPath *eye = [UIBezierPath bezierPath];
    eye.lineWidth = 5.0;
    eye.lineCapStyle = kCGLineCapRound;
    [[UIColor whiteColor] setStroke];

    if (_expr == 1) {
        // 开心 ^ ^
        [eye moveToPoint:CGPointMake(28, 58)];
        [eye addQuadCurveToPoint:CGPointMake(44, 58) controlPoint:CGPointMake(36, 44)];
        [eye moveToPoint:CGPointMake(56, 58)];
        [eye addQuadCurveToPoint:CGPointMake(72, 58) controlPoint:CGPointMake(64, 44)];
        [eye stroke];
    } else if (_expr == 2) {
        // 用力 > <
        [eye moveToPoint:CGPointMake(28, 46)];
        [eye addLineToPoint:CGPointMake(42, 54)];
        [eye addLineToPoint:CGPointMake(28, 62)];
        [eye moveToPoint:CGPointMake(72, 46)];
        [eye addLineToPoint:CGPointMake(58, 54)];
        [eye addLineToPoint:CGPointMake(72, 62)];
        [eye stroke];
    } else if (_expr == 3) {
        // 眨眼 － －
        [eye moveToPoint:CGPointMake(27, 54)];
        [eye addLineToPoint:CGPointMake(43, 54)];
        [eye moveToPoint:CGPointMake(57, 54)];
        [eye addLineToPoint:CGPointMake(73, 54)];
        [eye stroke];
    } else {
        CGContextFillEllipseInRect(c, CGRectMake(27, 43, 17, 21));
        CGContextFillEllipseInRect(c, CGRectMake(56, 43, 17, 21));
        // 眼睛里的小反光（黑点）
        CGContextSetRGBFillColor(c, 0.10, 0.10, 0.10, 1.0);
        CGContextFillEllipseInRect(c, CGRectMake(32, 49, 7, 8));
        CGContextFillEllipseInRect(c, CGRectMake(61, 49, 7, 8));
    }

    // 小嘴 / 胡须点
    CGContextSetRGBFillColor(c, 1.0, 1.0, 1.0, 0.9);
    CGContextFillEllipseInRect(c, CGRectMake(47, 70, 6, 5));

    CGContextRestoreGState(c);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.autoKB && !CGRectEqualToRect(_kbRect, self.bounds)) {
        self.kbRect = self.bounds;
        [self syncHandle];
        [self setNeedsDisplay];
    }
}

- (void)moveBy:(CGPoint)d {
    if (_kbRect.size.width < 10 || _kbRect.size.height < 10) return;
    _posXFrac = MAX(0.02, MIN(0.98, _posXFrac + d.x / _kbRect.size.width));
    _posY = MAX(-160.0, MIN(_kbRect.size.height * 0.95, _posY + d.y));
    CFPreferencesSetAppValue(CFSTR("posXFrac"), (__bridge CFPropertyListRef)@(_posXFrac), CFSTR(KC_PREF));
    CFPreferencesSetAppValue(CFSTR("posY"), (__bridge CFPropertyListRef)@(_posY), CFSTR(KC_PREF));
    CFPreferencesAppSynchronize(CFSTR(KC_PREF));
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)toggleSize {
    _sc = (_sc > 0.92) ? 0.85 : 1.0;
    CFPreferencesSetAppValue(CFSTR("size"), (__bridge CFPropertyListRef)@(_sc), CFSTR(KC_PREF));
    CFPreferencesAppSynchronize(CFSTR(KC_PREF));
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)syncHandle {
    if (!self.handle) return;
    CGRect r = CGRectInset([self catRect], -14, -14);
    r.origin.x = MAX(0, r.origin.x);
    r.origin.y = MAX(0, MIN(r.origin.y, self.bounds.size.height - 10));
    self.handle.frame = r;
}

- (void)drawDiag:(CGContextRef)c {
    if (!_debug) return;
    // 键盘范围 红框 / 猫范围 绿框 / 顶部品红条
    CGContextSetRGBFillColor(c, 1, 0, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, self.bounds.size.width, 4));

    CGContextSetRGBStrokeColor(c, 1, 0.15, 0.15, 0.95);
    CGContextSetLineWidth(c, 2.0);
    CGContextStrokeRect(c, _kbRect);
    CGContextSetRGBStrokeColor(c, 0.1, 0.95, 0.35, 0.95);
    CGContextStrokeRect(c, [self catRect]);
}

- (void)drawRect:(CGRect)rect {
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (!c) return;
    CGContextSetShouldAntialias(c, true);
    CGContextClearRect(c, rect);

    if (_kbRect.size.height < 60) return;

    // 键盘区域里先洒墨点
    CGContextSaveGState(c);
    CGContextClipToRect(c, CGRectInset(_kbRect, -2, -2));
    [self drawInk:c];
    CGContextRestoreGState(c);

    // 猫
    CGRect cat = [self catRect];
    CGContextSaveGState(c);
    CGContextClipToRect(c, CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height));
    [self drawCat:c rect:cat];
    CGContextRestoreGState(c);
    [self drawDiag:c];
    [self syncHandle];
}

@end

#pragma mark - 浮层 v0.4

static UIWindow *gWin = nil;        // 我们的窗口：只放 HUD（保证一定看得见）
static UIView *gContainer = nil;    // 猫的容器：优先挂进键盘窗口
static KeyCatView *gView = nil;
static UIView *gHandle = nil;
static UIWindowScene *gScene = nil;

static UIWindowScene *KCBestScene(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;
    UIWindowScene *fallback = nil;
    for (UIScene *s in app.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
        if (!fallback) fallback = ws;
    }
    return fallback;
}

static BOOL KCClassHas(UIView *v, NSString *key) {
    return [NSStringFromClass([v class]) rangeOfString:key].location != NSNotFound;
}

static UIView *KCFindInputHost(UIView *root) {
    NSMutableArray *q = [NSMutableArray arrayWithObject:root];
    for (NSInteger depth = 0; depth < 6 && q.count; depth++) {
        NSMutableArray *next = [NSMutableArray array];
        for (UIView *v in q) {
            if (KCClassHas(v, @"InputSetHost") || KCClassHas(v, @"InputSetContainer")) return v;
            [next addObjectsFromArray:v.subviews];
        }
        q = next;
    }
    return nil;
}

static UIWindow *KCKeyboardWindow(UIView **hostOut) {
    UIWindow *best = nil; UIView *bestHost = nil; CGFloat bestArea = 0;
    for (UIWindow *w in KCWindows()) {
        NSString *cls = NSStringFromClass([w class]);
        if (!([cls rangeOfString:@"TextEffects"].location != NSNotFound ||
              [cls rangeOfString:@"Keyboard"].location != NSNotFound)) continue;
        if (w.isHidden) continue;
        UIView *root = w.rootViewController.view ? (w.rootViewController.view ?: w) : w;
        UIView *host = KCFindInputHost(root);
        UIView *use = host ? (host.superview ? host.superview : host) : root;
        CGFloat a = w.bounds.size.width * w.bounds.size.height;
        if (a >= bestArea) { best = w; bestHost = use; bestArea = a; }
    }
    if (hostOut) *hostOut = bestHost;
    return best;
}

#pragma mark HUD

@interface KCHudView : UIView
@end

@implementation KCHudView
{
    NSInteger _tick;
}

- (NSString *)statusText {
    NSMutableString *t = [NSMutableString string];
    [t appendFormat:@"KeyCat v%s  host=%@  attach=%d\n", KC_VER, gHostName, gAttached ? 1 : 0];
    [t appendFormat:@"kb=(%.0f,%.0f,%.0f,%.0f)\n", gKB.origin.x, gKB.origin.y, gKB.size.width, gKB.size.height];
    if (gView) {
        CGRect cr = [gView catRect];
        [t appendFormat:@"cat=(%.0f,%.0f,%.0f,%.0f) sc=%.2f\n", cr.origin.x, cr.origin.y, cr.size.width, cr.size.height,
            [(id)gView valueForKey:@"_sc"] ? [[(id)gView valueForKey:@"_sc"] floatValue] : 0];
    }
    NSArray *ws = KCWindows();
    NSInteger n = 0;
    for (UIWindow *w in ws) {
        NSString *cls = NSStringFromClass([w class]);
        if ([cls length] > 24) cls = [cls substringToIndex:24];
        [t appendFormat:@"%.0f %@ %@\n", w.windowLevel, w.isHidden ? @"H" : @"-", cls];
        if (++n > 5) break;
    }
    return t;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (!c) return;
    CGContextClearRect(c, rect);
    CGContextSetRGBFillColor(c, 1, 0, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, self.bounds.size.width, 4));

    NSDictionary *attr = @{ NSFontAttributeName: [UIFont fontWithName:@"Menlo" size:9.0] ?: [UIFont systemFontOfSize:9],
                            NSForegroundColorAttributeName: [UIColor whiteColor] };
    NSString *t = [self statusText];
    CGSize sz = [t sizeWithAttributes:attr];
    CGContextSetRGBFillColor(c, 0, 0, 0, 0.66);
    CGContextFillRect(c, CGRectMake(4, 40, sz.width + 10, sz.height + 8));
    [t drawInRect:CGRectMake(9, 44, sz.width, sz.height) withAttributes:attr];
}
@end

#pragma mark 容器

@interface KCRootView : UIView
@end
@implementation KCRootView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

@interface KCHandleView : UIView
@property (nonatomic, weak) KeyCatView *cat;
@end
@implementation KCHandleView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        [self addGestureRecognizer:pan];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
        tap.numberOfTapsRequired = 2;
        [self addGestureRecognizer:tap];
    }
    return self;
}
- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.superview];
    [g setTranslation:CGPointZero inView:self.superview];
    [self.cat moveBy:t];
    if (gHud) [gHud setNeedsDisplay];
}
- (void)onTap:(UITapGestureRecognizer *)g {
    [self.cat toggleSize];
    if (gHud) [gHud setNeedsDisplay];
}
@end

#pragma mark 搭建

static void KCBuild(void) {
    UIWindowScene *sc = KCBestScene();
    if (!sc) return;
    gScene = sc;

    // 1. HUD 窗口（2200 层，保证在 App 内容之上）
    gWin = [[UIWindow alloc] initWithWindowScene:sc];
    gWin.backgroundColor = [UIColor clearColor];
    gWin.opaque = NO;
    gWin.userInteractionEnabled = NO;
    gWin.windowLevel = 2200.0;
    gWin.frame = sc.coordinateSpace.bounds;

    UIViewController *vc = [[UIViewController alloc] init];
    UIView *root = [[UIView alloc] initWithFrame:gWin.bounds];
    root.backgroundColor = [UIColor clearColor];
    root.userInteractionEnabled = NO;
    vc.view = root;
    gWin.rootViewController = vc;

    if (KCBool(@"debug", NO)) {
        KCHudView *hud = [[KCHudView alloc] initWithFrame:root.bounds];
        hud.backgroundColor = [UIColor clearColor];
        hud.userInteractionEnabled = NO;
        hud.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [root addSubview:hud];
        gHud = hud;
    }

    // 2. 猫的容器（先挂在 HUD 窗口里，之后尽量搬进键盘窗口）
    KCRootView *container = [[KCRootView alloc] initWithFrame:root.bounds];
    container.backgroundColor = [UIColor clearColor];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    KeyCatView *v = [[KeyCatView alloc] initWithFrame:container.bounds];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [container addSubview:v];

    KCHandleView *h = [[KCHandleView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
    h.cat = v;
    v.handle = h;
    [container addSubview:h];

    [root addSubview:container];

    gContainer = container;
    gView = v;
    gHandle = h;
    gWin.hidden = YES;
}

static void KCAttach(void) {
    if (!gContainer || !gView) return;
    UIView *host = nil;
    UIWindow *kw = KCKeyboardWindow(&host);
    if (!kw || !host) {
        gAttached = NO;
        gHostName = @"own-window";
        if (gContainer.superview != gWin.rootViewController.view) {
            [gContainer removeFromSuperview];
            gContainer.frame = gWin.bounds;
            [gWin.rootViewController.view addSubview:gContainer];
        }
        return;
    }
    if (gContainer.superview != host) {
        [gContainer removeFromSuperview];
        gContainer.frame = host.bounds;
        [host addSubview:gContainer];
    }
    [host bringSubviewToFront:gContainer];
    gAttached = YES;
    gHostName = NSStringFromClass([host class]);
}

static void KCHide(void) {
    if (gView) [gView stopAnim];
    if (gWin) gWin.hidden = YES;
}

static void KCApplyKeyboardFrame(CGRect kbScreen) {
    if (!gView) KCBuild();
    if (!gView) return;
    if (!KCEnabled()) { KCHide(); return; }
    if (kbScreen.size.height < 40 || kbScreen.origin.y > UIScreen.mainScreen.bounds.size.height - 30) {
        KCHide();
        return;
    }
    gKB = kbScreen;
    gView.kbRect = kbScreen;
    KCAttach();
    gView.frame = gView.superview ? gView.superview.bounds : gWin.bounds;
    [gView startAnim];
    [gView syncHandle];
    [gView setNeedsDisplay];
    gWin.hidden = NO;
    [gHud setNeedsDisplay];
}

#pragma mark - 跟手（监听键盘上的每一次点击）

@interface KCTapProxy : NSObject
+ (instancetype)shared;
- (void)onTap:(UITapGestureRecognizer *)g;
@end

@implementation KCTapProxy
+ (instancetype)shared {
    static KCTapProxy *obj = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ obj = [[KCTapProxy alloc] init]; });
    return obj;
}
- (void)onTap:(UITapGestureRecognizer *)g {
    if (!gView) return;
    if (!KCBool(@"followTyping", YES)) return;
    CGPoint p = [g locationInView:gView];
    [gView pokeAt:p];
}
@end

static void KCInstallTapWatcher(UIView *host) {
    for (UIGestureRecognizer *g in host.gestureRecognizers) {
        if (g.name && [g.name isEqualToString:@"keycat"]) return;
    }
    UITapGestureRecognizer *t = [[UITapGestureRecognizer alloc] initWithTarget:[KCTapProxy shared] action:@selector(onTap:)];
    t.cancelsTouchesInView = NO;
    t.delaysTouchesBegan = NO;
    t.delaysTouchesEnded = NO;
    t.name = @"keycat";
    [host addGestureRecognizer:t];
}

#pragma mark - 键盘扩展模式（关键）


static BOOL KCIsExtension(void) {
    NSString *p = [[NSBundle mainBundle] bundlePath] ?: @"";
    return [p hasSuffix:@".appex"];
}

static void KCSetupInExtension(UIViewController *vc) {
    @try {
        UIView *host = vc.view;
        if (!host) return;
        if (!KCEnabled()) { if (gContainer) gContainer.hidden = YES; return; }
        if (gContainer) gContainer.hidden = NO;
        if (!gView) {
            KCRootView *container = [[KCRootView alloc] initWithFrame:host.bounds];
            container.backgroundColor = [UIColor clearColor];
            container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

            KeyCatView *v = [[KeyCatView alloc] initWithFrame:container.bounds];
            v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            v.autoKB = YES;
            [container addSubview:v];

            KCHandleView *h = [[KCHandleView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
            h.cat = v;
            v.handle = h;
            [container addSubview:h];

            gContainer = container;
            gView = v;
            gHandle = h;
        }
        if (gContainer.superview != host) [host addSubview:gContainer];
        [host bringSubviewToFront:gContainer];
        gView.kbRect = host.bounds;
        gHostName = @"keyboard-extension";
        gAttached = YES;
        KCInstallTapWatcher(host);
        [gView startAnim];
        [gView syncHandle];
    } @catch (NSException *e) { }
}

static void (*orig_viewDidAppear)(id, SEL, BOOL);
static void hook_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_viewDidAppear) orig_viewDidAppear(self, _cmd, animated);
    @try { KCSetupInExtension((UIViewController *)self); } @catch (NSException *e) { }
}

#pragma mark - 注入


static BOOL KCSkipProcess(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (bid.length == 0) return YES;
    if ([bid isEqualToString:@"com.apple.springboard"]) return YES;
    if ([bid hasPrefix:@"com.apple.WebKit"]) return YES;
    return NO;
}

static void KCSetup(void) {
    @try {
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

        [nc addObserverForName:UIKeyboardWillShowNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try {
                CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
                KCApplyKeyboardFrame(end);
            } @catch (NSException *e) { }
        }];

        [nc addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try {
                CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
                if (!gView) return;
                KCApplyKeyboardFrame(end);
            } @catch (NSException *e) { }
        }];

        [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try { KCHide(); } @catch (NSException *e) { }
        }];

        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            @try { KCHide(); } @catch (NSException *e) { }
        }];
    } @catch (NSException *e) { }
}

static void KCWatchPrefs(void) {
    static int token = 0;
    notify_register_dispatch("com.minis.keycat.changed", &token, dispatch_get_main_queue(), ^(int t) {
        @try {
            if (gView) {
                [gView reloadPrefs];
                if (!KCEnabled()) [gView stopAnim];
            }
            if (gHud) [gHud setNeedsDisplay];
        } @catch (NSException *e) { }
    });
}

__attribute__((constructor)) static void KeyCatInit(void) {
    @autoreleasepool {
        if (KCSkipProcess()) return;
        if (!KCEnabled()) return;
        KCWatchPrefs();
        if (KCIsExtension()) {
            Class cls = objc_getClass("UIInputViewController");
            if (cls) {
                MSHookMessageEx(cls, @selector(viewDidAppear:), (IMP)hook_viewDidAppear, (IMP *)&orig_viewDidAppear);
            }
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ KCSetup(); });
    }
}
