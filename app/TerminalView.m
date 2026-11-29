//
//  TerminalView.m
//  iSH
//
//  Created by Theodore Dubois on 11/3/17.
//

#import "ScrollbarView.h"
#import "TerminalView.h"
#import "UserPreferences.h"
#import "UIApplication+OpenURL.h"
#import "NSObject+SaneKVO.h"

#import <QuartzCore/QuartzCore.h>

#include <math.h>

struct rowcol {
    int row;
    int col;
};

@interface WeakScriptMessageHandler : NSObject <WKScriptMessageHandler>
@property (weak) id <WKScriptMessageHandler> handler;
@end
@implementation WeakScriptMessageHandler
- (instancetype)initWithHandler:(id <WKScriptMessageHandler>)handler {
    if (self = [super init]) {
        self.handler = handler;
    }
    return self;
}
- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.handler userContentController:userContentController didReceiveScriptMessage:message];
}
@end

@interface TerminalView () <UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate>

@property (nonatomic) NSMutableArray<UIKeyCommand *> *keyCommands;
@property ScrollbarView *scrollbarView;
@property (nonatomic) BOOL terminalFocused;
@property (nonatomic) BOOL updatingTerminalScroll;
@property (nonatomic) UIPanGestureRecognizer *scrollPanRecognizer;
@property (nonatomic) CGFloat scrollPanStartOffset;
@property (nonatomic) CGFloat scrollPanLastTranslation;
@property (nonatomic) CGFloat scrollDecelerationVelocity;
@property (nonatomic) CADisplayLink *scrollDecelerationLink;
// Alternate screen scroll coalescing: a drag there becomes cursor keys, so the
// deltas are summed and handed to the page once per runloop turn.
@property (nonatomic) CGFloat pendingScrollGestureDelta;
// Where the finger is, so the page can report a wheel at that cell.
@property (nonatomic) CGPoint pendingScrollGesturePoint;
@property (nonatomic) BOOL scrollGestureFlushScheduled;
// Selection handles: after a long press picks a word, these let the range be
// adjusted with the finger lifted, which is what makes copying practical.
@property (nonatomic) UIView *selectionStartHandle;
@property (nonatomic) UIView *selectionEndHandle;
// Scroll coalescing: UIScrollView can fire -scrollViewDidScroll several times
// per frame, and each call used to cost a full JS evaluation with a formatted
// string. Keep the newest offset and flush it once per runloop turn instead.
@property (nonatomic) CGFloat pendingScrollOffset;
@property (nonatomic) BOOL pendingScrollOffsetValid;
@property (nonatomic) BOOL scrollFlushScheduled;
@property UIEditMenuInteraction *terminalEditMenu API_AVAILABLE(ios(16.0));

@property (nullable) NSString *markedText;
@property (nullable) NSString *selectedText;
@property UITextRange *markedRange;
@property UITextRange *selectedRange;

@property struct rowcol floatingCursor;
@property CGSize floatingCursorSensitivity;
@property CGSize actualFloatingCursorSensitivity;

@end

@implementation TerminalView
@synthesize inputDelegate;
@synthesize tokenizer;
@synthesize canBecomeFirstResponder;

- (void)awakeFromNib {
    [super awakeFromNib];
    self.inputAssistantItem.leadingBarButtonGroups = @[];
    self.inputAssistantItem.trailingBarButtonGroups = @[];

    ScrollbarView *scrollbarView = self.scrollbarView = [[ScrollbarView alloc] initWithFrame:self.bounds];
    scrollbarView.delegate = self;
    scrollbarView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scrollbarView.bounces = NO;
    scrollbarView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.clipsToBounds = YES;
    [self addSubview:scrollbarView];

    // WebKit claims the touch sequence for its own recognisers, so the scroll
    // view's built-in pan never begins: dragging the terminal body did nothing
    // and only the thin indicator could be scrubbed. Drive the scroll view from
    // our own pan instead, and let it run alongside WebKit's recognisers.
    scrollbarView.panGestureRecognizer.enabled = NO;
    UIPanGestureRecognizer *scrollPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleTerminalPan:)];
    scrollPan.delegate = self;
    scrollPan.maximumNumberOfTouches = 1;
    scrollPan.cancelsTouchesInView = NO;
    scrollPan.delaysTouchesBegan = NO;
    [self addGestureRecognizer:scrollPan];
    self.scrollPanRecognizer = scrollPan;

#if USE_XTERM_RENDERER
    UILongPressGestureRecognizer *selectionGesture = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(selectTerminalText:)];
    selectionGesture.delegate = self;
    selectionGesture.cancelsTouchesInView = NO;
    [self addGestureRecognizer:selectionGesture];
    if (@available(iOS 16.0, *)) {
        self.terminalEditMenu = [[UIEditMenuInteraction alloc] initWithDelegate:self];
        [self addInteraction:self.terminalEditMenu];
    }
    [self installSelectionHandles];
#endif

    UserPreferences *prefs = UserPreferences.shared;
    [prefs observe:@[@"capsLockMapping", @"optionMapping", @"backtickMapEscape", @"overrideControlSpace"]
           options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_keyCommands = nil;
        });
    }];
    [prefs observe:@[@"colorScheme", @"fontFamily", @"fontSize", @"theme", @"cursorStyle", @"blinkCursor", @"wordSelection"]
           options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _updateStyle];
        });
    }];

    self.markedRange = [UITextRange new];
    self.selectedRange = [UITextRange new];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self
               selector:@selector(applicationDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:UIApplication.sharedApplication];
    [center addObserver:self
               selector:@selector(applicationWillResignActive:)
                   name:UIApplicationWillResignActiveNotification
                 object:UIApplication.sharedApplication];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.scrollDecelerationLink invalidate];
    self.terminal = nil;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // The view now runs edge to edge, but the text must stay clear of the
    // notch. The bottom is left to run to the edge so the grid is not floating
    // above the home indicator.
    UIEdgeInsets insets = self.safeAreaInsets;
    UIEdgeInsets textInsets = UIEdgeInsetsMake(insets.top, insets.left, 0, insets.right);
    self.scrollbarView.frame = UIEdgeInsetsInsetRect(self.bounds, textInsets);
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self setNeedsLayout];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if (object == _terminal) {
        if (_terminal.loaded) {
            [self installTerminalView];
            [self _updateStyle];
        }
    }
}

static NSString *const HANDLERS[] = {@"syncFocus", @"focus", @"newScrollHeight", @"newScrollTop", @"openLink", @"setClipboard", @"selectionChanged", @"selectionEndpoints"};

- (void)setTerminal:(Terminal *)terminal {
    if (_terminal) {
        [_terminal removeObserver:self forKeyPath:@"loaded"];
        [self uninstallTerminalView];
    }

    _terminal = terminal;
    self.selectedText = nil;
    if (_terminal == nil)
        return;
    [self _updateStyle];
    [_terminal addObserver:self forKeyPath:@"loaded" options:NSKeyValueObservingOptionInitial context:nil];
    [self installTerminalView];
}

- (void)installTerminalView {
    UIView *superview = self.terminal.webView.superview;
    if (superview != nil) {
        NSAssert(superview == self.scrollbarView, @"installing terminal that is already installed elsewhere");
        return;
    }

    WKWebView *webView = _terminal.webView;
    if (_terminal.loaded)
        _terminal.enableVoiceOverAnnounce = YES;
    webView.scrollView.scrollEnabled = NO;
    webView.scrollView.delaysContentTouches = NO;
    webView.scrollView.canCancelContentTouches = NO;
    webView.scrollView.panGestureRecognizer.enabled = NO;
    // Keep the page viewport identical to the view frame: WebKit otherwise
    // insets the page for the safe area, so the script's idea of the visible
    // height disagreed with UIKit's and the scrollback landed off by that inset.
    webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    webView.scrollView.contentInset = UIEdgeInsetsZero;
    id <WKScriptMessageHandler> handler = [[WeakScriptMessageHandler alloc] initWithHandler:self];
    for (int i = 0; i < sizeof(HANDLERS)/sizeof(HANDLERS[0]); i++) {
        [webView.configuration.userContentController addScriptMessageHandler:handler name:HANDLERS[i]];
    }
    webView.frame = self.bounds;
    self.opaque = webView.opaque = NO;
    webView.backgroundColor = UIColor.clearColor;
    webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    self.scrollbarView.contentView = webView;
    [self.scrollbarView addSubview:webView];
}

- (void)uninstallTerminalView {
    // remove old terminal
    UIView *superview = _terminal.webView.superview;
    if (superview != self.scrollbarView) {
        NSAssert(superview == nil, @"uninstalling terminal that is installed elsewhere");
        return;
    }

    [_terminal.webView removeFromSuperview];
    self.scrollbarView.contentView = nil;
    for (int i = 0; i < sizeof(HANDLERS)/sizeof(HANDLERS[0]); i++) {
        [_terminal.webView.configuration.userContentController removeScriptMessageHandlerForName:HANDLERS[i]];
    }
    _terminal.enableVoiceOverAnnounce = NO;
}

#pragma mark Styling

- (void)_updateStyle {
    NSAssert(NSThread.isMainThread, @"This method needs to be called on the main thread");
    UserPreferences *prefs = [UserPreferences shared];
    Palette *palette = prefs.palette;
    if (self.overrideAppearance != OverrideAppearanceNone) {
        palette = self.overrideAppearance == OverrideAppearanceLight ? prefs.theme.lightPalette : prefs.theme.darkPalette;
    }
    UIColor *backgroundColor = [[UIColor alloc] ish_initWithHexString:palette.backgroundColor];
    self.backgroundColor = backgroundColor;
    self.scrollbarView.backgroundColor = backgroundColor;
    if (_overrideFontSize == prefs.fontSize.doubleValue)
        _overrideFontSize = 0;
    NSMutableDictionary<NSString *, id> *themeInfo = [@{
        @"fontFamily": prefs.fontFamily,
        @"fontSize": @(self.effectiveFontSize),
        @"foregroundColor": palette.foregroundColor,
        @"backgroundColor": palette.backgroundColor,
        @"cursorColor": palette.cursorColor ?: palette.foregroundColor,
        @"blinkCursor": @(prefs.blinkCursor),
        @"wordSelection": @(prefs.wordSelection),
        @"cursorShape": prefs.htermCursorShape,
    } mutableCopy];
    if (palette.colorPaletteOverrides) {
        themeInfo[@"colorPaletteOverrides"] = palette.colorPaletteOverrides;
    }
    NSString *json = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:themeInfo options:0 error:nil] encoding:NSUTF8StringEncoding];
    self.terminal.bootstrapStyleJSON = json;
    if (!self.terminal.loaded)
        return;
    [self.terminal.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.updateStyle(%@)", json] completionHandler:^(id result, NSError *error){
        [self updateFloatingCursorSensitivity];
    }];
}

- (void)setOverrideFontSize:(CGFloat)overrideFontSize {
    _overrideFontSize = overrideFontSize;
    [self _updateStyle];
}

- (void)setOverrideAppearance:(enum OverrideAppearance)overrideAppearance {
    _overrideAppearance = overrideAppearance;
    [self _updateStyle];
}

- (CGFloat)effectiveFontSize {
    if (self.overrideFontSize != 0)
        return self.overrideFontSize;
    return UserPreferences.shared.fontSize.doubleValue;
}

#pragma mark Focus and scrolling

- (BOOL)terminalShouldRenderFocused {
    if (self.window == nil)
        return NO;
    if (@available(iOS 13.0, *))
        return self.window.windowScene.activationState == UISceneActivationStateForegroundActive;
    return UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

- (void)syncTerminalRenderFocus {
    self.terminalFocused = self.terminalShouldRenderFocused;
}

- (void)setTerminalFocused:(BOOL)terminalFocused {
    _terminalFocused = terminalFocused;
    NSString *script = terminalFocused ? @"exports.setFocused(true)" : @"exports.setFocused(false)";
    [self.terminal.webView evaluateJavaScript:script completionHandler:nil];
}

- (BOOL)becomeFirstResponder {
    [self syncTerminalRenderFocus];
    [self reloadInputViews];
    return [super becomeFirstResponder];
}
- (BOOL)resignFirstResponder {
    [self syncTerminalRenderFocus];
    return [super resignFirstResponder];
}
- (void)windowDidBecomeKey:(NSNotification *)notif {
    [self syncTerminalRenderFocus];
}
- (void)windowDidResignKey:(NSNotification *)notif {
    [self syncTerminalRenderFocus];
}
- (void)applicationDidBecomeActive:(NSNotification *)notif {
    [self syncTerminalRenderFocus];
}
- (void)applicationWillResignActive:(NSNotification *)notif {
    self.terminalFocused = NO;
}

- (IBAction)loseFocus:(id)sender {
    [self resignFirstResponder];
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (self.window != nil) {
        [center removeObserver:self
                          name:UIWindowDidBecomeKeyNotification
                        object:self.window];
        [center removeObserver:self
                          name:UIWindowDidResignKeyNotification
                        object:self.window];
    }
    if (newWindow != nil) {
        [center addObserver:self
                   selector:@selector(windowDidBecomeKey:)
                       name:UIWindowDidBecomeKeyNotification
                     object:newWindow];
        [center addObserver:self
                   selector:@selector(windowDidResignKey:)
                       name:UIWindowDidResignKeyNotification
                     object:newWindow];
    }
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"syncFocus"]) {
        [self syncTerminalRenderFocus];
    } else if ([message.name isEqualToString:@"focus"]) {
        if (!self.isFirstResponder) {
            [self becomeFirstResponder];
        }
    } else if ([message.name isEqualToString:@"newScrollHeight"]) {
        if (![message.body isKindOfClass:NSNumber.class])
            return;
        // The script reports the scrollback height in points (baseY * cell
        // height), i.e. the largest offset it can honour. UIKit adds its own
        // viewport height so the maximum offset lands exactly on the last line
        // instead of stopping short or leaving a dead zone past the bottom.
        CGFloat scrollbackHeight = [message.body doubleValue];
        if (!isfinite(scrollbackHeight) || scrollbackHeight < 0)
            return;
        self.updatingTerminalScroll = YES;
        self.scrollbarView.contentSize = CGSizeMake(0, scrollbackHeight + self.scrollbarView.bounds.size.height);
        self.updatingTerminalScroll = NO;
    } else if ([message.name isEqualToString:@"newScrollTop"]) {
        if (![message.body isKindOfClass:NSNumber.class])
            return;
        CGFloat newOffset = [message.body doubleValue];
        if (!isfinite(newOffset) || newOffset < 0)
            return;
        newOffset = MIN(newOffset, MAX(0, self.scrollbarView.contentSize.height - self.scrollbarView.bounds.size.height));
        if (self.scrollbarView.contentOffset.y == newOffset)
            return;
        self.updatingTerminalScroll = YES;
        [self.scrollbarView setContentOffset:CGPointMake(0, newOffset) animated:NO];
        self.updatingTerminalScroll = NO;
    } else if ([message.name isEqualToString:@"openLink"]) {
        if ([message.body isKindOfClass:NSString.class])
            [UIApplication openURL:message.body];
    } else if ([message.name isEqualToString:@"setClipboard"]) {
        // OSC 52 from the guest: the page decoded the base64 payload; the
        // string (possibly empty, which clears) becomes the pasteboard.
        if ([message.body isKindOfClass:NSString.class])
            UIPasteboard.generalPasteboard.string = message.body;
    } else if ([message.name isEqualToString:@"selectionChanged"]) {
        if ([message.body isKindOfClass:NSString.class])
            self.selectedText = message.body;
    } else if ([message.name isEqualToString:@"selectionEndpoints"]) {
        [self updateSelectionHandlesWithEndpoints:message.body];
    }
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    // Terminal output updates the indicator, not the user's scroll position.
    if (self.updatingTerminalScroll)
        return;
    self.pendingScrollOffset = scrollView.contentOffset.y;
    self.pendingScrollOffsetValid = YES;
    if (self.scrollFlushScheduled)
        return;
    self.scrollFlushScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.scrollFlushScheduled = NO;
        [self flushPendingScrollOffset];
    });
}

- (void)flushPendingScrollOffset {
    if (!self.pendingScrollOffsetValid)
        return;
    self.pendingScrollOffsetValid = NO;
    WKWebView *webView = self.terminal.webView;
    if (webView == nil)
        return;
    NSNumber *offset = @(self.pendingScrollOffset);
    if (@available(iOS 14.0, *)) {
        // Pass the value as an argument instead of interpolating it into a
        // script string: no per-frame string formatting and no re-parse.
        [webView callAsyncJavaScript:@"return exports.newScrollTop(offset);"
                           arguments:@{@"offset": offset}
                             inFrame:nil
                      inContentWorld:WKContentWorld.pageWorld
                   completionHandler:nil];
    } else {
        [webView evaluateJavaScript:[NSString stringWithFormat:@"exports.newScrollTop(%f)", offset.doubleValue]
                  completionHandler:nil];
    }
}

#pragma mark Scroll gestures

- (CGFloat)maximumScrollOffset {
    return MAX(0, self.scrollbarView.contentSize.height - self.scrollbarView.bounds.size.height);
}

- (void)handleTerminalPan:(UIPanGestureRecognizer *)pan {
    UIScrollView *scrollView = self.scrollbarView;
    if (!self.terminal.loaded || !scrollView.scrollEnabled)
        return;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            [self stopScrollDeceleration];
            [self hideSelectionHandles];
            self.scrollPanStartOffset = scrollView.contentOffset.y;
            self.scrollPanLastTranslation = 0;
            break;
        case UIGestureRecognizerStateChanged: {
            CGPoint translation = [pan translationInView:self];
            if (self.terminal.alternateScreen) {
                // Nothing to scroll: the alternate screen keeps no scrollback.
                // Feed the drag to the application as cursor keys instead, the
                // way a terminal's wheel is expected to work inside a TUI.
                [self sendScrollGesture:translation.y - self.scrollPanLastTranslation
                               atPoint:[pan locationInView:self.terminal.webView]];
                self.scrollPanLastTranslation = translation.y;
                break;
            }
            CGFloat maxOffset = [self maximumScrollOffset];
            CGFloat offset = self.scrollPanStartOffset - translation.y;
            offset = MAX(0, MIN(maxOffset, offset));
            if (scrollView.contentOffset.y != offset)
                scrollView.contentOffset = CGPointMake(0, offset);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            // Momentum would keep pushing keys into the application after the
            // finger is gone, so the alternate screen stops dead.
            if (self.terminal.alternateScreen) {
                self.scrollPanLastTranslation = 0;
                break;
            }
            [self startScrollDecelerationWithVelocity:-[pan velocityInView:self].y];
            break;
        default:
            break;
    }
}

- (void)sendScrollGesture:(CGFloat)delta atPoint:(CGPoint)point {
    if (!isfinite(delta) || delta == 0)
        return;
    self.pendingScrollGestureDelta += delta;
    self.pendingScrollGesturePoint = point;
    if (self.scrollGestureFlushScheduled)
        return;
    self.scrollGestureFlushScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.scrollGestureFlushScheduled = NO;
        CGFloat pending = self.pendingScrollGestureDelta;
        CGPoint location = self.pendingScrollGesturePoint;
        self.pendingScrollGestureDelta = 0;
        if (pending == 0)
            return;
        [self callBridge:@"return exports.scrollGesture(deltaY, x, y);"
               arguments:@{@"deltaY": @(pending), @"x": @(location.x), @"y": @(location.y)}];
    });
}

// Runs a statement body in the page with the given values bound as variables.
- (void)callBridge:(NSString *)body arguments:(NSDictionary<NSString *, id> *)arguments {
    WKWebView *webView = self.terminal.webView;
    if (webView == nil)
        return;
    [webView callAsyncJavaScript:body
                       arguments:arguments
                         inFrame:nil
                  inContentWorld:WKContentWorld.pageWorld
               completionHandler:nil];
}

- (void)startScrollDecelerationWithVelocity:(CGFloat)velocity {
    [self stopScrollDeceleration];
    if (fabs(velocity) < 80)
        return;
    self.scrollDecelerationVelocity = velocity;
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(stepScrollDeceleration:)];
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    self.scrollDecelerationLink = link;
}

- (void)stepScrollDeceleration:(CADisplayLink *)link {
    NSTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (!(dt > 0) || dt > 0.1)
        dt = 1.0 / 60.0;
    // UIScrollView's normal deceleration curve: v(t) = v0 * 0.998^(t in ms).
    self.scrollDecelerationVelocity *= pow(0.998, dt * 1000.0);
    CGFloat maxOffset = [self maximumScrollOffset];
    CGFloat offset = self.scrollbarView.contentOffset.y + self.scrollDecelerationVelocity * dt;
    if (fabs(self.scrollDecelerationVelocity) < 8 || offset <= 0 || offset >= maxOffset) {
        offset = MAX(0, MIN(maxOffset, offset));
        self.scrollbarView.contentOffset = CGPointMake(0, offset);
        [self stopScrollDeceleration];
        return;
    }
    self.scrollbarView.contentOffset = CGPointMake(0, offset);
}

- (void)stopScrollDeceleration {
    [self.scrollDecelerationLink invalidate];
    self.scrollDecelerationLink = nil;
    self.scrollDecelerationVelocity = 0;
}

#pragma mark UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // WebKit's touch-events recogniser claims every touch sequence inside the
    // web view. Without simultaneous recognition neither the scroll pan nor the
    // selection long press ever leaves the Possible state.
    return YES;
}

- (void)setKeyboardAppearance:(UIKeyboardAppearance)keyboardAppearance {
    BOOL needsFirstResponderDance = self.isFirstResponder && _keyboardAppearance != keyboardAppearance;
    if (needsFirstResponderDance) {
        [self resignFirstResponder];
    }
    _keyboardAppearance = keyboardAppearance;
    if (needsFirstResponderDance) {
        [self becomeFirstResponder];
    }
    if (keyboardAppearance == UIKeyboardAppearanceLight) {
        self.scrollbarView.indicatorStyle = UIScrollViewIndicatorStyleBlack;
    } else {
        self.scrollbarView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    }
}

#pragma mark Keyboard Input

// implementing these makes a keyboard pop up when this view is first responder

- (void)insertText:(NSString *)text {
    self.markedText = nil;

    if (self.controlKey.highlighted)
        self.controlKey.selected = YES;
    if (self.controlKey.selected) {
        if (!self.controlKey.highlighted)
            self.controlKey.selected = NO;
        if (text.length == 1)
            return [self insertControlChar:[text characterAtIndex:0]];
    }

    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    [self.terminal sendInput:data];
}

- (void)insertControlChar:(char)ch {
    if (strchr(controlKeys, ch) != NULL) {
        if (ch == ' ') ch = '\0';
        if (ch == '2') ch = '@';
        if (ch == '6') ch = '^';
        if (ch != '\0')
            ch = toupper(ch) ^ 0x40;
        [self.terminal sendInput:[NSData dataWithBytes:&ch length:1]];
    }
}

- (void)deleteBackward {
    [self insertText:@"\x7f"];
}

- (BOOL)hasText {
    return YES; // it's always ok to send a "delete"
}

#pragma mark IME Input and Selection

- (void)setMarkedText:(nullable NSString *)markedText selectedRange:(NSRange)selectedRange {
    self.markedText = markedText;
}

- (void)unmarkText {
    [self insertText:self.markedText];
}

- (UITextRange *)markedTextRange {
    if (self.markedText != nil)
        return self.markedRange;
    return nil;
}

// The only reason to have this selected range is to prevent the "speak selection" context action from failing to get the current selection and falling back on calling copy:. It doesn't even have to work, it seems...

- (UITextRange *)selectedTextRange {
    return self.selectedRange;
}

- (NSString *)textInRange:(UITextRange *)range {
    if (range == self.markedRange)
        return self.markedText;
    if (range == self.selectedRange)
        return @"";
    return nil;
}

- (id)insertDictationResultPlaceholder {
    return @"";
}
- (void)removeDictationResultPlaceholder:(id)placeholder willInsertResult:(BOOL)willInsertResult {
}

#pragma mark Keyboard Actions

- (void)paste:(id)sender {
    NSString *string = UIPasteboard.generalPasteboard.string;
    if (string) {
        [self insertText:string];
    }
}

- (void)copy:(id)sender {
    [self.terminal.webView evaluateJavaScript:@"exports.copy()" completionHandler:^(id result, NSError *error) {
        if (error == nil && [result isKindOfClass:NSString.class] && [result length] > 0) {
            UIPasteboard.generalPasteboard.string = result;
            [self clearTerminalSelection];
        }
    }];
}

- (void)clearTerminalSelection {
    self.selectedText = nil;
    [self hideSelectionHandles];
    [self callBridge:@"exports.clearSelection?.();" arguments:@{}];
}

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
#if USE_XTERM_RENDERER
    if (action == @selector(copy:))
        return self.selectedText.length > 0;
    if (action == @selector(selectAll:))
        return self.terminal.loaded;
#endif
    return [super canPerformAction:action withSender:sender];
}

- (void)selectAll:(id)sender {
    [self.terminal.webView evaluateJavaScript:@"exports.selectAll?.()" completionHandler:nil];
}

- (void)selectTerminalText:(UILongPressGestureRecognizer *)gesture {
    if (!self.terminal.loaded)
        return;
    CGPoint point = [gesture locationInView:self.terminal.webView];
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
        self.scrollbarView.scrollEnabled = NO;
        if (gesture.state == UIGestureRecognizerStateBegan) {
            [self callBridge:@"exports.beginSelection(x, y);" arguments:@{@"x": @(point.x), @"y": @(point.y)}];
        } else {
            [self callBridge:@"exports.extendSelection(x, y);" arguments:@{@"x": @(point.x), @"y": @(point.y)}];
        }
    } else if (gesture.state == UIGestureRecognizerStateEnded) {
        self.scrollbarView.scrollEnabled = YES;
        // The page reports the selection endpoints, which brings up the drag
        // handles; without a selection there is nothing to offer.
        if (self.selectedText.length > 0)
            [self presentTerminalEditMenuAtPoint:[gesture locationInView:self]];
        else
            [self becomeFirstResponder];
    } else if (gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed) {
        self.scrollbarView.scrollEnabled = YES;
        [self hideSelectionHandles];
    }
}

- (void)presentTerminalEditMenuAtPoint:(CGPoint)point {
    [self becomeFirstResponder];
    if (@available(iOS 16.0, *)) {
        [self.terminalEditMenu presentEditMenuWithConfiguration:[UIEditMenuConfiguration configurationWithIdentifier:nil sourcePoint:point]];
    } else {
        [UIMenuController.sharedMenuController showMenuFromView:self rect:CGRectMake(point.x, point.y, 1, 1)];
    }
}

#pragma mark Selection handles

static const CGFloat SelectionHandleSize = 44;
static const CGFloat SelectionHandleDotSize = 22;

- (void)installSelectionHandles {
    self.selectionStartHandle = [self newSelectionHandle];
    self.selectionEndHandle = [self newSelectionHandle];
    // The scroll view moves its subviews by shifting its bounds, so a handle
    // parked inside it would drift with the scrollback. Keep them here instead,
    // above the scroll view, where their frames mean what they say.
    [self addSubview:self.selectionStartHandle];
    [self addSubview:self.selectionEndHandle];
}

- (UIView *)newSelectionHandle {
    UIView *handle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, SelectionHandleSize, SelectionHandleSize)];
    handle.hidden = YES;
    handle.isAccessibilityElement = NO;
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake((SelectionHandleSize - SelectionHandleDotSize) / 2,
                                                          (SelectionHandleSize - SelectionHandleDotSize) / 2,
                                                          SelectionHandleDotSize, SelectionHandleDotSize)];
    dot.userInteractionEnabled = NO;
    dot.backgroundColor = UIColor.systemBlueColor;
    dot.layer.cornerRadius = SelectionHandleDotSize / 2;
    dot.layer.borderWidth = 2;
    dot.layer.borderColor = UIColor.whiteColor.CGColor;
    [handle addSubview:dot];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSelectionHandlePan:)];
    pan.maximumNumberOfTouches = 1;
    [handle addGestureRecognizer:pan];
    return handle;
}

- (void)hideSelectionHandles {
    self.selectionStartHandle.hidden = YES;
    self.selectionEndHandle.hidden = YES;
}

- (void)updateSelectionHandlesWithEndpoints:(id)body {
    if (![body isKindOfClass:NSArray.class] || [body count] < 6) {
        [self hideSelectionHandles];
        return;
    }
    NSArray *values = body;
    WKWebView *webView = self.terminal.webView;
    for (id value in values) {
        if (![value isKindOfClass:NSNumber.class] || webView == nil) {
            [self hideSelectionHandles];
            return;
        }
    }
    CGPoint start = [self convertPoint:CGPointMake([values[0] doubleValue], [values[1] doubleValue])
                              fromView:webView];
    CGPoint end = [self convertPoint:CGPointMake([values[2] doubleValue], [values[3] doubleValue])
                            fromView:webView];
    // Keep the whole handle inside the view so it stays grabbable on the first
    // and last row.
    CGFloat inset = SelectionHandleSize / 2;
    CGRect limits = self.bounds;
    start.x = MAX(inset, MIN(CGRectGetMaxX(limits) - inset, start.x));
    start.y = MAX(inset, MIN(CGRectGetMaxY(limits) - inset, start.y));
    end.x = MAX(inset, MIN(CGRectGetMaxX(limits) - inset, end.x));
    end.y = MAX(inset, MIN(CGRectGetMaxY(limits) - inset, end.y));
    self.selectionStartHandle.center = start;
    self.selectionEndHandle.center = end;
    self.selectionStartHandle.hidden = ![values[4] boolValue];
    self.selectionEndHandle.hidden = ![values[5] boolValue];
}

- (void)handleSelectionHandlePan:(UIPanGestureRecognizer *)pan {
    if (!self.terminal.loaded)
        return;
    BOOL isStart = pan.view == self.selectionStartHandle;
    CGPoint point = [pan locationInView:self.terminal.webView];
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            // Stop the scroll pan from chasing the same finger.
            self.scrollbarView.scrollEnabled = NO;
            [self stopScrollDeceleration];
            [self callBridge:@"exports.beginHandleDrag(which);"
                   arguments:@{@"which": isStart ? @"start" : @"end"}];
            break;
        case UIGestureRecognizerStateChanged:
            [self callBridge:@"exports.setSelectionEndpoint(x, y);"
                   arguments:@{@"x": @(point.x), @"y": @(point.y)}];
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            self.scrollbarView.scrollEnabled = YES;
            if (pan.state == UIGestureRecognizerStateEnded && self.selectedText.length > 0)
                [self presentTerminalEditMenuAtPoint:[pan locationInView:self]];
            break;
        default:
            break;
    }
}

- (UIMenu *)editMenuInteraction:(UIEditMenuInteraction *)interaction menuForConfiguration:(UIEditMenuConfiguration *)configuration suggestedActions:(NSArray<UIMenuElement *> *)suggestedActions API_AVAILABLE(ios(16.0)) {
    __weak TerminalView *view = self;
    UIAction *copy = [UIAction actionWithTitle:@"Copy" image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction *action) { [view copy:nil]; }];
    UIAction *selectAll = [UIAction actionWithTitle:@"Select All" image:nil identifier:nil handler:^(UIAction *action) { [view selectAll:nil]; }];
    return [UIMenu menuWithChildren:@[copy, selectAll]];
}

- (void)clearScrollback:(UIKeyCommand *)command {
    [self.terminal.webView evaluateJavaScript:@"exports.clearScrollback()" completionHandler:nil];
}

#pragma mark Floating cursor

- (void)updateFloatingCursorSensitivity {
    [self.terminal.webView evaluateJavaScript:@"exports.getCharacterSize()" completionHandler:^(NSArray *charSizeRaw, NSError *error) {
        if (error != nil) {
            NSLog(@"error getting character size: %@", error);
            return;
        }
        if (![charSizeRaw isKindOfClass:NSArray.class] || charSizeRaw.count < 2 ||
            ![charSizeRaw[0] isKindOfClass:NSNumber.class] || ![charSizeRaw[1] isKindOfClass:NSNumber.class])
            return;
        CGSize charSize = CGSizeMake([charSizeRaw[0] doubleValue], [charSizeRaw[1] doubleValue]);
        if (!isfinite(charSize.width) || !isfinite(charSize.height) || charSize.width <= 0 || charSize.height <= 0)
            return;
        double sensitivity = 0.5;
        self.floatingCursorSensitivity = CGSizeMake(charSize.width / sensitivity, charSize.height / sensitivity);
    }];
}

- (struct rowcol)rowcolFromPoint:(CGPoint)point {
    CGSize sensitivity = self.actualFloatingCursorSensitivity;
    return (struct rowcol) {
        .row = (int) (-point.y / sensitivity.height),
        .col = (int) (point.x / sensitivity.width),
    };
}

- (void)beginFloatingCursorAtPoint:(CGPoint)point {
    self.actualFloatingCursorSensitivity = self.floatingCursorSensitivity;
    self.floatingCursor = [self rowcolFromPoint:point];
}

- (void)updateFloatingCursorAtPoint:(CGPoint)point {
    struct rowcol newPos = [self rowcolFromPoint:point];
    int rowDiff = newPos.row - self.floatingCursor.row;
    int colDiff = newPos.col - self.floatingCursor.col;
    NSMutableString *arrows = [NSMutableString string];
    for (int i = 0; i < abs(rowDiff); i++) {
        [arrows appendString:[self.terminal arrow:rowDiff > 0 ? 'A': 'B']];
    }
    for (int i = 0; i < abs(colDiff); i++) {
        [arrows appendString:[self.terminal arrow:colDiff > 0 ? 'C': 'D']];
    }
    [self insertText:arrows];
    self.floatingCursor = newPos;
}

- (void)endFloatingCursor {
    self.floatingCursor = (struct rowcol) {};
}

#pragma mark Keyboard Traits

- (UITextSmartDashesType)smartDashesType API_AVAILABLE(ios(11)) {
    return UITextSmartDashesTypeNo;
}
- (UITextSmartQuotesType)smartQuotesType API_AVAILABLE(ios(11)) {
    return UITextSmartQuotesTypeNo;
}
- (UITextSmartInsertDeleteType)smartInsertDeleteType API_AVAILABLE(ios(11)) {
    return UITextSmartInsertDeleteTypeNo;
}
- (UITextAutocapitalizationType)autocapitalizationType {
    return UITextAutocapitalizationTypeNone;
}
- (UITextAutocorrectionType)autocorrectionType {
    return UITextAutocorrectionTypeNo;
}
// Apparently required on iOS 15+: https://stackoverflow.com/a/72359764
- (UITextSpellCheckingType)spellCheckingType {
    return UITextSpellCheckingTypeNo;
}

#pragma mark Hardware Keyboard

- (void)handleKeyCommand:(UIKeyCommand *)command {
    NSString *key = command.input;
    if (command.modifierFlags == 0) {
        if ([key isEqualToString:@"`"] && UserPreferences.shared.backtickMapEscape)
            key = UIKeyInputEscape;
        if ([key isEqualToString:UIKeyInputEscape])
            key = @"\x1b";
        else if ([key isEqualToString:UIKeyInputUpArrow])
            key = [self.terminal arrow:'A'];
        else if ([key isEqualToString:UIKeyInputDownArrow])
            key = [self.terminal arrow:'B'];
        else if ([key isEqualToString:UIKeyInputLeftArrow])
            key = [self.terminal arrow:'D'];
        else if ([key isEqualToString:UIKeyInputRightArrow])
            key = [self.terminal arrow:'C'];
        [self insertText:key];
    } else if (command.modifierFlags & UIKeyModifierShift) {
        [self insertText:[key uppercaseString]];
    } else if (command.modifierFlags & UIKeyModifierAlternate) {
        [self insertText:[@"\x1b" stringByAppendingString:key]];
    } else if (command.modifierFlags & UIKeyModifierAlphaShift) {
        [self handleCapsLockWithCommand:command];
    } else if (command.modifierFlags & UIKeyModifierControl || command.modifierFlags & UIKeyModifierAlphaShift) {
        if (key.length == 0)
            return;
        if ([key isEqualToString:@"2"])
            key = @"@";
        else if ([key isEqualToString:@"6"])
            key = @"^";
        else if ([key isEqualToString:@"-"])
            key = @"_";
        [self insertControlChar:[key characterAtIndex:0]];
    }
}

static const char *alphabet = "abcdefghijklmnopqrstuvwxyz";
static const char *controlKeys = "abcdefghijklmnopqrstuvwxyz@^26-=[]\\ ";
static const char *metaKeys = "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./";

- (NSArray<UIKeyCommand *> *)keyCommands {
    if (_keyCommands != nil)
        return _keyCommands;
    _keyCommands = [NSMutableArray new];
    [self addKeys:controlKeys withModifiers:UIKeyModifierControl];
    for (NSString *specialKey in @[UIKeyInputEscape, UIKeyInputUpArrow, UIKeyInputDownArrow,
                                   UIKeyInputLeftArrow, UIKeyInputRightArrow, @"\t"]) {
        [self addKey:specialKey withModifiers:0];
    }
    if (UserPreferences.shared.capsLockMapping != CapsLockMapNone) {
        if (@available(iOS 13, *)); else {
            [self addKeys:controlKeys withModifiers:UIKeyModifierAlphaShift];
            [self addKeys:alphabet withModifiers:0];
            [self addKeys:alphabet withModifiers:UIKeyModifierShift];
            [self addKey:@"" withModifiers:UIKeyModifierAlphaShift]; // otherwise tap of caps lock can switch layouts
        }
    }
    if (UserPreferences.shared.optionMapping == OptionMapEsc) {
        [self addKeys:metaKeys withModifiers:UIKeyModifierAlternate];
    }
    if (UserPreferences.shared.backtickMapEscape) {
        [self addKey:@"`" withModifiers:0];
    }
    [_keyCommands addObject:[UIKeyCommand keyCommandWithInput:@"c"
                                                modifierFlags:UIKeyModifierCommand
                                                       action:@selector(copy:)]];
    [_keyCommands addObject:[UIKeyCommand keyCommandWithInput:@"k"
                                                modifierFlags:UIKeyModifierCommand|UIKeyModifierShift
                                                       action:@selector(clearScrollback:)
                                         discoverabilityTitle:@"Clear Scrollback"]];
    return _keyCommands;
}

- (void)addKeys:(const char *)keys withModifiers:(UIKeyModifierFlags)modifiers {
    for (size_t i = 0; keys[i] != '\0'; i++) {
        [self addKey:[NSString stringWithFormat:@"%c", keys[i]] withModifiers:modifiers];
    }
}

- (void)addKey:(NSString *)key withModifiers:(UIKeyModifierFlags)modifiers {
    UIKeyCommand *command = [UIKeyCommand keyCommandWithInput:key
                                                modifierFlags:modifiers
                                                       action:@selector(handleKeyCommand:)];
    if (@available(iOS 15, *)) {
        command.wantsPriorityOverSystemBehavior = YES;
    }
    [_keyCommands addObject:command];
}

- (void)keyCommandTriggered:(UIKeyCommand *)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self handleKeyCommand:sender];
    });
}

- (void)handleCapsLockWithCommand:(UIKeyCommand *)command {
    CapsLockMapping target = UserPreferences.shared.capsLockMapping;
    NSString *newInput = command.input ? command.input : @"";
    UIKeyModifierFlags flags = command.modifierFlags;
    flags ^= UIKeyModifierAlphaShift;
    if(target == CapsLockMapEscape) {
        newInput = UIKeyInputEscape;
    } else if(target == CapsLockMapControl) {
        if([newInput length] == 0) {
            return;
        }
        flags |= UIKeyModifierControl;
    } else {
        return;
    }

    UIKeyCommand *newCommand = [UIKeyCommand keyCommandWithInput:newInput
                                                   modifierFlags:flags
                                                          action:@selector(keyCommandTriggered:)];
    [self handleKeyCommand:newCommand];
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (@available(iOS 13.4, *)) {
        UIKey *key = presses.anyObject.key;
        if (UserPreferences.shared.overrideControlSpace &&
            key.keyCode == UIKeyboardHIDUsageKeyboardSpacebar &&
            key.modifierFlags & UIKeyModifierControl) {
            return [self insertControlChar:' '];
        }
    }
    return [super pressesBegan:presses withEvent:event];
}

#pragma mark UITextInput stubs

#if 0
#define LogStub() NSLog(@"%s", __func__)
#else
#define LogStub()
#endif

- (NSWritingDirection)baseWritingDirectionForPosition:(nonnull UITextPosition *)position inDirection:(UITextStorageDirection)direction { LogStub(); return NSWritingDirectionLeftToRight; }
- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection forRange:(nonnull UITextRange *)range { LogStub(); }
- (UITextPosition *)beginningOfDocument { LogStub(); return nil; }
- (CGRect)caretRectForPosition:(nonnull UITextPosition *)position { LogStub(); return CGRectZero; }
- (nullable UITextRange *)characterRangeAtPoint:(CGPoint)point { LogStub(); return nil; }
- (nullable UITextRange *)characterRangeByExtendingPosition:(nonnull UITextPosition *)position inDirection:(UITextLayoutDirection)direction { LogStub(); return nil; }
- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point { LogStub(); return nil; }
- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(nonnull UITextRange *)range { LogStub(); return nil; }
- (NSComparisonResult)comparePosition:(nonnull UITextPosition *)position toPosition:(nonnull UITextPosition *)other { LogStub(); return NSOrderedSame; }
- (UITextPosition *)endOfDocument { LogStub(); return nil; }
- (CGRect)firstRectForRange:(nonnull UITextRange *)range { LogStub(); return CGRectZero; }
- (NSDictionary<NSAttributedStringKey,id> *)markedTextStyle { LogStub(); return nil; }
- (void)setMarkedTextStyle:(NSDictionary<NSAttributedStringKey,id> *)markedTextStyle { LogStub(); }
- (NSInteger)offsetFromPosition:(nonnull UITextPosition *)from toPosition:(nonnull UITextPosition *)toPosition { LogStub(); return 0; }
- (nullable UITextPosition *)positionFromPosition:(nonnull UITextPosition *)position inDirection:(UITextLayoutDirection)direction offset:(NSInteger)offset { LogStub(); return nil; }
- (nullable UITextPosition *)positionFromPosition:(nonnull UITextPosition *)position offset:(NSInteger)offset { LogStub(); return nil; }
- (nullable UITextPosition *)positionWithinRange:(nonnull UITextRange *)range farthestInDirection:(UITextLayoutDirection)direction { LogStub(); return nil; }
- (void)replaceRange:(nonnull UITextRange *)range withText:(nonnull NSString *)text { LogStub(); }
- (void)setSelectedTextRange:(UITextRange *)selectedTextRange { LogStub(); }
- (nonnull NSArray<UITextSelectionRect *> *)selectionRectsForRange:(nonnull UITextRange *)range { LogStub(); return @[]; }
- (nullable UITextRange *)textRangeFromPosition:(nonnull UITextPosition *)fromPosition toPosition:(nonnull UITextPosition *)toPosition { LogStub(); return nil; }

// conforming to UITextInput makes this view default to being an accessibility element, which blocks selecting anything in it
- (BOOL)isAccessibilityElement { return NO; }

@end
