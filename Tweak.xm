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

#define KC_VER "0.20diag"
#define KC_PREF "com.minis.keycat"

static NSString *gHostName = @"none";
static UIView *gHud = nil;
static BOOL gAttached = NO;

#pragma mark - 跨进程通道（键盘扩展 ↔ App）

static int KCModeToken(void) {
    static int tok = 0;
    if (!tok) notify_register_check("com.minis.keycat.mode", &tok);
    return tok;
}
static NSInteger __attribute__((unused)) KCModeGet(void) {
    uint64_t v = 0;
    notify_get_state(KCModeToken(), &v);
    return (NSInteger)v;
}
static void KCModeSet(NSInteger m) {
    notify_set_state(KCModeToken(), (uint64_t)m);
    notify_post("com.minis.keycat.mode");
}
static void KCTapPost(CGPoint p) {
    static int tok = 0;
    if (!tok) notify_register_check("com.minis.keycat.tap", &tok);
    uint64_t v = ((uint64_t)((uint32_t)(p.x * 2.0)) << 32) | (uint64_t)((uint32_t)(p.y * 2.0));
    notify_set_state(tok, v);
    notify_post("com.minis.keycat.tap");
}
static CGPoint KCTapGet(void) {
    static int tok = 0;
    if (!tok) notify_register_check("com.minis.keycat.tap", &tok);
    uint64_t v = 0;
    notify_get_state(tok, &v);
    return CGPointMake((CGFloat)(uint32_t)(v >> 32) / 2.0, (CGFloat)(uint32_t)(v & 0xffffffff) / 2.0);
}

@class KeyCatView;

static CGRect gKB = CGRectZero;
static UIView *gMenu = nil;
static void KCShowMenu(UIView *host, CGRect catRect, KeyCatView *cat);
static void KCHideMenu(void);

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
static double __attribute__((unused)) KCNum(NSString *key, double dflt) {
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
@property (nonatomic) NSInteger hue;   // 0 黄 1 粉
@end

@implementation KCInk
@end

static NSArray *KCWindows(void);

#pragma mark - 猫视图

@interface KeyCatView : UIView
@property (nonatomic) CGRect kbRect;
@property (nonatomic, weak) UIView *handle;
@property (nonatomic) BOOL autoKB;
@property (nonatomic) BOOL plaza;
@property (nonatomic, weak) UIView *refKB;   // 挂在键盘扩展里时，键盘范围 = 自己的 bounds
- (void)startAnim;
- (void)stopAnim;
- (CGRect)catRect;
- (void)moveBy:(CGPoint)d;
- (void)toggleSize;
- (void)syncHandle;
- (void)pokeAt:(CGPoint)p;
- (void)pokeLocalAt:(CGPoint)p;
- (void)reloadPrefs;
- (void)clampPos;
- (void)resetPos;
- (void)setCatSize:(CGFloat)s;
- (void)setCatEnabled:(BOOL)e;
- (BOOL)catHidden;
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
    CGFloat _look;            // 横向 -1..1
    CGFloat _lookY;           // 纵向 -1(上)..1(下)
    CGFloat _lookTX, _lookTY; // 目标视线
    CFTimeInterval _lookHold; // 打字视线保持到什么时候
    BOOL _swinging;
    CGFloat _walkPhase;
    CGFloat _walkX;
    CGFloat _walkDir;
    NSInteger _idleAction;      // 0 走 1 坐 2 跳
    CFTimeInterval _nextAction;
    CGFloat _jumpT;
    CGFloat _legKick[4];        // 四条腿伸出程度 0..1
    NSInteger _kickLeg;
    CFTimeInterval _furyNext;
    CFTimeInterval _lastTick;
    CFTimeInterval _angryUntil;
    NSMutableArray<NSNumber *> *_taps;
    CGFloat _idleLookX, _idleLookY;
    CFTimeInterval _nextIdle;
    CFTimeInterval _lastTap;
    BOOL _userHidden;
    BOOL _bottomMode;
    BOOL _plaza;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        _inks = [NSMutableArray array];
        _taps = [NSMutableArray array];
        _nextIdle = _now + 2.0;
        _expr = 0;
        _sc = 0.62;
        _bottomMode = YES;
        _posXFrac = 0.185;
        _posY = 130.0;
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
    _bounce = 1.0;
    _nextHit = CACurrentMediaTime() + 0.25;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) { _link.preferredFrameRateRange = CAFrameRateRangeMake(24, 30, 30); }
    else { _link.preferredFramesPerSecond = 30; }
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)reloadPrefs {
    _sc = 0.62;
    _posXFrac = 0.185;
    _posY = 130.0;
    _debug = NO;
    _follow = YES;
    _speed = 1.0;
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)pokeAt:(CGPoint)p {
    if (self.refKB) KCTapPost(p);     // 键盘扩展里：把点击转发给 App 侧
    [self pokeLocalAt:p];
}

- (void)pokeLocalAt:(CGPoint)p {
    if (!_running) return;
    if (p.y <= 0) return;
    [_taps addObject:@(_now)];
    while (_taps.count && _now - [_taps.firstObject doubleValue] > 1.2) [_taps removeObjectAtIndex:0];
    if (_taps.count >= 7) _angryUntil = _now + 1.5;
    _lastTap = _now;

    CGRect cr = [self catRect];
    CGFloat cx = CGRectGetMidX(cr), cy = CGRectGetMidY(cr);
    _lookTX = MAX(-1.0, MIN(1.0, (p.x - cx) / 150.0));
    _lookTY = MAX(-1.0, MIN(1.0, (p.y - cy) / 200.0));
    _lookHold = _now + 1.3;

    _tipFrom = (_tip.x > 0) ? _tip : CGPointMake(cx, CGRectGetMaxY(cr));
    _tipTo = p;

    if (_bottomMode) {
        CGFloat rel = (p.x - cr.origin.x) / MAX(1.0, cr.size.width);
        NSInteger idx = (NSInteger)floor(rel * 4.0);
        idx = MAX(0, MIN(3, idx));
        _legKick[idx] = 1.0;
        _idleAction = 0;
        _walkPhase = 0;
    }
    _swingStart = _now;
    _swinging = YES;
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
    CGFloat w = 100.0 * _sc;
    CGFloat h = 100.0 * _sc;
    CGFloat u = w / 100.0;
    CGSize bs = self.bounds.size;
    CGFloat baseW = bs.width > 50 ? bs.width : UIScreen.mainScreen.bounds.size.width;
    CGFloat cx = baseW * _posXFrac;
    if (_bottomMode || _plaza) {
        // 贴在整个窗口的最底部（键盘下方那块空地）
        CGFloat ground = (bs.height > 100 ? bs.height : UIScreen.mainScreen.bounds.size.height) - 6.0;
        return CGRectMake(cx - w * 0.5, ground - 100.0 * u, w, h);
    }
    return CGRectMake(cx - w * 0.5, _kbRect.origin.y + _posY - 53.0 * u, w, h);
}

- (void)clampPos {
    _posXFrac = MAX(0.08, MIN(0.92, _posXFrac));
    CGFloat maxY = _kbRect.size.height > 10 ? _kbRect.size.height - 20.0 : 300.0;
    _posY = MAX(26.0, MIN(maxY, _posY));
}

- (void)setCatSize:(CGFloat)s {
    _sc = MAX(0.4, MIN(1.2, s));
    [self clampPos];
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)setCatEnabled:(BOOL)e {
    _userHidden = !e;
    [self setNeedsDisplay];
}

- (BOOL)catHidden { return _userHidden; }

- (void)moveTop {
    _bottomMode = NO;
    _posY = 62.0;
    [self clampPos];
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)moveBottom {
    _bottomMode = YES;
    _sc = MIN(_sc, 0.46);
    _posY = MAX(40.0, _kbRect.origin.y + _kbRect.size.height - 40.0);
    [self clampPos];
    [self syncHandle];
    [self setNeedsDisplay];
}

- (void)resetPos {
    _posXFrac = 0.185;
    _posY = 120.0;
    _sc = 0.62;
    CFPreferencesSetAppValue(CFSTR("posXFrac"), (__bridge CFPropertyListRef)@(_posXFrac), CFSTR(KC_PREF));
    CFPreferencesSetAppValue(CFSTR("posY"), (__bridge CFPropertyListRef)@(_posY), CFSTR(KC_PREF));
    CFPreferencesSetAppValue(CFSTR("size"), (__bridge CFPropertyListRef)@(_sc), CFSTR(KC_PREF));
    CFPreferencesAppSynchronize(CFSTR(KC_PREF));
    [self syncHandle];
    [self setNeedsDisplay];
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
    if (_bottomMode) return;   // 底部躺平模式：不溅墨点
    NSInteger n = 3 + arc4random_uniform(3);
    for (NSInteger i = 0; i < n; i++) {
        KCInk *k = [KCInk new];
        CGFloat ang = (CGFloat)(arc4random_uniform(628)) / 100.0;
        CGFloat dist = 2 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 13.0;
        k.p = CGPointMake(p.x + cosf(ang) * dist, p.y + sinf(ang) * dist * 0.8);
        k.r = 3.0 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 5.0;
        k.born = _now;
        k.hue = arc4random_uniform(100) < 68 ? 0 : 1;
        [_inks addObject:k];
    }
    if (_inks.count > 26) [_inks removeObjectsInRange:NSMakeRange(0, _inks.count - 26)];
}

- (void)tick:(CADisplayLink *)link {
    if (!_running) return;
    _now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime();
    _lastTick = _now;

    // 过期墨点
    NSMutableIndexSet *dead = nil;
    for (NSUInteger i = 0; i < _inks.count; i++) {
        if (_now - _inks[i].born > 1.15) {
            if (!dead) dead = [NSMutableIndexSet indexSet];
            [dead addIndex:i];
        }
    }
    if (dead) [_inks removeObjectsAtIndexes:dead];

    // 敲击动画
    if (_swingStart > 0) {
        CGFloat dur = 0.17;
        CGFloat t = (CGFloat)((_now - _swingStart) / dur);
        if (t > 1.0) t = 1.0;
        CGFloat e = 1.0 - powf(1.0 - t, 3.0);
        _tip = CGPointMake(_tipFrom.x + (_tipTo.x - _tipFrom.x) * e,
                           _tipFrom.y + (_tipTo.y - _tipFrom.y) * e);
        if (t >= 1.0) {
            [self splashAt:_tipTo];
            _bounce = 1.0;
            _swinging = NO;
            _swingStart = 0;
            _nextHit = _now + 0.55;
            if (_now >= _angryUntil) {
                NSInteger r = arc4random_uniform(100);
                if (r < 30) { _expr = 1; _exprUntil = _now + 0.22; }
            }
        }
    }

    // 打字节奏 → 发火（1.5 秒内 6 下；停手后 1.5 秒自动消）
    while (_taps.count && _now - [_taps.firstObject doubleValue] > 1.2) [_taps removeObjectAtIndex:0];
    if (_taps.count >= 7) _angryUntil = _now + 1.5;
    // 硬保险：不管发生什么，最后一次按键后 2 秒一定消
    if (_angryUntil > _lastTap + 2.0) _angryUntil = _lastTap + 2.0;

    BOOL bottom = _bottomMode;

    // 底部四脚猫：走动 / 坐 / 跳 / 踢腿
    if (bottom) {
        if (_idleAction == 0) {
            _walkPhase += 0.07;
            if (!(_now - _lastTap < 0.45)) {
                if (_walkDir == 0) _walkDir = 1;
                _walkX += _walkDir * 0.32;
                if (_walkX > 24) { _walkX = 24; _walkDir = -1; }
                if (_walkX < -24) { _walkX = -24; _walkDir = 1; }
            }
        }
        if (_now > _nextAction) {
            _nextAction = _now + 2.2 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 3.0;
            _idleAction = arc4random_uniform(3);
            _jumpT = 0;
        }
        if (_idleAction == 2) {
            _jumpT += 0.05;
            if (_jumpT >= 1.0) { _jumpT = 0; _idleAction = 0; }
        }
        BOOL fury = (_now < _angryUntil) && (_now - _lastTap < 2.0);
        for (NSInteger i = 0; i < 4; i++) {
            if (_legKick[i] > 0.001) _legKick[i] *= 0.80;
        }
        if (fury) {
            if (_now > _furyNext) {
                _furyNext = _now + 0.10;
                NSInteger idx = arc4random_uniform(4);
                _legKick[idx] = 1.0;
            }
        }
    }

    // 视线：打字时盯住按键，闲置时东张西望
    if (_now > _lookHold) {
        if (_now > _nextIdle) {
            _nextIdle = _now + 1.8 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 2.6;
            _idleLookX = ((CGFloat)(arc4random_uniform(200)) / 100.0) - 1.0;
            _idleLookY = ((CGFloat)(arc4random_uniform(200)) / 100.0) - 1.0;
            // 偶尔自己敲一下（只有很闲的时候）
            if (!bottom && arc4random_uniform(100) < 35 && !_swinging) {
                CGFloat top = _kbRect.origin.y + _kbRect.size.height * 0.50;
                CGFloat bottom = _kbRect.origin.y + _kbRect.size.height * 0.82;
                CGFloat cxm = CGRectGetMidX([self catRect]);
                CGFloat lx = MAX(_kbRect.origin.x + 30, cxm - 90);
                CGFloat rx = MIN(_kbRect.origin.x + _kbRect.size.width - 30, cxm + 90);
                _tipFrom = _tip;
                _tipTo = CGPointMake(lx + (CGFloat)(arc4random_uniform(1000)) / 1000.0 * (rx - lx),
                                     top + (CGFloat)(arc4random_uniform(1000)) / 1000.0 * (bottom - top));
                _swingStart = _now;
                _swinging = YES;
                _lookTX = MAX(-1.0, MIN(1.0, (_tipTo.x - cxm) / 150.0));
                _lookTY = 0.7;
            }
        }
        _lookTX = _idleLookX * 0.45;
        _lookTY = _idleLookY * 0.35;
    }

    _look += (_lookTX - _look) * 0.12;
    _lookY += (_lookTY - _lookY) * 0.12;

    if (_exprUntil > 0 && _now > _exprUntil) { _expr = 0; _exprUntil = 0; }
    if (_expr == 0 && _now >= _nextBlink) {
        _expr = 3;
        _exprUntil = _now + 0.12;
        _nextBlink = _now + 2.4 + (CGFloat)(arc4random_uniform(100)) / 100.0 * 2.2;
    }
    if (_bounce > 0) _bounce = MAX(0, _bounce - 0.12);

    [self setNeedsDisplay];
}

- (void)drawInk:(CGContextRef)c {
    for (KCInk *k in _inks) {
        if (k.hue == 1) CGContextSetRGBFillColor(c, 0.97, 0.60, 0.66, 1.0);
        else CGContextSetRGBFillColor(c, 0.95, 0.83, 0.16, 1.0);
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
    [p moveToPoint:CGPointMake(14, 26)];
    [p addQuadCurveToPoint:CGPointMake(19, 2) controlPoint:CGPointMake(12, 10)];
    [p addQuadCurveToPoint:CGPointMake(36, 18) controlPoint:CGPointMake(30, 5)];
    [p closePath];
    return p;
}
- (UIBezierPath *)earRight {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(86, 26)];
    [p addQuadCurveToPoint:CGPointMake(81, 2) controlPoint:CGPointMake(88, 10)];
    [p addQuadCurveToPoint:CGPointMake(64, 18) controlPoint:CGPointMake(70, 5)];
    [p closePath];
    return p;
}

- (void)drawKitty:(CGContextRef)c rect:(CGRect)r {
    // 设计空间 100x100，地面 y=100
    BOOL lying = (_now - _lastTap < 0.40);
    BOOL angry = (_now < _angryUntil) && (_now - _lastTap < 2.0);
    CGFloat walk = sinf((float)_walkPhase);
    CGFloat bob = (_idleAction == 2) ? -8.0 * sinf((float)(_jumpT * M_PI)) : walk * 1.2;
    if (_idleAction == 2) bob += -6.0 * fabs(sinf((float)(_jumpT * M_PI)));

    CGContextSaveGState(c);
    CGContextTranslateCTM(c, lying ? 0 : _walkX, bob);

    if (lying) {
        // ---------- 躺平：四个脚轮流踢 ----------
        // 尾巴
        UIBezierPath *tail = [UIBezierPath bezierPath];
        [tail moveToPoint:CGPointMake(16, 82)];
        [tail addQuadCurveToPoint:CGPointMake(2, 66) controlPoint:CGPointMake(4, 84)];
        tail.lineWidth = 7.0;
        tail.lineCapStyle = kCGLineCapRound;
        [[UIColor colorWithWhite:0.12 alpha:1] setStroke];
        [tail stroke];

        // 身体
        [[UIColor colorWithWhite:0.10 alpha:1] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(10, 66, 76, 26) cornerRadius:13] fill];

        // 四条腿（踢的时候伸长到按键）
        for (NSInteger i = 0; i < 4; i++) {
            CGFloat hx = 24 + i * 15.0;
            CGPoint hip = CGPointMake(hx, 70);
            CGPoint tip = CGPointMake(hx + (i - 1.5) * 2.0, 56);
            CGFloat k = _legKick[i];
            if (k > 0.01 && _tip.x > 0) {
                CGPoint tgt = CGPointMake((_tip.x - r.origin.x) / (r.size.width / 100.0),
                                          (_tip.y - r.origin.y) / (r.size.width / 100.0));
                tip = CGPointMake(hip.x + (tgt.x - hip.x) * k, hip.y + (tgt.y - hip.y) * k);
            }
            UIBezierPath *leg = [UIBezierPath bezierPath];
            [leg moveToPoint:hip];
            [leg addQuadCurveToPoint:tip controlPoint:CGPointMake((hip.x + tip.x) / 2 + 2, (hip.y + tip.y) / 2)];
            leg.lineWidth = 7.5;
            leg.lineCapStyle = kCGLineCapRound;
            [[UIColor colorWithWhite:0.10 alpha:1] setStroke];
            [leg stroke];
            [[UIColor colorWithWhite:0.10 alpha:1] setFill];
            [[UIBezierPath bezierPathWithArcCenter:tip radius:5.0 startAngle:0 endAngle:M_PI * 2 clockwise:YES] fill];
        }

        // 头（右侧）
        UIBezierPath *head = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(54, 40, 40, 38)];
        [[UIColor colorWithWhite:0.10 alpha:1] setFill];
        [head fill];
        UIBezierPath *eL = [UIBezierPath bezierPath];
        [eL moveToPoint:CGPointMake(60, 52)];
        [eL addLineToPoint:CGPointMake(64, 36)];
        [eL addLineToPoint:CGPointMake(74, 48)];
        [eL closePath];
        [eL fill];
        UIBezierPath *eR = [UIBezierPath bezierPath];
        [eR moveToPoint:CGPointMake(88, 52)];
        [eR addLineToPoint:CGPointMake(84, 36)];
        [eR addLineToPoint:CGPointMake(74, 48)];
        [eR closePath];
        [eR fill];

        // 眼睛（往上看键；发火时变凶）
        if (angry) {
            UIBezierPath *brow = [UIBezierPath bezierPath];
            brow.lineWidth = 4.0;
            brow.lineCapStyle = kCGLineCapRound;
            [[UIColor whiteColor] setStroke];
            [brow moveToPoint:CGPointMake(58, 48)];
            [brow addLineToPoint:CGPointMake(68, 54)];
            [brow moveToPoint:CGPointMake(90, 48)];
            [brow addLineToPoint:CGPointMake(80, 54)];
            [brow moveToPoint:CGPointMake(60, 60)];
            [brow addLineToPoint:CGPointMake(68, 56)];
            [brow moveToPoint:CGPointMake(88, 60)];
            [brow addLineToPoint:CGPointMake(80, 56)];
            [brow stroke];
        } else {
            CGContextSetRGBFillColor(c, 1, 1, 1, 1);
            CGContextFillEllipseInRect(c, CGRectMake(60, 50, 12, 14));
            CGContextFillEllipseInRect(c, CGRectMake(76, 50, 12, 14));
            CGContextSetRGBFillColor(c, 0.06, 0.06, 0.06, 1);
            CGContextFillEllipseInRect(c, CGRectMake(62, 48, 6, 7));
            CGContextFillEllipseInRect(c, CGRectMake(78, 48, 6, 7));
            CGContextSetRGBFillColor(c, 1, 1, 1, 0.9);
            CGContextFillEllipseInRect(c, CGRectMake(63, 46.5, 2.6, 2.6));
            CGContextFillEllipseInRect(c, CGRectMake(79, 46.5, 2.6, 2.6));
        }
        // 腮红
        CGContextSetRGBFillColor(c, 0.98, 0.55, 0.60, 0.45);
        CGContextFillEllipseInRect(c, CGRectMake(56, 62, 10, 6));
        CGContextFillEllipseInRect(c, CGRectMake(82, 62, 10, 6));
    } else {
        // ---------- 站立：走动 / 坐 / 跳 ----------
        CGFloat legSwing = walk * 3.0;
        // 尾巴
        UIBezierPath *tail = [UIBezierPath bezierPath];
        [tail moveToPoint:CGPointMake(76, 62)];
        [tail addQuadCurveToPoint:CGPointMake(92, 44) controlPoint:CGPointMake(94, 66)];
        tail.lineWidth = 7.0;
        tail.lineCapStyle = kCGLineCapRound;
        [[UIColor colorWithWhite:0.12 alpha:1] setStroke];
        [tail stroke];

        // 四条腿
        [[UIColor colorWithWhite:0.10 alpha:1] setFill];
        CGFloat lx[4] = { 34, 46, 58, 70 };
        for (NSInteger i = 0; i < 4; i++) {
            CGFloat off = ((i % 2) ? legSwing : -legSwing);
            CGRect legRect = CGRectMake(lx[i] - 4, 76, 8, 22 + off);
            [[UIBezierPath bezierPathWithRoundedRect:legRect cornerRadius:4] fill];
            CGContextFillEllipseInRect(c, CGRectMake(lx[i] - 6, 94 + off, 13, 7));
        }

        // 身体
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(26, 48, 54, 34) cornerRadius:17] fill];

        // 头（左侧）
        UIBezierPath *head = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 24, 42, 40)];
        [head fill];
        UIBezierPath *eL = [UIBezierPath bezierPath];
        [eL moveToPoint:CGPointMake(14, 34)];
        [eL addLineToPoint:CGPointMake(19, 16)];
        [eL addLineToPoint:CGPointMake(32, 30)];
        [eL closePath];
        [eL fill];
        UIBezierPath *eR = [UIBezierPath bezierPath];
        [eR moveToPoint:CGPointMake(46, 34)];
        [eR addLineToPoint:CGPointMake(41, 16)];
        [eR addLineToPoint:CGPointMake(30, 30)];
        [eR closePath];
        [eR fill];

        // 眼睛（跟着视线）
        CGFloat ex = _look * 4.0;
        CGFloat ey = _lookY * 3.0;
        if (angry) {
            UIBezierPath *brow = [UIBezierPath bezierPath];
            brow.lineWidth = 4.0;
            brow.lineCapStyle = kCGLineCapRound;
            [[UIColor whiteColor] setStroke];
            [brow moveToPoint:CGPointMake(14, 33)];
            [brow addLineToPoint:CGPointMake(25, 39)];
            [brow moveToPoint:CGPointMake(46, 33)];
            [brow addLineToPoint:CGPointMake(35, 39)];
            [brow moveToPoint:CGPointMake(16, 46)];
            [brow addLineToPoint:CGPointMake(25, 42)];
            [brow moveToPoint:CGPointMake(44, 46)];
            [brow addLineToPoint:CGPointMake(35, 42)];
            [brow stroke];
        } else {
            CGContextSetRGBFillColor(c, 1, 1, 1, 1);
            CGContextFillEllipseInRect(c, CGRectMake(17 + ex, 36 + ey, 13, 15));
            CGContextFillEllipseInRect(c, CGRectMake(31 + ex, 36 + ey, 13, 15));
            CGContextSetRGBFillColor(c, 0.06, 0.06, 0.06, 1);
            CGContextFillEllipseInRect(c, CGRectMake(20 + ex * 1.4, 39 + ey * 1.3, 6, 7));
            CGContextFillEllipseInRect(c, CGRectMake(34 + ex * 1.4, 39 + ey * 1.3, 6, 7));
            CGContextSetRGBFillColor(c, 1, 1, 1, 0.9);
            CGContextFillEllipseInRect(c, CGRectMake(21 + ex * 1.4, 37.5 + ey, 2.6, 2.6));
            CGContextFillEllipseInRect(c, CGRectMake(35 + ex * 1.4, 37.5 + ey, 2.6, 2.6));
        }
        // 腮红
        CGContextSetRGBFillColor(c, 0.98, 0.55, 0.60, 0.45);
        CGContextFillEllipseInRect(c, CGRectMake(13, 50, 10, 6));
        CGContextFillEllipseInRect(c, CGRectMake(37, 50, 10, 6));
    }

    if (angry) {
        CGFloat vx = lying ? 96 : 54;
        CGFloat vy = lying ? 30 : 12;
        CGFloat pulse = 0.85 + 0.15 * sinf((float)(_now * 18.0));
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, vx, vy);
        CGContextScaleCTM(c, pulse, pulse);
        [[UIColor colorWithRed:0.95 green:0.30 blue:0.30 alpha:0.95] setStroke];
        for (NSInteger k = 0; k < 4; k++) {
            CGContextSaveGState(c);
            CGContextRotateCTM(c, (CGFloat)(M_PI / 2.0 * k) + 0.78);
            UIBezierPath *v = [UIBezierPath bezierPath];
            v.lineWidth = 3.0;
            v.lineCapStyle = kCGLineCapRound;
            [v moveToPoint:CGPointMake(0, -7)];
            [v addQuadCurveToPoint:CGPointMake(0, -3) controlPoint:CGPointMake(4, -4.8)];
            [v stroke];
            CGContextRestoreGState(c);
        }
        CGContextRestoreGState(c);
    }

    CGContextRestoreGState(c);
}

- (void)drawCat:(CGContextRef)c rect:(CGRect)r {
    CGFloat bounce = 1.0 + _bounce * 0.05;
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, CGRectGetMidX(r), CGRectGetMaxY(r));
    CGContextScaleCTM(c, bounce, bounce);
    CGContextTranslateCTM(c, -CGRectGetMidX(r), -CGRectGetMaxY(r));

    CGFloat u = r.size.width / 100.0;
    CGContextTranslateCTM(c, r.origin.x, r.origin.y);
    CGContextScaleCTM(c, u, u);

    BOOL bottomMode = _bottomMode;
    if (bottomMode) {
        // ---- 地板 / 小广场 ----
        UIBezierPath *floorPath = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(-70, 97, 240, 10) cornerRadius:5];
        [[UIColor colorWithWhite:0.995 alpha:0.92] setFill];
        [floorPath fill];
        // 顶面亮线 + 底部暗边，做出一点厚度
        UIBezierPath *topLine = [UIBezierPath bezierPath];
        [topLine moveToPoint:CGPointMake(-66, 98)];
        [topLine addLineToPoint:CGPointMake(166, 98)];
        topLine.lineWidth = 1.2;
        [[UIColor colorWithWhite:1.0 alpha:0.95] setStroke];
        [topLine stroke];
        UIBezierPath *botLine = [UIBezierPath bezierPath];
        [botLine moveToPoint:CGPointMake(-66, 106)];
        [botLine addLineToPoint:CGPointMake(166, 106)];
        botLine.lineWidth = 1.2;
        [[UIColor colorWithWhite:0.72 alpha:0.55] setStroke];
        [botLine stroke];
        // 地面上的小圆点装饰
        CGContextSetRGBFillColor(c, 0.55, 0.55, 0.60, 0.28);
        for (NSInteger i = -4; i <= 8; i++) {
            CGContextFillEllipseInRect(c, CGRectMake(i * 26 + 4, 103, 2.2, 2.2));
        }

        // 猫脚下的软阴影
        CGContextSetRGBFillColor(c, 0, 0, 0, 0.18);
        CGContextFillEllipseInRect(c, CGRectMake(20, 95, 64, 7));

        [self drawKitty:c rect:r];
        CGContextRestoreGState(c);
        return;
    }

    BOOL angry = (_now < _angryUntil) && (_now - _lastTap < 2.0) && (_now - _lastTick < 0.6);
    CGFloat look = _look;
    CGFloat lookY = _lookY;
    BOOL armsUp = (_posY > _kbRect.size.height * 0.55);
    CGFloat sy = armsUp ? 18.0 : 84.0;

    // ---- 两只手 ----
    CGPoint shoulders[2] = { CGPointMake(34, sy), CGPointMake(66, sy) };
    CGPoint target = CGPointMake(50, sy + (armsUp ? -40 : 40));
    BOOL hasTarget = _swinging && (_tip.x > 0) && (_tip.y > 0);
    if (hasTarget) target = CGPointMake((_tip.x - r.origin.x) / u, (_tip.y - r.origin.y) / u);

    for (NSInteger i = 0; i < 2; i++) {
        CGPoint sh = shoulders[i];
        BOOL active = hasTarget && ((i == 0) == (target.x <= sh.x));
        CGPoint tp;
        if (active) tp = target;
        else tp = CGPointMake(sh.x + (i == 0 ? -1.5 : 1.5), sh.y + (armsUp ? -40.0 : 40.0));

        UIBezierPath *arm = [UIBezierPath bezierPath];
        [arm moveToPoint:sh];
        CGPoint ctrl = CGPointMake((sh.x + tp.x) * 0.5 + (tp.x > sh.x ? 6.0 : -6.0),
                                   (sh.y + tp.y) * 0.5 + (armsUp ? -3.0 : 3.0));
        [arm addQuadCurveToPoint:tp controlPoint:ctrl];
        arm.lineWidth = active ? 8.0 : 7.0;
        arm.lineCapStyle = kCGLineCapRound;
        [[UIColor colorWithWhite:0.10 alpha:1.0] setStroke];
        [arm stroke];

        [[UIColor colorWithWhite:0.10 alpha:1.0] setFill];
        [[UIBezierPath bezierPathWithArcCenter:tp radius:7.0 startAngle:0 endAngle:M_PI * 2 clockwise:YES] fill];
        for (NSInteger k = -1; k <= 1; k++) {
            CGPoint toe = CGPointMake(tp.x + k * 5.4, tp.y + (armsUp ? -6.8 : 6.8));
            [[UIBezierPath bezierPathWithArcCenter:toe radius:2.2 startAngle:0 endAngle:M_PI * 2 clockwise:YES] fill];
        }
    }

    // ---- 身下的软阴影 + 地面（让猫有"坐在某处"的感觉）----
    CGContextSetRGBFillColor(c, 0, 0, 0, 0.16);
    CGContextFillEllipseInRect(c, CGRectMake(10, 92, 80, 12));
    // 地面：一条很淡的横线，只在猫附近
    CGContextSetRGBFillColor(c, 0, 0, 0, 0.07);
    CGContextFillRect(c, CGRectMake(-40, 101, 180, 1.6));

    // ---- 头：按视线轻微转动（转向时略微压扁，像真的在转）----
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 50, 56);
    CGContextRotateCTM(c, (CGFloat)(look * 0.10));
    CGContextScaleCTM(c, 1.0 - fabs(look) * 0.07, 1.0);
    CGContextTranslateCTM(c, -50, -56);

    UIBezierPath *head = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 16, 84, 74)];
    CGContextSaveGState(c);
    CGContextAddPath(c, head.CGPath);
    CGContextClip(c);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSArray *cols = @[ (id)[UIColor colorWithWhite:0.36 alpha:1.0].CGColor,
                       (id)[UIColor colorWithWhite:0.20 alpha:1.0].CGColor,
                       (id)[UIColor colorWithWhite:0.04 alpha:1.0].CGColor ];
    CGFloat locs[3] = { 0.0, 0.45, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColors(space, (__bridge CFArrayRef)cols, locs);
    CGContextDrawRadialGradient(c, grad, CGPointMake(36, 34), 4, CGPointMake(46, 56), 74, 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(space);
    CGContextRestoreGState(c);

    // 耳朵（跟着转头偏移，远侧耳朵变小）
    CGFloat earShift = look * 4.0;
    CGFloat earScaleL = (look > 0.2) ? (1.0 - look * 0.25) : 1.0;
    CGFloat earScaleR = (look < -0.2) ? (1.0 + look * 0.25) : 1.0;
    UIBezierPath *earL = [UIBezierPath bezierPath];
    [earL moveToPoint:CGPointMake(50 - 37 * earScaleL + earShift, 30)];
    [earL addQuadCurveToPoint:CGPointMake(50 - 32 * earScaleL + earShift * 1.6, 3) controlPoint:CGPointMake(50 - 39 * earScaleL + earShift, 10)];
    [earL addQuadCurveToPoint:CGPointMake(50 - 13 * earScaleL + earShift, 20) controlPoint:CGPointMake(50 - 19 * earScaleL + earShift, 6)];
    [earL closePath];
    UIBezierPath *earR = [UIBezierPath bezierPath];
    [earR moveToPoint:CGPointMake(50 + 37 * earScaleR + earShift, 30)];
    [earR addQuadCurveToPoint:CGPointMake(50 + 32 * earScaleR + earShift * 1.6, 3) controlPoint:CGPointMake(50 + 39 * earScaleR + earShift, 10)];
    [earR addQuadCurveToPoint:CGPointMake(50 + 13 * earScaleR + earShift, 20) controlPoint:CGPointMake(50 + 19 * earScaleR + earShift, 6)];
    [earR closePath];
    [[UIColor colorWithWhite:0.12 alpha:1.0] setFill];
    [earL fill];
    [earR fill];
    CGContextSetRGBFillColor(c, 0.36, 0.28, 0.30, 0.5);
    UIBezierPath *inL = [UIBezierPath bezierPath];
    [inL moveToPoint:CGPointMake(50 - 33 * earScaleL + earShift, 25)];
    [inL addLineToPoint:CGPointMake(50 - 30 * earScaleL + earShift * 1.5, 9)];
    [inL addLineToPoint:CGPointMake(50 - 19 * earScaleL + earShift, 20)];
    [inL closePath];
    [inL fill];
    UIBezierPath *inR = [UIBezierPath bezierPath];
    [inR moveToPoint:CGPointMake(50 + 33 * earScaleR + earShift, 25)];
    [inR addLineToPoint:CGPointMake(50 + 30 * earScaleR + earShift * 1.5, 9)];
    [inR addLineToPoint:CGPointMake(50 + 19 * earScaleR + earShift, 20)];
    [inR closePath];
    [inR fill];

    // 高光
    CGContextSetRGBFillColor(c, 1, 1, 1, 0.10);
    CGContextFillEllipseInRect(c, CGRectMake(26, 26, 26, 14));

    // 腮红
    CGContextSetRGBFillColor(c, 0.98, 0.55, 0.60, 0.5);
    CGContextFillEllipseInRect(c, CGRectMake(14, 66, 17, 10));
    CGContextFillEllipseInRect(c, CGRectMake(69, 66, 17, 10));

    // 眼睛（左右随 look，上下随 lookY，往上/下看时压眼皮）
    CGFloat eyeShift = look * 6.0;
    CGFloat eyeShiftY = lookY * 4.0;
    CGFloat pupilShift = look * 3.5;
    CGFloat pupilShiftY = lookY * 3.0;

    if (angry) {
        UIBezierPath *brow = [UIBezierPath bezierPath];
        brow.lineWidth = 5.0;
        brow.lineCapStyle = kCGLineCapRound;
        [[UIColor whiteColor] setStroke];
        [brow moveToPoint:CGPointMake(24, 42)];
        [brow addLineToPoint:CGPointMake(42, 48)];
        [brow moveToPoint:CGPointMake(76, 42)];
        [brow addLineToPoint:CGPointMake(58, 48)];
        [brow moveToPoint:CGPointMake(26, 58)];
        [brow addLineToPoint:CGPointMake(41, 54)];
        [brow moveToPoint:CGPointMake(74, 58)];
        [brow addLineToPoint:CGPointMake(59, 54)];
        [brow stroke];
    } else if (_expr == 1) {
        UIBezierPath *eye = [UIBezierPath bezierPath];
        eye.lineWidth = 5.0;
        eye.lineCapStyle = kCGLineCapRound;
        [[UIColor whiteColor] setStroke];
        [eye moveToPoint:CGPointMake(26 + eyeShift, 56 + eyeShiftY)];
        [eye addQuadCurveToPoint:CGPointMake(42 + eyeShift, 56 + eyeShiftY) controlPoint:CGPointMake(34 + eyeShift, 42 + eyeShiftY)];
        [eye moveToPoint:CGPointMake(58 + eyeShift, 56 + eyeShiftY)];
        [eye addQuadCurveToPoint:CGPointMake(74 + eyeShift, 56 + eyeShiftY) controlPoint:CGPointMake(66 + eyeShift, 42 + eyeShiftY)];
        [eye stroke];
    } else if (_expr == 3) {
        UIBezierPath *eye = [UIBezierPath bezierPath];
        eye.lineWidth = 5.0;
        eye.lineCapStyle = kCGLineCapRound;
        [[UIColor whiteColor] setStroke];
        [eye moveToPoint:CGPointMake(25 + eyeShift, 52 + eyeShiftY)];
        [eye addLineToPoint:CGPointMake(41 + eyeShift, 52 + eyeShiftY)];
        [eye moveToPoint:CGPointMake(59 + eyeShift, 52 + eyeShiftY)];
        [eye addLineToPoint:CGPointMake(75 + eyeShift, 52 + eyeShiftY)];
        [eye stroke];
    } else {
        CGFloat farScale = 1.0 - MIN(0.55, fabs(look) * 0.5);
        CGFloat lw = 18.0 * (look > 0.25 ? farScale : 1.0);
        CGFloat rw = 18.0 * (look < -0.25 ? farScale : 1.0);
        CGFloat eh = 23.0;
        CGRect lEye = CGRectMake(34 - lw / 2 + eyeShift, 40 + eyeShiftY, lw, eh);
        CGRect rEye = CGRectMake(66 - rw / 2 + eyeShift, 40 + eyeShiftY, rw, eh);
        CGContextSetRGBFillColor(c, 1, 1, 1, 1);
        CGContextFillEllipseInRect(c, lEye);
        CGContextFillEllipseInRect(c, rEye);
        CGContextSetRGBFillColor(c, 0.06, 0.06, 0.06, 1);
        CGContextFillEllipseInRect(c, CGRectMake(36 - lw * 0.22 + pupilShift, 46 + eyeShiftY + pupilShiftY, 8, 9));
        CGContextFillEllipseInRect(c, CGRectMake(68 - rw * 0.22 + pupilShift, 46 + eyeShiftY + pupilShiftY, 8, 9));
        CGContextSetRGBFillColor(c, 1, 1, 1, 0.85);
        CGContextFillEllipseInRect(c, CGRectMake(38 - lw * 0.22 + pupilShift, 44 + eyeShiftY + pupilShiftY, 4, 4));
        CGContextFillEllipseInRect(c, CGRectMake(70 - rw * 0.22 + pupilShift, 44 + eyeShiftY + pupilShiftY, 4, 4));
        // 往上看/往下看时，眼皮压一点，像真的在仰头/低头
        if (lookY > 0.45) {
            CGContextSetRGBFillColor(c, 0.10, 0.10, 0.10, 1);
            CGContextFillRect(c, CGRectMake(lEye.origin.x - 2, lEye.origin.y - 2, lEye.size.width + 4, lEye.size.height * 0.34));
            CGContextFillRect(c, CGRectMake(rEye.origin.x - 2, rEye.origin.y - 2, rEye.size.width + 4, rEye.size.height * 0.34));
        } else if (lookY < -0.45) {
            CGContextSetRGBFillColor(c, 0.10, 0.10, 0.10, 1);
            CGContextFillRect(c, CGRectMake(lEye.origin.x - 2, lEye.origin.y + lEye.size.height * 0.66, lEye.size.width + 4, lEye.size.height * 0.40));
            CGContextFillRect(c, CGRectMake(rEye.origin.x - 2, rEye.origin.y + rEye.size.height * 0.66, rEye.size.width + 4, rEye.size.height * 0.40));
        }
    }

    // 鼻子 / 嘴
    CGContextSetRGBFillColor(c, 1, 1, 1, 0.9);
    CGContextFillEllipseInRect(c, CGRectMake(47.5, 66 + eyeShiftY * 0.4, 5, 4));
    if (angry) {
        UIBezierPath *mouth = [UIBezierPath bezierPath];
        mouth.lineWidth = 2.4;
        mouth.lineCapStyle = kCGLineCapRound;
        [mouth moveToPoint:CGPointMake(43, 76)];
        [mouth addLineToPoint:CGPointMake(50, 72)];
        [mouth addLineToPoint:CGPointMake(57, 76)];
        [[UIColor whiteColor] setStroke];
        [mouth stroke];
    }

    CGContextRestoreGState(c);   // 头旋转结束

    // 发火符号（💢）
    if (angry) {
        CGFloat pulse = 0.85 + 0.15 * sinf((float)(_now * 18.0));
        CGFloat vx = 84 + look * 6.0;
        CGFloat vy = 16;
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, vx, vy);
        CGContextScaleCTM(c, pulse, pulse);
        [[UIColor colorWithRed:0.95 green:0.32 blue:0.32 alpha:0.95] setStroke];
        for (NSInteger k = 0; k < 4; k++) {
            CGContextSaveGState(c);
            CGContextRotateCTM(c, (CGFloat)(M_PI / 2.0 * k) + 0.78);
            UIBezierPath *v = [UIBezierPath bezierPath];
            v.lineWidth = 3.2;
            v.lineCapStyle = kCGLineCapRound;
            [v moveToPoint:CGPointMake(0, -8)];
            [v addQuadCurveToPoint:CGPointMake(0, -3.5) controlPoint:CGPointMake(4.5, -5.5)];
            [v stroke];
            CGContextRestoreGState(c);
        }
        CGContextRestoreGState(c);
    }

    CGContextRestoreGState(c);
}

- (void)moveBy:(CGPoint)d {
    if (_kbRect.size.width < 10 || _kbRect.size.height < 10) return;
    _posXFrac = _posXFrac + d.x / MAX(1.0, _kbRect.size.width);
    _posY = _posY + d.y;
    CFPreferencesSetAppValue(CFSTR("posXFrac"), (__bridge CFPropertyListRef)@(_posXFrac), CFSTR(KC_PREF));
    CFPreferencesSetAppValue(CFSTR("posY"), (__bridge CFPropertyListRef)@(_posY), CFSTR(KC_PREF));
    CFPreferencesAppSynchronize(CFSTR(KC_PREF));
    [self clampPos];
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

    if (_userHidden) {
        CGRect cr0 = [self catRect];
        CGContextSetRGBFillColor(c, 0.30, 0.30, 0.30, 0.75);
        CGContextFillEllipseInRect(c, CGRectMake(CGRectGetMidX(cr0) - 7, CGRectGetMaxY(cr0) - 14, 14, 14));
        return;
    }

    if (_plaza) {
        // === 诊断层：红框 + 文字（确认 App 侧这层是否可见）===
        CGContextSetRGBStrokeColor(c, 1, 0, 0, 1);
        CGContextSetLineWidth(c, 3.0);
        CGContextStrokeRect(c, CGRectInset(self.bounds, 2, 2));
        CGContextSetRGBFillColor(c, 1, 0, 0, 0.9);
        CGContextFillRect(c, CGRectMake(0, self.bounds.size.height - 6, self.bounds.size.width, 6));
        NSString *dt = [NSString stringWithFormat:@"KC %s  plaza  h=%.0f  kbY=%.0f  sc=%.2f",
                        KC_VER, self.bounds.size.height, _kbRect.origin.y, _sc];
        [dt drawAtPoint:CGPointMake(8, 8)
         withAttributes:@{ NSFontAttributeName: [UIFont boldSystemFontOfSize:11],
                           NSForegroundColorAttributeName: [UIColor redColor] }];

        CGRect cr = [self catRect];
        // 广场
        CGFloat gy = CGRectGetMaxY(cr) + 2.0;
        CGFloat pw = self.bounds.size.width;
        UIBezierPath *floorPath = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(10, gy - 2, pw - 20, 12) cornerRadius:6];
        [[UIColor colorWithWhite:0.99 alpha:0.95] setFill];
        [floorPath fill];
        UIBezierPath *topLine = [UIBezierPath bezierPath];
        [topLine moveToPoint:CGPointMake(16, gy - 1)];
        [topLine addLineToPoint:CGPointMake(pw - 16, gy - 1)];
        topLine.lineWidth = 1.0;
        [[UIColor colorWithWhite:1.0 alpha:0.95] setStroke];
        [topLine stroke];
        CGContextSetRGBFillColor(c, 0, 0, 0, 0.16);
        CGContextFillEllipseInRect(c, CGRectMake(CGRectGetMidX(cr) - 30 * _sc / 0.46, gy - 4, 60 * _sc / 0.46, 7));
        [self drawKitty:c rect:cr];
        return;
    }

    if (_bottomMode && self.refKB) return;   // 键盘扩展里不画底部，交给 App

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
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLong:)];
        lp.minimumPressDuration = 0.8;
        [self addGestureRecognizer:lp];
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
- (void)onLong:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (gMenu) { KCHideMenu(); return; }
    KCShowMenu(self.superview, [self.cat catRect], self.cat);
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

static void __attribute__((unused)) KCAttach(void) {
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

    // 永远画在"屏幕最底部"那条：有空白就能看见，没有空白会被键盘自然盖住（无害）
    CGFloat screenH = UIScreen.mainScreen.bounds.size.height;
    BOOL plaza = YES;
    gView.plaza = plaza;
    if (plaza) {
        CGFloat bandH = MIN(180.0, MAX(120.0, screenH - CGRectGetMaxY(kbScreen) + 100.0));
        gWin.frame = CGRectMake(0, screenH - bandH, UIScreen.mainScreen.bounds.size.width, bandH);
        gView.frame = gWin.bounds;
        gView.kbRect = CGRectMake(0, 0, gWin.bounds.size.width, 1);
    } else {
        gWin.frame = UIScreen.mainScreen.bounds;
        gView.frame = gWin.bounds;
    }
    if (plaza) {
        [gView startAnim];
        [gView syncHandle];
        [gView setNeedsDisplay];
        gWin.hidden = NO;
    } else {
        [gView stopAnim];
        gWin.hidden = YES;
    }
    [gHud setNeedsDisplay];
}

#pragma mark - 长按面板

@interface KCMenuView : UIView
@property (nonatomic, weak) KeyCatView *cat;
@end

@implementation KCMenuView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
        self.layer.cornerRadius = 16;
        self.layer.masksToBounds = YES;
        BOOL hidden = self.cat ? [self.cat catHidden] : NO;
        NSArray *titles = @[ @"小", @"中", @"大", @"上", @"下", @"复位", hidden ? @"开启" : @"关闭" ];
        CGFloat w = frame.size.width / titles.count;
        for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            b.frame = CGRectMake(i * w, 0, w, frame.size.height);
            [b setTitle:titles[i] forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
            [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            b.tag = i;
            [b addTarget:self action:@selector(onBtn:) forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:b];
            if (i > 0) {
                UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(i * w, 8, 0.5, frame.size.height - 16)];
                sep.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
                [self addSubview:sep];
            }
        }
    }
    return self;
}

- (void)onBtn:(UIButton *)b {
    if (b.tag == 0) [self.cat setCatSize:0.48];
    else if (b.tag == 1) [self.cat setCatSize:0.62];
    else if (b.tag == 2) [self.cat setCatSize:0.85];
    else if (b.tag == 3) { KCModeSet(1); [self.cat moveTop]; }
    else if (b.tag == 4) { KCModeSet(0); [self.cat moveBottom]; }
    else if (b.tag == 5) [self.cat resetPos];
    else [self.cat setCatEnabled:[self.cat catHidden]];
    [self dismiss];
}

- (void)dismiss {
    [self removeFromSuperview];
    gMenu = nil;
}

@end

static void KCHideMenu(void) {
    if (gMenu) {
        [gMenu removeFromSuperview];
        gMenu = nil;
    }
}

static void KCShowMenu(UIView *host, CGRect catRect, KeyCatView *cat) {
    KCHideMenu();
    if (!host) return;
    CGFloat w = 322, h = 46;
    CGFloat x = MAX(8, MIN(host.bounds.size.width - w - 8, CGRectGetMidX(catRect) - w / 2));
    CGFloat y = catRect.origin.y - h - 10;
    if (y < 8) y = CGRectGetMaxY(catRect) + 10;
    if (y > host.bounds.size.height - h - 8) y = host.bounds.size.height - h - 8;
    KCMenuView *m = [[KCMenuView alloc] initWithFrame:CGRectMake(x, y, w, h)];
    m.cat = cat;
    [host addSubview:m];
    gMenu = m;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gMenu == m) [m dismiss];
    });
}

#pragma mark - 跟手（监听键盘上的每一次点击）


@interface KCTapProxy : NSObject
+ (instancetype)shared;
- (void)onTap:(UITapGestureRecognizer *)g;
- (void)onHold:(UILongPressGestureRecognizer *)g;
@end

@implementation KCTapProxy
+ (instancetype)shared {
    static KCTapProxy *obj = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ obj = [[KCTapProxy alloc] init]; });
    return obj;
}
- (void)onHold:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (!gView) return;
    if (gMenu) { KCHideMenu(); return; }
    KCShowMenu(gView.superview, [gView catRect], gView);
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

    BOOL hasHold = NO;
    for (UIGestureRecognizer *g2 in host.gestureRecognizers) {
        if ([g2 isKindOfClass:[UILongPressGestureRecognizer class]] && g2.name && [g2.name isEqualToString:@"keycatHold"]) hasHold = YES;
    }
    if (!hasHold) {
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:[KCTapProxy shared] action:@selector(onHold:)];
        hold.minimumPressDuration = 0.9;
        hold.cancelsTouchesInView = NO;
        hold.name = @"keycatHold";
        [host addGestureRecognizer:hold];
    }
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
        UIView *attach = host.window ? (UIView *)host.window : host;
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
        host.clipsToBounds = NO;
        attach.clipsToBounds = NO;
        if (gContainer.superview != attach) [attach addSubview:gContainer];
        [attach bringSubviewToFront:gContainer];
        gContainer.frame = attach.bounds;
        gView.refKB = host;
        gView.kbRect = [host convertRect:host.bounds toView:gContainer];
        gView.autoKB = NO;
        gHostName = [NSString stringWithFormat:@"ext:%@", NSStringFromClass([attach class])];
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

static void (*orig_viewDidLayoutSubviews)(id, SEL);
static void hook_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (orig_viewDidLayoutSubviews) orig_viewDidLayoutSubviews(self, _cmd);
    @try {
        if (gView && gView.superview) {
            if (gView.superview.frame.size.width > 10) {
                gView.kbRect = gView.superview.bounds;
            }
        } else {
            KCSetupInExtension((UIViewController *)self);
        }
    } @catch (NSException *e) { }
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
            @try {
                KCHide();
                KCModeSet(0);      // 收起键盘就回到"广场"默认
            } @catch (NSException *e) { }
        }];

        // 键盘扩展转发过来的点击（App 侧画广场时用）
        static int tapTok = 0;
        notify_register_dispatch("com.minis.keycat.tap", &tapTok, dispatch_get_main_queue(), ^(int t) {
            @try {
                if (!gView || !gView.plaza) return;
                CGPoint p = KCTapGet();
                [gView pokeLocalAt:p];
            } @catch (NSException *e) { }
        });
        // 上/下 切换
        static int modeTok = 0;
        notify_register_dispatch("com.minis.keycat.mode", &modeTok, dispatch_get_main_queue(), ^(int t) {
            @try {
                if (gKB.size.height > 10) KCApplyKeyboardFrame(gKB);
            } @catch (NSException *e) { }
        });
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
                MSHookMessageEx(cls, @selector(viewDidLayoutSubviews), (IMP)hook_viewDidLayoutSubviews, (IMP *)&orig_viewDidLayoutSubviews);
            }
            return;
        }
        KCModeSet(0);
        dispatch_async(dispatch_get_main_queue(), ^{ KCSetup(); });
    }
}
