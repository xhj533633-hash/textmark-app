#import "RootViewController.h"
#import <Vision/Vision.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>

typedef NS_ENUM(NSInteger, TMTool) {
    TMToolHighlight = 0,
    TMToolRect,
    TMToolArrow,
    TMToolText,
    TMToolBlur,
    TMToolSpotlight,
    TMToolNumber,
};

static NSArray<UIColor *> *TMHighlightColors(void) {
    return @[
        [UIColor blackColor],
        [UIColor whiteColor],
        [UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:1.0], // red
        [UIColor colorWithRed:1.00 green:0.85 blue:0.20 alpha:1.0], // yellow
        [UIColor colorWithRed:0.04 green:0.52 blue:1.00 alpha:1.0], // blue
    ];
}

static NSArray<NSNumber *> *TMColorToRGBA(UIColor *color) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (!color || ![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if (color && [color getWhite:&w alpha:&a]) { r = g = b = w; }
    }
    return @[@(r), @(g), @(b)];
}

static UIColor *TMColorFromRGBA(NSArray<NSNumber *> *rgba) {
    if (rgba.count != 3) return [UIColor redColor];
    return [UIColor colorWithRed:rgba[0].doubleValue green:rgba[1].doubleValue
                            blue:rgba[2].doubleValue alpha:1.0];
}

// v5.58: SF Symbol effects via reflection (iOS 17+; local SDK 16.5
// has no symbols for them, cloud SDK 26.5 runs them). Guarded with
// respondsToSelector + @try so an unknown effect class can never
// crash the app -- worst case the icon just swaps plainly.
static void TMAddSymbolBounce(UIView *view) {
    if (!view || UIAccessibilityIsReduceMotionEnabled()) return;
    @try {
        Class effectCls = NSClassFromString(@"NSSymbolBounceEffect");
        SEL addSel = NSSelectorFromString(@"addSymbolEffect:options:animated:");
        if (!effectCls || ![view respondsToSelector:addSel]) return;
        id effect = nil;
        SEL factory = NSSelectorFromString(@"bounceEffect");
        if ([effectCls respondsToSelector:factory]) {
            NSInvocation *make = [NSInvocation
                invocationWithMethodSignature:
                    [effectCls methodSignatureForSelector:factory]];
            make.target = effectCls;
            make.selector = factory;
            [make invoke];
            void *ret = NULL;
            [make getReturnValue:&ret];
            effect = (__bridge id)ret;
        }
        if (!effect) effect = [[effectCls alloc] init];
        if (!effect) return;
        NSMethodSignature *sig = [view methodSignatureForSelector:addSel];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = view;
        inv.selector = addSel;
        [inv setArgument:&effect atIndex:2];
        id options = nil;
        [inv setArgument:&options atIndex:3];
        BOOL animated = YES;
        [inv setArgument:&animated atIndex:4];
        [inv invoke];
    } @catch (NSException *e) {}
}

// Liquid Glass on iOS 26+, material blur fallback.
static UIVisualEffectView *TMMakeGlassView(CGFloat cornerRadius) {
    UIVisualEffect *effect = nil;
    BOOL usingGlass = NO;
    Class glassClass = NSClassFromString(@"UIGlassEffect");
    if (glassClass) {
        // UIGlassEffect is created with alloc/init; style is a property
        // (0 = regular). There is no +effectWithStyle: factory.
        id glass = [[glassClass alloc] init];
        if (glass) {
            @try {
                if ([glass respondsToSelector:NSSelectorFromString(@"setStyle:")]) {
                    [glass setValue:@0 forKey:@"style"];
                }
                if ([glass respondsToSelector:NSSelectorFromString(@"setInteractive:")]) {
                    [glass setValue:@YES forKey:@"interactive"];
                }
                if ([glass respondsToSelector:NSSelectorFromString(@"setTintColor:")]) {
                    [glass setValue:[UIColor colorWithWhite:1.0 alpha:0.03]
                             forKey:@"tintColor"];
                }
                if ([glass isKindOfClass:[UIVisualEffect class]]) {
                    effect = glass;
                    usingGlass = YES;
                }
            } @catch (NSException *e) { effect = nil; usingGlass = NO; }
        }
    }
    if (!effect) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    }
    UIVisualEffectView *view;
    if (UIAccessibilityIsReduceTransparencyEnabled()) {
        view = [[UIVisualEffectView alloc] initWithEffect:nil];
        view.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    } else {
        view = [[UIVisualEffectView alloc] initWithEffect:effect];
    }
    view.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    view.layer.cornerRadius = cornerRadius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    // v5.27: clip the glass itself so the material gets its rounded
    // refraction edge; shadow is sacrificed (glass edge carries it).
    view.clipsToBounds = YES;
    view.contentView.layer.cornerRadius = cornerRadius;
    view.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    view.contentView.clipsToBounds = YES;
    if (!usingGlass) {
        view.layer.borderWidth = 1;
        view.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.75].CGColor;
    }
    view.layer.shadowColor = [UIColor blackColor].CGColor;
    view.layer.shadowOpacity = 0; // clipped glass cannot cast; edge defines it
    view.layer.shadowRadius = 14;
    view.layer.shadowOffset = CGSizeMake(0, 6);
    // Top highlight sheen, the liquid-glass light catch.
    UIView *sheen = [[UIView alloc] init];
    sheen.tag = 999;
    sheen.userInteractionEnabled = NO;
    CAGradientLayer *gradient = [CAGradientLayer layer];
    gradient.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:(usingGlass ? 0.0 : 0.38)].CGColor,
                        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    gradient.startPoint = CGPointMake(0.5, 0);
    gradient.endPoint = CGPointMake(0.5, 1);
    [sheen.layer addSublayer:gradient];
    [view.contentView insertSubview:sheen atIndex:0];
    return view;
}

// v5.58: UIGlassContainerEffect (iOS 26+) so neighbouring glass
// circles merge/morph as one material. Reflection only; nil on
// older systems, caller falls back to plain container behaviour.
static UIVisualEffectView *TMMakeGlassContainerView(CGFloat spacing) {
    Class cls = NSClassFromString(@"UIGlassContainerEffect");
    if (!cls) return nil;
    id effect = [[cls alloc] init];
    if (!effect) return nil;
    @try {
        if ([effect respondsToSelector:NSSelectorFromString(@"setSpacing:")]) {
            [effect setValue:@(spacing) forKey:@"spacing"];
        }
    } @catch (NSException *e) {}
    if (![effect isKindOfClass:[UIVisualEffect class]]) return nil;
    UIVisualEffectView *view =
        [[UIVisualEffectView alloc] initWithEffect:effect];
    view.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    return view;
}

@class TMOverlayView;
@protocol TMOverlayDelegate <NSObject>
- (void)overlayTouchesBegan:(CGPoint)point;
- (void)overlayTouchesMoved:(CGPoint)point;
- (void)overlayTouchesEnded:(CGPoint)point;
- (void)overlayTouchesCancelled;
@end

@interface TMOverlayView : UIView
@property (nonatomic, weak) id<TMOverlayDelegate> delegate;
@property (nonatomic, weak) UITouch *activeTouch;
@property (nonatomic, copy) void (^drawBlock)(CGContextRef ctx, CGSize size);
@end

@implementation TMOverlayView
- (void)drawRect:(CGRect)rect {
    if (self.drawBlock) self.drawBlock(UIGraphicsGetCurrentContext(), self.bounds.size);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.activeTouch) return; // second finger: pinch/pan, not drawing
    self.activeTouch = touches.anyObject;
    [self.delegate overlayTouchesBegan:[self.activeTouch locationInView:self]];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.activeTouch || ![touches containsObject:self.activeTouch]) return;
    UITouch *touch = self.activeTouch;
    NSArray<UITouch *> *coalesced = [event coalescedTouchesForTouch:touch];
    if (coalesced.count > 0) touch = coalesced.lastObject;
    [self.delegate overlayTouchesMoved:[touch locationInView:self]];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.activeTouch || ![touches containsObject:self.activeTouch]) return;
    CGPoint point = [self.activeTouch locationInView:self];
    self.activeTouch = nil;
    [self.delegate overlayTouchesEnded:point];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.activeTouch || ![touches containsObject:self.activeTouch]) return;
    self.activeTouch = nil;
    [self.delegate overlayTouchesCancelled];
}
@end

// v5.54: crop overlay -- dims the image outside the crop rect and
// draws the thirds grid, border and handles. Display coordinates.
@interface TMCropView : UIView
@property (nonatomic, assign) CGRect imageRect;
@property (nonatomic, assign) CGRect cropRect;
@end

@implementation TMCropView
- (void)drawRect:(CGRect)rect {
    if (CGRectIsEmpty(self.imageRect) || CGRectIsEmpty(self.cropRect)) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    // Dim outside the crop rect (inside the image only).
    CGContextSetFillColorWithColor(ctx,
        [UIColor colorWithWhite:0.0 alpha:0.45].CGColor);
    CGContextFillRect(ctx, self.imageRect);
    CGContextClearRect(ctx, self.cropRect);
    CGRect r = self.cropRect;
    // Thirds grid.
    CGContextSetStrokeColorWithColor(ctx,
        [UIColor colorWithWhite:1.0 alpha:0.65].CGColor);
    CGContextSetLineWidth(ctx, 1.0);
    for (NSInteger i = 1; i <= 2; i++) {
        CGFloat gx = r.origin.x + r.size.width * i / 3.0;
        CGFloat gy = r.origin.y + r.size.height * i / 3.0;
        CGContextMoveToPoint(ctx, gx, r.origin.y);
        CGContextAddLineToPoint(ctx, gx, CGRectGetMaxY(r));
        CGContextMoveToPoint(ctx, r.origin.x, gy);
        CGContextAddLineToPoint(ctx, CGRectGetMaxX(r), gy);
    }
    CGContextStrokePath(ctx);
    // Border + handles: dark underlay first so they stay visible on
    // white images, then white on top.
    for (NSInteger pass = 0; pass < 2; pass++) {
        BOOL under = (pass == 0);
        CGContextSetStrokeColorWithColor(ctx, under
            ? [UIColor colorWithWhite:0.0 alpha:0.35].CGColor
            : [UIColor whiteColor].CGColor);
        CGContextSetLineCap(ctx, kCGLineCapSquare);
        CGContextSetLineWidth(ctx, under ? 4.0 : 2.0);
        CGContextStrokeRect(ctx, r);
        CGContextSetLineWidth(ctx, under ? 7.0 : 4.5);
        CGFloat L = 20.0; // corner L length
        CGFloat pts[8][4] = {
            {r.origin.x, r.origin.y, 1, 1},
            {CGRectGetMaxX(r), r.origin.y, -1, 1},
            {r.origin.x, CGRectGetMaxY(r), 1, -1},
            {CGRectGetMaxX(r), CGRectGetMaxY(r), -1, -1},
        };
        for (NSInteger i = 0; i < 4; i++) {
            CGFloat hx = pts[i][0], hy = pts[i][1];
            CGFloat sx = pts[i][2], sy = pts[i][3];
            CGContextMoveToPoint(ctx, hx + sx * L, hy);
            CGContextAddLineToPoint(ctx, hx, hy);
            CGContextAddLineToPoint(ctx, hx, hy + sy * L);
        }
        // Edge midpoint handles.
        CGFloat mx = CGRectGetMidX(r), my = CGRectGetMidY(r), E = 13.0;
        CGContextMoveToPoint(ctx, mx - E, r.origin.y);
        CGContextAddLineToPoint(ctx, mx + E, r.origin.y);
        CGContextMoveToPoint(ctx, mx - E, CGRectGetMaxY(r));
        CGContextAddLineToPoint(ctx, mx + E, CGRectGetMaxY(r));
        CGContextMoveToPoint(ctx, r.origin.x, my - E);
        CGContextAddLineToPoint(ctx, r.origin.x, my + E);
        CGContextMoveToPoint(ctx, CGRectGetMaxX(r), my - E);
        CGContextAddLineToPoint(ctx, CGRectGetMaxX(r), my + E);
        CGContextStrokePath(ctx);
    }
}
@end

// v5.58: host for the options popover. The panel controls live in
// its view; layout is driven by RootViewController through the block.
@interface TMOptionsViewController : UIViewController
@property (nonatomic, copy) void (^layoutBlock)(CGSize size);
@end
@implementation TMOptionsViewController
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (self.layoutBlock) self.layoutBlock(self.view.bounds.size);
}
@end

@interface RootViewController () <UIScrollViewDelegate, UITabBarDelegate,
    UIPopoverPresentationControllerDelegate,
    UIGestureRecognizerDelegate, PHPickerViewControllerDelegate,
    UIImagePickerControllerDelegate,
    UINavigationControllerDelegate, TMOverlayDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) TMOverlayView *overlay;
@property (nonatomic, strong) UIVisualEffectView *topBar;
@property (nonatomic, strong) UIVisualEffectView *bottomBar;
@property (nonatomic, strong) UIView *emptyView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, assign) NSInteger statusToken; // v5.63 transient status
@property (nonatomic, strong) UIBarButtonItem *statusItem; // v5.63, only in toolbar while showing
@property (nonatomic, strong) UISegmentedControl *modeControl;   // 高亮 / 遮盖
@property (nonatomic, strong) UISegmentedControl *sizeControl;   // blur/spotlight levels
@property (nonatomic, strong) UISlider *sizeSlider;              // rect/arrow/text scale
@property (nonatomic, strong) UISlider *alphaSlider;             // highlight opacity
@property (nonatomic, strong) UIToolbar *topToolbar; // v5.58 native
@property (nonatomic, strong) UIBarButtonItem *closeItem;
@property (nonatomic, strong) UIBarButtonItem *saveItem;
@property (nonatomic, strong) UIBarButtonItem *shareItem;
@property (nonatomic, assign) NSInteger saveToken;
@property (nonatomic, assign) BOOL saveInFlight;
@property (nonatomic, strong) UIVisualEffectView *actionGlassContainer; // v5.58
@property (nonatomic, strong) UIVisualEffectView *contextPill;
@property (nonatomic, strong) UIVisualEffectView *mainGlass;
@property (nonatomic, strong) UIButton *mainButton;
@property (nonatomic, strong) UIView *paletteView;
@property (nonatomic, strong) NSMutableArray<UILabel *> *toolLabels;
// v5.53 original: real system UITabBar (standalone). iOS 26/27
// renders its own floating Liquid Glass bar + selection lens.
// Crop is an action, not a TMTool, so the 7 drawing tools and
// their logic stay untouched.
@property (nonatomic, strong) UITabBar *toolTabBar;
@property (nonatomic, strong) NSMutableArray<UITabBarItem *> *toolTabItems;
// v5.54: crop mode
@property (nonatomic, strong) UIView *cropView;
@property (nonatomic, strong) UIImageView *cropImageView;
@property (nonatomic, strong) TMCropView *cropOverlay;
@property (nonatomic, strong) UIToolbar *cropTopToolbar; // v5.58 native
@property (nonatomic, strong) UIToolbar *cropBottomToolbar;
@property (nonatomic, strong) UISegmentedControl *cropRatioControl;
@property (nonatomic, assign) BOOL cropActive;
@property (nonatomic, assign) CGRect cropRectNorm; // 0-1 relative to image
@property (nonatomic, assign) CGRect cropImageRect; // display coords
@property (nonatomic, assign) CGFloat cropAspect; // 0 = free
@property (nonatomic, assign) NSInteger cropRatioIndex;
@property (nonatomic, assign) NSInteger cropDragMode; // 0 none 1 move 2-5 corners 6-9 edges
@property (nonatomic, assign) CGPoint cropDragStartPoint;
@property (nonatomic, assign) CGPoint cropDragGrabOffset;
@property (nonatomic, strong) CADisplayLink *cropAnimLink;
@property (nonatomic, assign) CGRect cropAnimTargetRect;
@property (nonatomic, assign) CGRect cropAnimFromRect;
@property (nonatomic, assign) CGRect cropAnimToRect;
@property (nonatomic, assign) NSTimeInterval cropAnimStartTime;
@property (nonatomic, assign) CGRect cropDragStartRect; // display coords
@property (nonatomic, strong) NSMutableArray<UIButton *> *actionButtons;
@property (nonatomic, strong) NSMutableArray<UILabel *> *actionLabels;
@property (nonatomic, strong) NSMutableArray<UIImage *> *toolImages;
@property (nonatomic, assign) BOOL paletteOpen;
@property (nonatomic, strong) UIButton *colorButton;
@property (nonatomic, strong) UIView *colorButtonDot;
@property (nonatomic, strong) UIButton *undoPillButton;
@property (nonatomic, strong) UIVisualEffectView *colorPopover;
@property (nonatomic, assign) BOOL colorPopoverOpen;
@property (nonatomic, strong) UIButton *styleButton;
@property (nonatomic, strong) UIVisualEffectView *stylePopover;
@property (nonatomic, assign) BOOL stylePopoverOpen;
@property (nonatomic, assign) BOOL needsFit;
@property (nonatomic, assign) BOOL fitAllowUpscale; // v5.58 crop/undo refit
@property (nonatomic, assign) CGFloat fitZoomScale; // v5.62 fit reference; min zoom is below it
@property (nonatomic, strong) TMOptionsViewController *optionsVC;
@property (nonatomic, assign) CGFloat optionsPanelHeight;
@property (nonatomic, assign) CGSize lastLayoutSize;
@property (nonatomic, strong) UIView *optionsPanel; // v5.58 in popover
@property (nonatomic, strong) UIVisualEffectView *undoGlass;
@property (nonatomic, strong) UIVisualEffectView *deleteGlass; // v5.37
@property (nonatomic, strong) UIButton *deleteButton;
@property (nonatomic, assign) BOOL deleteShown;
@property (nonatomic, assign) BOOL optionsOpen;
@property (nonatomic, assign) BOOL didStaggerTools; // v5.25 first-load reveal only
@property (nonatomic, assign) BOOL undoShown;       // v5.25 undo pop state
@property (nonatomic, strong) UIButton *confirmButton;
@property (nonatomic, strong) UITextField *editContentField; // v5.39 in-panel text editing
@property (nonatomic, assign) CGFloat keyboardHeight; // v5.39 panel lifts above keyboard
@property (nonatomic, strong) NSDictionary *editingMarkStyle;
@property (nonatomic, strong) UISegmentedControl *textBGControl;
@property (nonatomic, assign) NSInteger textBGIndex;
@property (nonatomic, assign) NSInteger dragMode; // 0 move, 1 arrow-from, 2 arrow-to, 3 resize, 4 text-resize
@property (nonatomic, assign) CGPoint resizeAnchor;
@property (nonatomic, assign) CGFloat textResizeStartScale; // v5.26 blue-dot text resize
@property (nonatomic, assign) CGFloat textResizeStartDist;
@property (nonatomic, assign) CGPoint textResizeCenter;
@property (nonatomic, strong) NSMutableArray<UIButton *> *bgColorButtons;
@property (nonatomic, strong) NSMutableArray<UIView *> *bgDotViews;
@property (nonatomic, strong) UIButton *bgNoneButton;
@property (nonatomic, strong) UIColorWell *bgPaletteButton;
@property (nonatomic, strong) NSArray *textBGRGBA; // nil = no background
@property (nonatomic, strong) NSMutableArray<UIButton *> *strokeColorButtons; // v5.39 text outline
@property (nonatomic, strong) NSMutableArray<UIView *> *strokeDotViews;
@property (nonatomic, strong) UIButton *strokeNoneButton;
@property (nonatomic, strong) UIColorWell *strokePaletteButton;
@property (nonatomic, strong) NSArray *textStrokeRGBA; // nil = no outline
@property (nonatomic, assign) CGFloat textStrokeWidth; // v5.47 magnitude 0-40, NSStrokeWidth = -this
@property (nonatomic, strong) UISlider *strokeWidthSlider;
@property (nonatomic, strong) UILabel *strokeWidthLabel;
@property (nonatomic, assign) BOOL suppressTouchEnd;
@property (nonatomic, assign) NSInteger undoCountAtTouchBegin; // v5.58
@property (nonatomic, strong) NSDictionary *strokeMarksSnapshot;
@property (nonatomic, assign) BOOL strokeSnapshotActive; // v5.59 this-touch only
@property (nonatomic, strong) NSDictionary *touchUndoSnapshot; // identity
@property (nonatomic, strong) NSArray *touchBeginElements;
@property (nonatomic, assign) NSInteger touchBeginSelectedIndex;
@property (nonatomic, strong) NSDictionary *touchBeginEditingStyle;
@property (nonatomic, strong) NSDictionary *optionsUndoSnapshot;
@property (nonatomic, assign) NSInteger imageGeneration;
@property (nonatomic, assign) BOOL ocrRunning;
@property (nonatomic, assign) BOOL inLayout;
@property (nonatomic, assign) NSInteger strokeStartChar;
@property (nonatomic, assign) BOOL paragraphMode;
@property (nonatomic, strong) UIButton *draggedToolButton;
@property (nonatomic, assign) NSInteger dragStartSlot;
@property (nonatomic, strong) UILabel *fontColorLabel;
@property (nonatomic, strong) UILabel *bgColorLabel;
@property (nonatomic, strong) UILabel *strokeColorLabel;
@property (nonatomic, strong) UIButton *collapseButton;
@property (nonatomic, strong) UIVisualEffectView *expandPill;
@property (nonatomic, assign) BOOL barCollapsed;
@property (nonatomic, strong) NSMutableArray<UIButton *> *toolButtons;
@property (nonatomic, strong) NSMutableArray<UIButton *> *colorButtons;
@property (nonatomic, strong) NSMutableArray<UIView *> *colorDotViews;
@property (nonatomic, strong) UIView *divider1;
@property (nonatomic, strong) UIView *divider2;
@property (nonatomic, strong) CAGradientLayer *bottomHighlight;
@property (nonatomic, strong) CAGradientLayer *topHighlight;
@property (nonatomic, strong) UILabel *sizeLabel;
@property (nonatomic, strong) UILabel *alphaLabel;
@property (nonatomic, strong) UIColorWell *paletteButton; // v5.58 native
@property (nonatomic, strong) UILabel *hintLabel;

@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) NSArray<NSDictionary *> *chars;   // @{rect, line}
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *marks;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *elements;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *undoStack;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, UIImage *> *blurCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *textOutlineCache; // v5.48

@property (nonatomic, assign) TMTool tool;
@property (nonatomic, assign) NSInteger mode;      // 0 高亮 1 遮盖 (highlight tool)
@property (nonatomic, strong) UIColor *currentColor;
@property (nonatomic, assign) NSInteger sizeIndex; // blur/spotlight level
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *toolScales;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *toolColors;
@property (nonatomic, assign) CGFloat highlightAlpha;
@property (nonatomic, assign) CGFloat spotlightAlpha;
@property (nonatomic, assign) NSInteger selectedIndex;

// stroke / drag state
@property (nonatomic, assign) BOOL strokeChanged;
@property (nonatomic, assign) CGPoint lastPoint;
@property (nonatomic, assign) CGPoint dragStart;
@property (nonatomic, strong) NSMutableDictionary *previewElement;
@property (nonatomic, assign) NSInteger movingIndex;   // element being moved, -1 none
@property (nonatomic, assign) CGPoint moveOffset;
@property (nonatomic, assign) BOOL movedFar;
@property (nonatomic, assign) CGRect lastDragBounds;
@property (nonatomic, strong) UIImage *sceneCache;
@property (nonatomic, assign) NSInteger cacheExcludedIndex;
@property (nonatomic, assign) BOOL cacheDirty;
// v5.51: slider-drag preview. While a size/outline slider is being
// dragged, redraws are throttled to one per display frame, only the
// element's dirty rect is invalidated, the static scene comes from
// the cache (selected element excluded), and the text outline is
// stamped at display resolution with fewer directions. Touch-up
// restores the full-quality v5.50 render.
@property (nonatomic, assign) BOOL sliderPreview;
@property (nonatomic, assign) BOOL dragPreview; // v5.52: blue-dot resize drag
@property (nonatomic, strong) CADisplayLink *previewLink;
@property (nonatomic, assign) BOOL previewRedrawPending;
@property (nonatomic, assign) CGRect previewDirtyRect;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *previewOutlineCache;
- (CGPoint)clampedNumberCenter:(CGPoint)center scale:(CGFloat)scale;
- (void)layoutActionGlassAtY:(CGFloat)actionY;
- (void)tmSpringActionGlass;
- (void)layoutOptionsContentsWithWidth:(CGFloat)panelW;
- (void)hideOptionsPanel;
- (void)showOptionsPanel;
- (NSArray<UIImageView *> *)tmTabIconViews;
- (CGRect)tmTabSlotRect:(NSInteger)slot;
- (void)tmStopCropAnim:(BOOL)snapToTarget;
- (void)tmRemoveTouchUndo;
- (void)tmRollbackTouchBegin;
- (BOOL)tmHasBlurElements;
@end

@implementation RootViewController

#pragma mark - Setup

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor whiteColor];
    self.marks = [NSMutableDictionary dictionary];
    self.elements = [NSMutableArray array];
    self.undoStack = [NSMutableArray array];
    self.blurCache = [NSMutableDictionary dictionary];
    self.textOutlineCache = [NSMutableDictionary dictionary];
    self.previewOutlineCache = [NSMutableDictionary dictionary];
    self.previewDirtyRect = CGRectNull;
    self.chars = @[];
    self.tool = TMToolHighlight;
    self.sizeIndex = 1;
    self.toolScales = [NSMutableDictionary dictionary];
    self.toolColors = [NSMutableDictionary dictionary];
    [self loadSpecs];
    self.highlightAlpha = MAX(0.12, MIN(0.9, self.highlightAlpha ?: 0.45));
    self.spotlightAlpha = MAX(0.12, MIN(0.9, self.spotlightAlpha ?: 0.55));
    self.sizeIndex = MAX(0, MIN(2, self.sizeIndex));
    self.selectedIndex = -1;
    self.movingIndex = -1;
    self.cacheExcludedIndex = -2;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    self.toolButtons = [NSMutableArray array];
    self.colorButtons = [NSMutableArray array];
    self.colorDotViews = [NSMutableArray array];
    self.toolLabels = [NSMutableArray array];
    self.actionButtons = [NSMutableArray array];
    self.actionLabels = [NSMutableArray array];
    self.toolImages = [NSMutableArray array];
    self.bgColorButtons = [NSMutableArray array];
    self.bgDotViews = [NSMutableArray array];
    self.strokeColorButtons = [NSMutableArray array];
    self.strokeDotViews = [NSMutableArray array];
    // v5.39: options panel lifts above the keyboard while the
    // in-panel text field is editing.
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(tmKeyboardFrameChanged:)
            name:UIKeyboardWillChangeFrameNotification object:nil];
    // v5.46: third-party keyboards report a short frame in Will and
    // settle later; Did re-runs layout with the final geometry.
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(tmKeyboardFrameChanged:)
            name:UIKeyboardDidChangeFrameNotification object:nil];

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.delegate = self;
    self.scrollView.backgroundColor = [UIColor whiteColor];
    self.scrollView.minimumZoomScale = 0.05;
    self.scrollView.maximumZoomScale = 4.0;
    self.scrollView.showsHorizontalScrollIndicator = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.panGestureRecognizer.minimumNumberOfTouches = 2;
    self.scrollView.delaysContentTouches = NO;
    // v5.62: insets are ours alone (free-placement range below);
    // safe-area auto-adjustment would add a second, hidden clamp.
    self.scrollView.contentInsetAdjustmentBehavior =
        UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.scrollView];

    self.contentView = [[UIView alloc] init];
    [self.scrollView addSubview:self.contentView];

    self.imageView = [[UIImageView alloc] init];
    self.imageView.contentMode = UIViewContentModeScaleToFill;
    [self.contentView addSubview:self.imageView];

    self.overlay = [[TMOverlayView alloc] init];
    self.overlay.backgroundColor = [UIColor clearColor];
    self.overlay.opaque = NO;
    self.overlay.delegate = self;
    __weak typeof(self) weakSelf = self;
    self.overlay.drawBlock = ^(CGContextRef ctx, CGSize size) {
        [weakSelf drawOverlayInContext:ctx size:size];
    };
    [self.contentView addSubview:self.overlay];

    // v5.58: system scroll-edge fade where the image slides
    // under the top toolbar / tab bar (iOS 26 UIScrollEdgeEffect,
    // reflection; no-op on older systems).
    if (NSClassFromString(@"UIScrollEdgeEffect")) {
        for (NSString *key in @[@"topEdgeEffect", @"bottomEdgeEffect"]) {
            @try {
                // The effects are system-owned (read-only); touching
                // the getter materializes the default soft fade.
                (void)[self.scrollView valueForKey:key];
            } @catch (NSException *e) {}
        }
    }

    // v5.59: long-press a mark -> same edit panel as double-tap.
    // (v5.58 UIContextMenuInteraction on the canvas conflicted with
    // highlight/blur drags: its recognizer + rollback could swallow
    // or erase an in-progress stroke.) Stationary-only recognizer:
    // any real drag fails it immediately, drawing is untouched.
    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(canvasLongPressed:)];
    longPress.minimumPressDuration = 0.45;
    longPress.allowableMovement = 12;
    longPress.delaysTouchesBegan = NO;
    longPress.cancelsTouchesInView = NO;
    [self.overlay addGestureRecognizer:longPress];

    [self buildTopBar];
    [self buildBottomBar];
    [self buildCollapseControls];
    [self buildFloatingUI];
    [self buildEmptyView];
    [self buildCropUI]; // v5.54, hidden until crop is tapped
    // Empty state must not bury the native bars / status text.
    [self.view bringSubviewToFront:self.topToolbar];
    [self.view bringSubviewToFront:self.toolTabBar];
    [self refreshToolUI];
    [self syncColorDots];
    [self syncColorButton];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.cropActive ? UIStatusBarStyleLightContent
                           : UIStatusBarStyleDefault;
}

- (void)dealloc {
    [_previewLink invalidate];
    [_cropAnimLink invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    static BOOL launchedOnce = NO;
    if (!launchedOnce && !self.image) {
        launchedOnce = YES;
        if (!self.extensionMode) [self pickFromLibrary];
    }
}

- (UIButton *)makeGlassButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [button setTitleColor:[UIColor colorWithWhite:0.08 alpha:1.0] forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

#pragma mark - Persisted tool specs

- (UIColor *)defaultColorForTool:(TMTool)tool {
    // highlight yellow; shapes/text red
    return (tool == TMToolHighlight) ? TMHighlightColors()[3] : TMHighlightColors()[2];
}

- (void)loadSpecs {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *colors = [defaults dictionaryForKey:@"tm_tool_colors"];
    for (NSString *key in colors) {
        self.toolColors[@(key.integerValue)] = colors[key];
    }
    NSDictionary *scales = [defaults dictionaryForKey:@"tm_tool_scales"];
    for (NSString *key in scales) {
        self.toolScales[@(key.integerValue)] = scales[key];
    }
    if ([defaults objectForKey:@"tm_highlight_alpha"]) {
        self.highlightAlpha = [defaults doubleForKey:@"tm_highlight_alpha"];
    }
    if ([defaults objectForKey:@"tm_spotlight_alpha"]) {
        self.spotlightAlpha = [defaults doubleForKey:@"tm_spotlight_alpha"];
    }
    // v5.61: remember the last-used tool and its parameters.
    // mode was saved but load forced 0; blur level was never saved.
    if ([defaults objectForKey:@"tm_highlight_mode"]) {
        self.mode = MAX(0, MIN(1,
            [defaults integerForKey:@"tm_highlight_mode"]));
    }
    if ([defaults objectForKey:@"tm_blur_level"]) {
        self.sizeIndex = MAX(0, MIN(2,
            [defaults integerForKey:@"tm_blur_level"]));
    }
    if ([defaults objectForKey:@"tm_last_tool"]) {
        // Crop (tag 7) is an action, never stored here.
        self.tool = (TMTool)MAX(0, MIN((NSInteger)TMToolNumber,
            [defaults integerForKey:@"tm_last_tool"]));
    }
    NSArray<NSNumber *> *rgba = self.toolColors[@(self.tool)];
    self.currentColor = rgba ? TMColorFromRGBA(rgba)
                             : [self defaultColorForTool:self.tool];
}

// v5.61: persist the active tool the moment it changes (explicit
// tab switch or opening a mark's edit panel, which also makes
// that mark's tool the active one), so a killed process still
// reopens on the tool last used. Crop never calls this.
- (void)tmPersistLastTool {
    [[NSUserDefaults standardUserDefaults]
        setInteger:self.tool forKey:@"tm_last_tool"];
}

- (void)saveSpecs {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *colors = [NSMutableDictionary dictionary];
    for (NSNumber *key in self.toolColors) colors[key.stringValue] = self.toolColors[key];
    [defaults setObject:colors forKey:@"tm_tool_colors"];
    NSMutableDictionary *scales = [NSMutableDictionary dictionary];
    for (NSNumber *key in self.toolScales) scales[key.stringValue] = self.toolScales[key];
    [defaults setObject:scales forKey:@"tm_tool_scales"];
    [defaults setDouble:self.highlightAlpha forKey:@"tm_highlight_alpha"];
    [defaults setDouble:self.spotlightAlpha forKey:@"tm_spotlight_alpha"];
    [defaults setInteger:self.mode forKey:@"tm_highlight_mode"];
}

- (void)syncColorDots {
    NSArray<NSNumber *> *current = TMColorToRGBA(self.currentColor);
    BOOL matched = NO;
    NSArray<UIColor *> *presets = TMHighlightColors();
    for (NSUInteger i = 0; i < self.colorDotViews.count; i++) {
        BOOL isMatch = [TMColorToRGBA(presets[i]) isEqual:current];
        matched = matched || isMatch;
        self.colorDotViews[i].layer.borderWidth = isMatch ? 2.5 : 1;
        self.colorDotViews[i].layer.borderColor = isMatch
            ? [UIColor colorWithWhite:0.1 alpha:1.0].CGColor
            : [UIColor colorWithWhite:0.0 alpha:0.18].CGColor;
    }
    // Colour well always shows the current colour (native control).
    if (self.paletteButton &&
        ![TMColorToRGBA(self.paletteButton.selectedColor ?: [UIColor redColor])
            isEqual:current]) {
        self.paletteButton.selectedColor = self.currentColor;
    }
}

- (void)tmShowStatus:(NSString *)text {
    // v5.63: transient only -- appears for important feedback
    // (save failure, no image, clipboard empty), then hides and
    // releases its toolbar width so no pill remains.
    NSInteger token = ++self.statusToken;
    self.statusLabel.text = text;
    self.statusLabel.hidden = NO;
    self.statusLabel.frame = CGRectMake(0, 0, 190, 32);
    if (self.statusItem &&
        ![self.topToolbar.items containsObject:self.statusItem]) {
        NSMutableArray *items = [self.topToolbar.items mutableCopy];
        UIBarButtonItem *flex2 = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                 target:nil action:nil];
        flex2.tag = 9001;
        [items insertObject:self.statusItem atIndex:2];
        [items insertObject:flex2 atIndex:3];
        self.topToolbar.items = items;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(2.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != self.statusToken) return;
        self.statusLabel.hidden = YES;
        self.statusLabel.frame = CGRectMake(0, 0, 0, 32);
        NSMutableArray *items = [self.topToolbar.items mutableCopy];
        [items removeObject:self.statusItem];
        for (UIBarButtonItem *item in [items copy])
            if (item.tag == 9001) [items removeObject:item];
        self.topToolbar.items = items;
    });
}

- (void)buildTopBar {
    self.topBar = TMMakeGlassView(26);
    [self.view addSubview:self.topBar];
    UIView *bar = self.topBar.contentView;

    UIButton *change = [self makeGlassButton:@"换图" action:@selector(pickFromLibrary)];
    change.tag = 201;
    [bar addSubview:change];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.textColor = [UIColor colorWithWhite:0.0 alpha:0.72];
    self.statusLabel.font = [UIFont systemFontOfSize:13];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.adjustsFontSizeToFitWidth = YES;
    self.statusLabel.minimumScaleFactor = 0.7;
    [bar addSubview:self.statusLabel];

    UIButton *fit = [self makeGlassButton:@"全图" action:@selector(fitToScreen)];
    fit.tag = 206;
    [bar addSubview:fit];
    UIButton *save = [self makeGlassButton:@"保存" action:@selector(saveImage)];
    save.tag = 202;
    save.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [bar addSubview:save];
    self.topHighlight = [CAGradientLayer layer];
    self.topHighlight.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.95].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    [bar.layer addSublayer:self.topHighlight];
    self.topHighlight.hidden = YES; // v5.27: no fake sheen over native glass

    UIButton *share = [self makeGlassButton:@"分享" action:@selector(shareImage)];
    share.tag = 203;
    [bar addSubview:share];
}

- (void)buildBottomBar {
    self.bottomBar = TMMakeGlassView(30);
    [self.view addSubview:self.bottomBar];
    UIView *bar = self.bottomBar.contentView;

    NSArray<NSString *> *titles = @[@"荧光笔", @"矩形", @"箭头", @"文字", @"模糊", @"聚光灯", @"序号"];
    NSArray<NSString *> *symbols = @[@"pencil", @"rectangle", @"arrow.up.right",
                                     @"character.cursor.ibeam", @"aqi.medium", @"rays", @"1.circle"];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = 300 + (NSInteger)i;
        UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
        UIImageSymbolConfiguration *symbolConfig = [UIImageSymbolConfiguration
            configurationWithPointSize:17 weight:UIImageSymbolWeightRegular];
        UIImage *symbol = [UIImage systemImageNamed:symbols[i]
                                  withConfiguration:symbolConfig];
        if (!symbol && i == 5) {
            symbol = [UIImage systemImageNamed:@"sun.max" withConfiguration:symbolConfig];
        }
        if (i == 3) {
            // Plain "T" glyph for the text tool.
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(24, 24), NO, 0);
            NSDictionary *attrs = @{
                NSFontAttributeName: [UIFont systemFontOfSize:19 weight:UIFontWeightRegular],
                NSForegroundColorAttributeName: [UIColor blackColor],
            };
            CGSize textSize = [@"T" sizeWithAttributes:attrs];
            [@"T" drawAtPoint:CGPointMake((24 - textSize.width) / 2,
                                           (24 - textSize.height) / 2)
               withAttributes:attrs];
            symbol = [UIGraphicsGetImageFromCurrentImageContext()
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            UIGraphicsEndImageContext();
        }
        config.image = symbol;
        [self.toolImages addObject:symbol ?: [[UIImage alloc] init]]; // keep index alignment
        config.title = titles[i];
        config.imagePlacement = NSDirectionalRectEdgeTop;
        config.imagePadding = 3;
        config.contentInsets = NSDirectionalEdgeInsetsMake(6, 2, 6, 2);
        config.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attrs) {
            NSMutableDictionary *m = [attrs mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
            return m;
        };
        button.configuration = config;
        button.tintColor = [UIColor colorWithWhite:0.0 alpha:0.55];
        button.layer.cornerRadius = 20; // concentric with bar (30 - inset)
        button.layer.cornerCurve = kCACornerCurveContinuous;
        [button addTarget:self action:@selector(toolTapped:) forControlEvents:UIControlEventTouchUpInside];
        [button addTarget:self action:@selector(toolPressDown:) forControlEvents:UIControlEventTouchDown];
        [button addTarget:self action:@selector(toolPressUp:)
            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside |
                             UIControlEventTouchCancel];
        [bar addSubview:button];
        [self.toolButtons addObject:button];
    }

    self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"高亮", @"遮盖"]];
    self.modeControl.selectedSegmentIndex = self.mode;
    [self.modeControl addTarget:self action:@selector(modeChanged) forControlEvents:UIControlEventValueChanged];
    [bar addSubview:self.modeControl];

    self.sizeControl = [[UISegmentedControl alloc] initWithItems:@[@"细", @"中", @"粗"]];
    self.sizeControl.selectedSegmentIndex = self.sizeIndex; // v5.61 restored
    [self.sizeControl addTarget:self action:@selector(sizeChanged) forControlEvents:UIControlEventValueChanged];
    [bar addSubview:self.sizeControl];

    self.sizeSlider = [[UISlider alloc] init];
    self.sizeSlider.minimumValue = 0.35;
    self.sizeSlider.maximumValue = 2.6;
    // v5.61: restored tool's remembered scale (display clamp only).
    self.sizeSlider.value = MIN(self.sizeSlider.maximumValue,
                                [self currentScale]);
    self.sizeSlider.minimumTrackTintColor = [UIColor colorWithWhite:0.15 alpha:1.0];
    self.sizeSlider.accessibilityLabel = @"大小";
    [self.sizeSlider addTarget:self action:@selector(sizeSliderChanged)
              forControlEvents:UIControlEventValueChanged];
    [self.sizeSlider addTarget:self action:@selector(beginSliderPreview)
              forControlEvents:UIControlEventTouchDown];
    [self.sizeSlider addTarget:self action:@selector(endSliderPreview)
              forControlEvents:UIControlEventTouchUpInside |
                               UIControlEventTouchUpOutside |
                               UIControlEventTouchCancel];
    [bar addSubview:self.sizeSlider];

    self.alphaSlider = [[UISlider alloc] init];
    self.alphaSlider.minimumValue = 0.12;
    self.alphaSlider.maximumValue = 0.9;
    // v5.61: restored tool's remembered opacity.
    self.alphaSlider.value = (self.tool == TMToolSpotlight)
        ? self.spotlightAlpha : self.highlightAlpha;
    self.alphaSlider.minimumTrackTintColor = [UIColor colorWithWhite:0.15 alpha:1.0];
    self.alphaSlider.accessibilityLabel = @"透明度";
    [self.alphaSlider addTarget:self action:@selector(alphaSliderChanged)
               forControlEvents:UIControlEventValueChanged];
    [bar addSubview:self.alphaSlider];

    self.sizeLabel = [[UILabel alloc] init];
    self.sizeLabel.text = @"大小";
    self.sizeLabel.font = [UIFont systemFontOfSize:12];
    self.sizeLabel.textColor = [UIColor colorWithWhite:0.0 alpha:0.6];
    [bar addSubview:self.sizeLabel];

    self.alphaLabel = [[UILabel alloc] init];
    self.alphaLabel.text = @"透明";
    self.alphaLabel.font = [UIFont systemFontOfSize:12];
    self.alphaLabel.textColor = [UIColor colorWithWhite:0.0 alpha:0.6];
    [bar addSubview:self.alphaLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.textColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    self.hintLabel.font = [UIFont systemFontOfSize:13];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    [bar addSubview:self.hintLabel];

    NSArray<UIColor *> *colors = TMHighlightColors();
    NSArray<NSString *> *colorNames = @[@"黑色", @"白色", @"红色", @"黄色", @"蓝色"];
    for (NSUInteger i = 0; i < colors.count; i++) {
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.tag = (NSInteger)i;
        dot.accessibilityLabel = colorNames[i];
        UIView *dotView = [[UIView alloc] initWithFrame:CGRectMake(6, 6, 28, 28)];
        dotView.backgroundColor = colors[i];
        dotView.layer.cornerRadius = 14;
        dotView.layer.borderWidth = 2.5;
        dotView.layer.borderColor = [UIColor clearColor].CGColor;
        dotView.userInteractionEnabled = NO;
        [dot addSubview:dotView];
        [dot addTarget:self action:@selector(colorTapped:) forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:dot];
        [self.colorButtons addObject:dot];
        [self.colorDotViews addObject:dotView];
    }

    // v5.58: native UIColorWell (system colour picker popover).
    self.paletteButton = [[UIColorWell alloc] init];
    self.paletteButton.accessibilityLabel = @"自定义颜色";
    self.paletteButton.supportsAlpha = NO;
    self.paletteButton.selectedColor = self.currentColor;
    [self.paletteButton addTarget:self action:@selector(paletteWellChanged:)
                 forControlEvents:UIControlEventValueChanged];
    [bar addSubview:self.paletteButton];

    self.divider1 = [[UIView alloc] init];
    self.divider1.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.09];
    [bar addSubview:self.divider1];
    self.divider2 = [[UIView alloc] init];
    self.divider2.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.09];
    [bar addSubview:self.divider2];

    // Specular highlight along the top edge of the glass.
    self.bottomHighlight = [CAGradientLayer layer];
    self.bottomHighlight.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.95].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    [bar.layer addSublayer:self.bottomHighlight];
    self.bottomHighlight.hidden = YES; // v5.27: no fake sheen over native glass

    UIButton *undo = [self makeGlassButton:@"撤销" action:@selector(undo)];
    undo.tag = 204;

    [bar addSubview:undo];
    UIButton *clear = [self makeGlassButton:@"清空" action:@selector(clearAll)];
    clear.tag = 205;

    [bar addSubview:clear];
}

- (void)buildCollapseControls {
    self.collapseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.collapseButton setImage:[UIImage systemImageNamed:@"chevron.down"]
                         forState:UIControlStateNormal];
    self.collapseButton.tintColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    self.collapseButton.accessibilityLabel = @"收起工具栏";
    [self.collapseButton addTarget:self action:@selector(toggleBar)
                  forControlEvents:UIControlEventTouchUpInside];
    [self.bottomBar.contentView addSubview:self.collapseButton];

    self.expandPill = TMMakeGlassView(24);
    self.expandPill.hidden = YES;
    [self.view addSubview:self.expandPill];
    UIButton *expand = [UIButton buttonWithType:UIButtonTypeSystem];
    [expand setImage:[UIImage systemImageNamed:@"slider.horizontal.3"]
            forState:UIControlStateNormal];
    expand.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    expand.accessibilityLabel = @"展开工具栏";
    expand.tag = 501;
    [expand addTarget:self action:@selector(toggleBar) forControlEvents:UIControlEventTouchUpInside];
    [self.expandPill.contentView addSubview:expand];
}

- (void)toggleBar {
    self.barCollapsed = !self.barCollapsed;
    self.bottomBar.hidden = self.barCollapsed;
    self.expandPill.hidden = !self.barCollapsed;
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.25 animations:^{ [self.view layoutIfNeeded]; }];
}

#pragma mark - Floating UI (Annotable-style trial)

- (UIButton *)makeCircleButton:(NSString *)symbol action:(SEL)action label:(NSString *)label {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration
        configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:config]
            forState:UIControlStateNormal];
    button.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    button.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.88];
    button.layer.cornerRadius = 27;
    button.layer.shadowColor = [UIColor blackColor].CGColor;
    button.layer.shadowOpacity = 0.14;
    button.layer.shadowRadius = 8;
    button.layer.shadowOffset = CGSizeMake(0, 3);
    button.accessibilityLabel = label;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UILabel *)makePaletteLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:11];
    label.textColor = [UIColor colorWithWhite:0.15 alpha:1.0];
    label.textAlignment = NSTextAlignmentCenter;
    label.layer.shadowColor = [UIColor whiteColor].CGColor;
    label.layer.shadowOpacity = 0.9;
    label.layer.shadowRadius = 3;
    label.layer.shadowOffset = CGSizeZero;
    return label;
}

- (void)buildFloatingUI {
    self.topBar.hidden = YES;
    self.bottomBar.hidden = YES;
    self.expandPill.hidden = YES;

    // v5.58: native UIToolbar. On iOS 26/27 the system renders
    // bar items as Liquid Glass circles with its own morphing;
    // transparent bar background so only the items float.
    // v5.64: use UIToolbarAppearance transparent configuration
    // instead of empty backgroundImage/shadowImage -- the legacy
    // image hack forces pre-glass rendering (white fill + hairline
    // border, no refraction/highlight). With a transparent
    // appearance the system gives the items true Liquid Glass:
    // close as a single glass circle, share+save sharing one
    // glass pill (default shared background grouping).
    self.topToolbar = [[UIToolbar alloc] init];
    self.topToolbar.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    UIToolbarAppearance *topAppearance = [[UIToolbarAppearance alloc] init];
    [topAppearance configureWithTransparentBackground];
    topAppearance.backgroundColor = [UIColor clearColor];
    topAppearance.shadowColor = [UIColor clearColor];
    self.topToolbar.standardAppearance = topAppearance;
    if (@available(iOS 15.0, *)) {
        self.topToolbar.scrollEdgeAppearance = topAppearance;
    }
    self.topToolbar.backgroundColor = [UIColor clearColor];
    self.topToolbar.translucent = YES;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
        configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold];
    self.closeItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"xmark"
                              withConfiguration:cfg]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(pickFromLibrary)];
    self.closeItem.accessibilityLabel = self.extensionMode ? @"关闭" : @"换图";
    self.saveItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"square.and.arrow.down"
                              withConfiguration:cfg]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(saveImage)];
    self.saveItem.accessibilityLabel = @"保存";
    self.shareItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"
                              withConfiguration:cfg]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(shareImage)];
    self.shareItem.accessibilityLabel = @"分享";
    // v5.63: no permanent status pill in the toolbar (user removed
    // the OCR count + its capsule). The label stays as a transient
    // feedback item: zero-width/hidden normally, shown briefly by
    // tmShowStatus: for important messages only.
    [self.statusLabel removeFromSuperview];
    self.statusLabel.frame = CGRectMake(0, 0, 0, 32);
    self.statusLabel.hidden = YES;
    self.statusItem = [[UIBarButtonItem alloc]
        initWithCustomView:self.statusLabel];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    // v5.63: status item not in the bar normally -- no pill, no
    // reserved width. tmShowStatus: inserts it transiently.
    self.topToolbar.items = @[self.closeItem, flex,
                              self.shareItem, self.saveItem];
    [self.view addSubview:self.topToolbar];

    // Context pill: current tool's controls
    self.contextPill = TMMakeGlassView(28);
    [self.view addSubview:self.contextPill];
    UIView *pill = self.contextPill.contentView;
    self.styleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *styleCfg = [UIImageSymbolConfiguration
        configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
    [self.styleButton setImage:[UIImage systemImageNamed:@"slider.horizontal.3"
                                       withConfiguration:styleCfg]
                      forState:UIControlStateNormal];
    self.styleButton.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.styleButton.accessibilityLabel = @"样式";
    [self.styleButton addTarget:self action:@selector(toggleStylePopover)
               forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:self.styleButton];

    self.stylePopover = TMMakeGlassView(28);
    self.stylePopover.alpha = 0;
    self.stylePopover.hidden = YES;
    [self.view addSubview:self.stylePopover];
    for (UIView *control in @[self.modeControl, self.sizeControl, self.sizeSlider,
                              self.alphaSlider, self.sizeLabel, self.alphaLabel,
                              self.hintLabel]) {
        [control removeFromSuperview];
        [self.stylePopover.contentView addSubview:control];
    }
    // Single color button in the pill; choices live in a popover.
    self.colorButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.colorButton.accessibilityLabel = @"颜色";
    self.colorButtonDot = [[UIView alloc] initWithFrame:CGRectMake(5, 7, 30, 30)];
    self.colorButtonDot.layer.cornerRadius = 15;
    self.colorButtonDot.layer.borderWidth = 1;
    self.colorButtonDot.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.15].CGColor;
    self.colorButtonDot.userInteractionEnabled = NO;
    [self.colorButton addSubview:self.colorButtonDot];
    [self.colorButton addTarget:self action:@selector(toggleColorPopover)
               forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:self.colorButton];

    self.undoPillButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *undoCfg = [UIImageSymbolConfiguration
        configurationWithPointSize:19 weight:UIImageSymbolWeightRegular];
    [self.undoPillButton setImage:[UIImage systemImageNamed:@"arrow.uturn.backward"
                                           withConfiguration:undoCfg]
                         forState:UIControlStateNormal];
    self.undoPillButton.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.undoPillButton.accessibilityLabel = @"撤销";
    [self.undoPillButton addTarget:self action:@selector(undo)
                  forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:self.undoPillButton];

    self.colorPopover = TMMakeGlassView(26);
    self.colorPopover.alpha = 0;
    self.colorPopover.hidden = YES;
    [self.view addSubview:self.colorPopover];
    for (UIButton *dot in self.colorButtons) {
        [dot removeFromSuperview];
        [self.colorPopover.contentView addSubview:dot];
    }
    [self.paletteButton removeFromSuperview];
    [self.colorPopover.contentView addSubview:self.paletteButton];

    // Palette: circular tool grid, hidden until main button tapped
    self.paletteView = [[UIView alloc] init];
    self.paletteView.alpha = 0;
    self.paletteView.hidden = YES;
    [self.view addSubview:self.paletteView];
    NSArray<NSString *> *toolNames = @[@"荧光笔", @"矩形", @"箭头", @"文字", @"模糊", @"聚光灯", @"序号"];
    for (NSUInteger i = 0; i < self.toolButtons.count; i++) {
        UIButton *button = self.toolButtons[i];
        [button removeFromSuperview];
        // icon-only circle; label sits beneath
        UIButtonConfiguration *config = button.configuration;
        config.title = nil;
        config.contentInsets = NSDirectionalEdgeInsetsZero;
        button.configuration = config;
        button.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.88];
        button.layer.cornerRadius = 27;
        button.layer.shadowColor = [UIColor blackColor].CGColor;
        button.layer.shadowOpacity = 0.14;
        button.layer.shadowRadius = 8;
        button.layer.shadowOffset = CGSizeMake(0, 3);
        [self.paletteView addSubview:button];
        UILabel *label = [self makePaletteLabel:toolNames[i]];
        [self.paletteView addSubview:label];
        [self.toolLabels addObject:label];
    }
    NSArray<NSString *> *actionSymbols = @[@"trash"];
    NSArray<NSString *> *actionNames = @[@"清空"];
    NSArray<NSString *> *actionSelectors = @[@"clearAll"];
    for (NSUInteger i = 0; i < actionSymbols.count; i++) {
        UIButton *button = [self makeCircleButton:actionSymbols[i]
                                           action:NSSelectorFromString(actionSelectors[i])
                                            label:actionNames[i]];
        [self.paletteView addSubview:button];
        [self.actionButtons addObject:button];
        UILabel *label = [self makePaletteLabel:actionNames[i]];
        [self.paletteView addSubview:label];
        [self.actionLabels addObject:label];
    }

    // Six circular tools at the very bottom, label under each; no clear button.
    NSArray<NSNumber *> *savedOrder = [[NSUserDefaults standardUserDefaults]
        arrayForKey:@"tm_tool_order"];
    BOOL orderValid = savedOrder.count == self.toolButtons.count &&
        [NSSet setWithArray:savedOrder].count == savedOrder.count;
    if (orderValid) {
        for (NSNumber *toolID in savedOrder) {
            if (![toolID isKindOfClass:[NSNumber class]] ||
                toolID.integerValue < 0 ||
                toolID.integerValue >= (NSInteger)self.toolButtons.count) {
                orderValid = NO; break;
            }
        }
    }
    if (orderValid) {
        NSMutableArray *orderedButtons = [NSMutableArray array];
        NSMutableArray *orderedLabels = [NSMutableArray array];
        for (NSNumber *toolID in savedOrder) {
            [orderedButtons addObject:self.toolButtons[toolID.unsignedIntegerValue]];
            [orderedLabels addObject:self.toolLabels[toolID.unsignedIntegerValue]];
        }
        self.toolButtons = orderedButtons;
        self.toolLabels = orderedLabels;
    }
    self.contextPill.hidden = YES;
    // v5.53 original tool bar: real system UITabBar (standalone).
    // No custom background or appearance overrides: iOS 26/27
    // renders its own floating Liquid Glass bar + selection lens.
    // 8 items (7 tools in saved order + crop action far right);
    // the system shrinks them to fit one row.
    for (UIButton *button in self.toolButtons) {
        [button removeFromSuperview];
        button.hidden = YES;
    }
    for (UILabel *label in self.toolLabels) {
        [label removeFromSuperview];
        label.hidden = YES;
    }
    self.toolTabBar = [[UITabBar alloc] init];
    self.toolTabBar.delegate = self;
    self.toolTabBar.tintColor = [UIColor blackColor];
    self.toolTabBar.unselectedItemTintColor =
        [UIColor colorWithWhite:0.45 alpha:1.0];
    self.toolTabBar.itemPositioning = UITabBarItemPositioningFill;
    NSArray<NSString *> *toolTitles = @[@"荧光笔", @"矩形", @"箭头",
                                        @"文字", @"模糊", @"聚光灯", @"序号"];
    self.toolTabItems = [NSMutableArray array];
    for (UIButton *button in self.toolButtons) {
        NSInteger toolID = button.tag - 300;
        UIImage *icon = (toolID >= 0 &&
                         toolID < (NSInteger)self.toolImages.count)
            ? self.toolImages[toolID] : nil;
        icon = [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        UITabBarItem *item = [[UITabBarItem alloc]
            initWithTitle:toolTitles[toolID] image:icon tag:toolID];
        [self.toolTabItems addObject:item];
        if (toolID == self.tool) self.toolTabBar.selectedItem = item;
    }
    // Crop action, far right. Tag 7: outside the TMTool range.
    UIImage *cropIcon = [[UIImage systemImageNamed:@"crop"]
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UITabBarItem *cropItem = [[UITabBarItem alloc]
        initWithTitle:@"裁切" image:cropIcon tag:7];
    [self.toolTabItems addObject:cropItem];
    self.toolTabBar.items = self.toolTabItems;
    // Double-tap a tool -> options panel (v5.37). cancelsTouches
    // InView = NO + simultaneous recognition so the system
    // lens-drag and single-tap selection keep working; the first
    // tap selects the tool, the second opens its panel.
    UITapGestureRecognizer *tabDoubleTap =
        [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(tmTabBarDoubleTapped:)];
    tabDoubleTap.numberOfTapsRequired = 2;
    tabDoubleTap.cancelsTouchesInView = NO;
    tabDoubleTap.delegate = self;
    [self.toolTabBar addGestureRecognizer:tabDoubleTap];
    [self.view addSubview:self.toolTabBar];
    for (UIButton *button in self.actionButtons) button.hidden = YES;
    for (UILabel *label in self.actionLabels) label.hidden = YES;
    self.paletteView.hidden = YES;

    // v5.58: undo/delete circles inside a UIGlassContainerEffect
    // so the two glass discs merge/morph natively when delete
    // appears beside undo. Falls back to a plain container view
    // (same layout) where the container effect is unavailable.
    self.actionGlassContainer = TMMakeGlassContainerView(8);
    if (!self.actionGlassContainer) {
        self.actionGlassContainer =
            [[UIVisualEffectView alloc] initWithEffect:nil];
    }
    self.actionGlassContainer.hidden = YES;
    [self.view addSubview:self.actionGlassContainer];
    UIView *actionHost = self.actionGlassContainer.contentView;

    self.undoGlass = TMMakeGlassView(24);
    self.undoGlass.hidden = YES;
    [actionHost addSubview:self.undoGlass];
    [self.undoPillButton removeFromSuperview];
    [self.undoGlass.contentView addSubview:self.undoPillButton];

    self.deleteGlass = TMMakeGlassView(24);
    self.deleteGlass.hidden = YES;
    [actionHost addSubview:self.deleteGlass];
    self.deleteButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *trashCfg = [UIImageSymbolConfiguration
        configurationWithPointSize:19 weight:UIImageSymbolWeightRegular];
    [self.deleteButton setImage:[UIImage systemImageNamed:@"trash"
                                          withConfiguration:trashCfg]
                       forState:UIControlStateNormal];
    self.deleteButton.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.deleteButton.accessibilityLabel = @"删除选中标记";
    [self.deleteButton addTarget:self action:@selector(deleteSelectedMark)
                forControlEvents:UIControlEventTouchUpInside];
    [self.deleteGlass.contentView addSubview:self.deleteButton];

    // Options panel: color + style, only on double-tap of a tool/mark
    // v5.58: options live in a system popover (see showOptionsPanel);
    // the panel itself is a plain container, system supplies the
    // material, arrow, drag/dismiss animation.
    self.optionsPanel = [[UIView alloc] init];
    self.optionsPanel.backgroundColor = [UIColor clearColor];
    for (UIView *control in @[self.sizeControl, self.sizeSlider, self.alphaSlider,
                              self.sizeLabel]) {
        [control removeFromSuperview];
        [self.optionsPanel addSubview:control];
    }
    for (UIButton *dot in self.colorButtons) {
        [dot removeFromSuperview];
        [self.optionsPanel addSubview:dot];
    }
    [self.paletteButton removeFromSuperview];
    [self.optionsPanel addSubview:self.paletteButton];
    self.stylePopover.hidden = YES;
    self.colorPopover.hidden = YES;
    self.confirmButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.confirmButton setTitle:@"确定" forState:UIControlStateNormal];
    self.confirmButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [self.confirmButton addTarget:self action:@selector(confirmOptions)
                 forControlEvents:UIControlEventTouchUpInside];
    [self.optionsPanel addSubview:self.confirmButton];
    // v5.39: shown only while editing an existing text element;
    // the content is edited right here in the panel -- no
    // add/edit-text alert pops up anymore.
    self.editContentField = [[UITextField alloc] init];
    self.editContentField.placeholder = @"输入文字";
    self.editContentField.font =
        [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.editContentField.textColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.editContentField.backgroundColor =
        [UIColor colorWithWhite:0.0 alpha:0.06];
    self.editContentField.layer.cornerRadius = 20;
    self.editContentField.layer.cornerCurve = kCACornerCurveContinuous;
    self.editContentField.returnKeyType = UIReturnKeyDone;
    self.editContentField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.editContentField.delegate = self;
    UIView *fieldPad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 16, 1)];
    self.editContentField.leftView = fieldPad;
    self.editContentField.leftViewMode = UITextFieldViewModeAlways;
    self.editContentField.hidden = YES;
    [self.editContentField addTarget:self
                              action:@selector(editContentFieldChanged)
                    forControlEvents:UIControlEventEditingChanged];
    [self.optionsPanel addSubview:self.editContentField];
    self.textBGRGBA = [[NSUserDefaults standardUserDefaults] arrayForKey:@"tm_text_bg_rgba"];
    self.textStrokeRGBA = [[NSUserDefaults standardUserDefaults] arrayForKey:@"tm_text_stroke_rgba"];
    // v5.47: outline width spec. v5.49: default 22 on the square
    // curve = rim of ~3.6% of font size (fine outline).
    NSUserDefaults *specDefaults = [NSUserDefaults standardUserDefaults];
    self.textStrokeWidth = [specDefaults objectForKey:@"tm_text_stroke_width"]
        ? MAX(0, MIN(40, [specDefaults doubleForKey:@"tm_text_stroke_width"]))
        : 22;
    self.fontColorLabel = [[UILabel alloc] init];
    self.fontColorLabel.text = @"字色";
    self.fontColorLabel.font = [UIFont systemFontOfSize:13];
    self.fontColorLabel.textColor = [UIColor colorWithWhite:0.35 alpha:1.0];
    [self.optionsPanel addSubview:self.fontColorLabel];
    self.bgColorLabel = [[UILabel alloc] init];
    self.bgColorLabel.text = @"底色";
    self.bgColorLabel.font = [UIFont systemFontOfSize:13];
    self.bgColorLabel.textColor = [UIColor colorWithWhite:0.35 alpha:1.0];
    [self.optionsPanel addSubview:self.bgColorLabel];
    self.strokeColorLabel = [[UILabel alloc] init];
    self.strokeColorLabel.text = @"描边";
    self.strokeColorLabel.font = [UIFont systemFontOfSize:13];
    self.strokeColorLabel.textColor = [UIColor colorWithWhite:0.35 alpha:1.0];
    [self.optionsPanel addSubview:self.strokeColorLabel];

    // Background: none / white / black / yellow / color library
    self.bgNoneButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.bgNoneButton.accessibilityLabel = @"无底";
    UIImageSymbolConfiguration *slashCfg = [UIImageSymbolConfiguration
        configurationWithPointSize:24 weight:UIImageSymbolWeightRegular];
    [self.bgNoneButton setImage:[UIImage systemImageNamed:@"circle.slash"
                                         withConfiguration:slashCfg]
                       forState:UIControlStateNormal];
    self.bgNoneButton.tintColor = [UIColor colorWithWhite:0.45 alpha:1.0];
    [self.bgNoneButton addTarget:self action:@selector(bgNoneTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [self.optionsPanel addSubview:self.bgNoneButton];
    NSArray<UIColor *> *bgPresets = TMHighlightColors();
    for (NSUInteger i = 0; i < bgPresets.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = (NSInteger)i;
        UIView *dotView = [[UIView alloc] initWithFrame:CGRectMake(6, 6, 28, 28)];
        dotView.backgroundColor = bgPresets[i];
        dotView.layer.cornerRadius = 14;
        dotView.layer.borderWidth = 1;
        dotView.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.18].CGColor;
        dotView.userInteractionEnabled = NO;
        [button addSubview:dotView];
        [button addTarget:self action:@selector(bgColorTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [self.optionsPanel addSubview:button];
        [self.bgColorButtons addObject:button];
        [self.bgDotViews addObject:dotView];
    }
    self.bgPaletteButton = [[UIColorWell alloc] init];
    self.bgPaletteButton.accessibilityLabel = @"底色色库";
    self.bgPaletteButton.supportsAlpha = NO;
    [self.bgPaletteButton addTarget:self action:@selector(bgWellChanged:)
                 forControlEvents:UIControlEventValueChanged];
    [self.optionsPanel addSubview:self.bgPaletteButton];

    // v5.39: text outline row: none / presets / color library,
    // same set and layout as the background row above it.
    self.strokeNoneButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.strokeNoneButton.accessibilityLabel = @"无描边";
    [self.strokeNoneButton setImage:[UIImage systemImageNamed:@"circle.slash"
                                         withConfiguration:slashCfg]
                       forState:UIControlStateNormal];
    self.strokeNoneButton.tintColor = [UIColor colorWithWhite:0.45 alpha:1.0];
    [self.strokeNoneButton addTarget:self action:@selector(strokeNoneTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [self.optionsPanel addSubview:self.strokeNoneButton];
    for (NSUInteger i = 0; i < bgPresets.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = (NSInteger)i;
        UIView *dotView = [[UIView alloc] initWithFrame:CGRectMake(6, 6, 28, 28)];
        dotView.backgroundColor = bgPresets[i];
        dotView.layer.cornerRadius = 14;
        dotView.layer.borderWidth = 1;
        dotView.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.18].CGColor;
        dotView.userInteractionEnabled = NO;
        [button addSubview:dotView];
        [button addTarget:self action:@selector(strokeColorTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [self.optionsPanel addSubview:button];
        [self.strokeColorButtons addObject:button];
        [self.strokeDotViews addObject:dotView];
    }
    self.strokePaletteButton = [[UIColorWell alloc] init];
    self.strokePaletteButton.accessibilityLabel = @"描边色库";
    self.strokePaletteButton.supportsAlpha = NO;
    [self.strokePaletteButton addTarget:self action:@selector(strokeWellChanged:)
                 forControlEvents:UIControlEventValueChanged];
    [self.optionsPanel addSubview:self.strokePaletteButton];

    // v5.47: outline width slider under the outline color row.
    // Disabled (dimmed) while no outline color is selected.
    self.strokeWidthLabel = [[UILabel alloc] init];
    self.strokeWidthLabel.text = @"粗细";
    self.strokeWidthLabel.font = [UIFont systemFontOfSize:13];
    self.strokeWidthLabel.textColor = [UIColor colorWithWhite:0.35 alpha:1.0];
    [self.optionsPanel addSubview:self.strokeWidthLabel];
    self.strokeWidthSlider = [[UISlider alloc] init];
    self.strokeWidthSlider.minimumValue = 0;
    self.strokeWidthSlider.maximumValue = 40;
    self.strokeWidthSlider.value = self.textStrokeWidth;
    self.strokeWidthSlider.minimumTrackTintColor =
        [UIColor colorWithWhite:0.15 alpha:1.0];
    self.strokeWidthSlider.accessibilityLabel = @"描边粗细";
    [self.strokeWidthSlider addTarget:self
                               action:@selector(strokeWidthSliderChanged)
                     forControlEvents:UIControlEventValueChanged];
    [self.strokeWidthSlider addTarget:self action:@selector(beginSliderPreview)
                     forControlEvents:UIControlEventTouchDown];
    [self.strokeWidthSlider addTarget:self action:@selector(endSliderPreview)
                     forControlEvents:UIControlEventTouchUpInside |
                                      UIControlEventTouchUpOutside |
                                      UIControlEventTouchCancel];
    [self.optionsPanel addSubview:self.strokeWidthSlider];
    [self syncStrokeDots];

    // v5.37: no canvas long-press; double-tap opens the edit panel.
    // delaysTouchesBegan = NO so single-tap select/drag stays instant
    // (no requireGestureRecognizerToFail anywhere).
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(canvasDoubleTapped:)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.delaysTouchesBegan = NO;
    doubleTap.cancelsTouchesInView = NO;
    [self.overlay addGestureRecognizer:doubleTap];

    // Main floating button (retired, kept hidden)
    self.mainGlass = TMMakeGlassView(28);
    self.mainGlass.hidden = YES;
    [self.view addSubview:self.mainGlass];
    self.mainButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.mainButton.tintColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.mainButton.accessibilityLabel = @"工具";
    [self.mainButton addTarget:self action:@selector(togglePalette)
              forControlEvents:UIControlEventTouchUpInside];
    [self.mainGlass.contentView addSubview:self.mainButton];

}

#pragma mark - Easeout motion (v5.25)

- (BOOL)tmReduceMotion {
    return UIAccessibilityIsReduceMotionEnabled();
}

// Smooth curve (0.2, 0.9, 0.2, 1) via property animator.
- (void)tmSmoothAnimate:(NSTimeInterval)duration
                  delay:(NSTimeInterval)delay
             animations:(void (^)(void))animations
             completion:(void (^)(void))completion {
    UIViewPropertyAnimator *animator = [[UIViewPropertyAnimator alloc]
        initWithDuration:duration
          timingParameters:[[UICubicTimingParameters alloc]
              initWithControlPoint1:CGPointMake(0.2, 0.9)
                      controlPoint2:CGPointMake(0.2, 1.0)]];
    [animator addAnimations:animations];
    if (completion) {
        [animator addCompletion:^(UIViewAnimatingPosition pos) { completion(); }];
    }
    [animator startAnimationAfterDelay:delay];
}

- (void)toolPressDown:(UIButton *)button {
    if ([self tmReduceMotion] || button == self.draggedToolButton) return;
    [UIView animateWithDuration:0.2 delay:0
         usingSpringWithDamping:1.0 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        button.transform = CGAffineTransformMakeScale(0.965, 0.965);
    } completion:nil];
}

- (void)toolPressUp:(UIButton *)button {
    // Long-press drag owns the transform (scale 1.15) while it runs.
    if (button == self.draggedToolButton) return;
    if ([self tmReduceMotion]) { button.transform = CGAffineTransformIdentity; return; }
    [UIView animateWithDuration:0.35 delay:0
         usingSpringWithDamping:0.8 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        button.transform = CGAffineTransformIdentity;
    } completion:nil];
}

// v5.58: undo/delete visibility drives the glass container:
// discs toggle hidden, the container frame springs so the
// UIGlassContainerEffect morphs them together/apart natively.
- (void)syncUndoVisibility {
    BOOL shouldShow = self.undoStack.count > 0;
    if (shouldShow == self.undoShown) return;
    self.undoShown = shouldShow;
    self.undoGlass.hidden = !shouldShow;
    if (!self.cropActive)
        [self.view bringSubviewToFront:self.actionGlassContainer];
    [self tmSpringActionGlass];
}

- (BOOL)tmHasSelection {
    return (self.selectedIndex >= 0 &&
            self.selectedIndex < (NSInteger)self.elements.count) ||
           self.editingMarkStyle != nil;
}

- (void)syncDeleteVisibility {
    BOOL shouldShow = [self tmHasSelection];
    if (shouldShow == self.deleteShown) return;
    self.deleteShown = shouldShow;
    self.deleteGlass.hidden = !shouldShow;
    if (!self.cropActive)
        [self.view bringSubviewToFront:self.actionGlassContainer];
    [self tmSpringActionGlass];
}

- (void)deleteSelectedMark {
    if (![self tmHasSelection]) return;
    [self pushUndo]; // undo restores the deleted mark
    if (self.selectedIndex >= 0 &&
        self.selectedIndex < (NSInteger)self.elements.count) {
        [self.elements removeObjectAtIndex:self.selectedIndex];
        NSInteger next = 1; // number labels renumber after deletion
        for (NSMutableDictionary *el in self.elements) {
            if ([el[@"type"] integerValue] == TMToolNumber) el[@"number"] = @(next++);
        }
    } else if (self.editingMarkStyle) {
        // Highlight: delete the whole batch sharing this style.
        NSMutableArray *keys = [NSMutableArray array];
        for (NSNumber *key in self.marks) {
            if ([self.marks[key] isEqual:self.editingMarkStyle]) [keys addObject:key];
        }
        [self.marks removeObjectsForKeys:keys];
    }
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    self.movingIndex = -1;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (self.optionsOpen) [self hideOptionsPanel];
    [self.overlay setNeedsDisplay];
    [self syncDeleteVisibility];
}

#pragma mark - v5.53 system tab bar (original Liquid Glass)

- (CGRect)tmCapsuleFrame {
    // v5.53: system tab bar anchored to the bottom, safe area
    // included in its height so the system lays items out itself
    // and renders the floating Liquid Glass capsule inside.
    CGRect b = self.view.bounds;
    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat height = 49 + safeBottom;
    return CGRectMake(0, b.size.height - height, b.size.width, height);
}

- (CGFloat)tmToolItemWidth {
    return self.view.bounds.size.width / 8.0;
}

- (NSInteger)tmSelectedSlot {
    for (NSUInteger i = 0; i < self.toolTabItems.count; i++)
        if (self.toolTabItems[i].tag == self.tool) return (NSInteger)i;
    return 0;
}

// v5.58: bounce the selected tab's SF Symbol (system symbol
// effect). Tab item image views are private; find them by
// geometry, guarded -- if the hierarchy differs, no bounce.
- (void)tmBounceTabIconAtSlot:(NSInteger)slot {
    NSArray<UIImageView *> *icons = [self tmTabIconViews];
    if (slot >= 0 && slot < (NSInteger)icons.count) {
        TMAddSymbolBounce(icons[slot]);
    }
}

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    if (item.tag == 7) { // crop action, not a tool: never stays selected
        tabBar.selectedItem = self.toolTabItems[[self tmSelectedSlot]];
        [self enterCropMode]; // no image -> status hint only
        return;
    }
    for (UIButton *button in self.toolButtons) {
        if (button.tag - 300 == item.tag) {
            [self toolTapped:button];
            [self tmBounceTabIconAtSlot:[self tmSelectedSlot]];
            return;
        }
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    return YES; // never steal the system lens-drag gesture
}

- (void)tmTabBarDoubleTapped:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateEnded) return;
    CGPoint loc = [recognizer locationInView:self.toolTabBar];
    if (loc.y > self.toolTabBar.bounds.size.height -
                    self.view.safeAreaInsets.bottom + 12) return;
    NSInteger slot = -1;
    NSArray<UIImageView *> *icons = [self tmTabIconViews];
    if (icons.count == self.toolTabItems.count) {
        CGFloat best = CGFLOAT_MAX;
        for (NSUInteger i = 0; i < icons.count; i++) {
            CGRect f = [icons[i] convertRect:icons[i].bounds
                                       toView:self.toolTabBar];
            CGFloat d = fabs(CGRectGetMidX(f) - loc.x);
            if (d < best) { best = d; slot = (NSInteger)i; }
        }
    } else {
        CGFloat itemW = [self tmToolItemWidth];
        if (itemW <= 0) return;
        slot = (NSInteger)floor(loc.x / itemW);
    }
    slot = MAX(0, MIN((NSInteger)self.toolTabItems.count - 1, slot));
    UITabBarItem *item = self.toolTabItems[slot];
    if (item.tag == 7) { // crop: no options panel, just enter
        [self enterCropMode];
        return;
    }
    UIButton *button = nil;
    for (UIButton *candidate in self.toolButtons) {
        if (candidate.tag - 300 == item.tag) { button = candidate; break; }
    }
    if (!button) return;
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (self.optionsOpen && self.tool == button.tag - 300) {
        [self hideOptionsPanel];
        return;
    }
    [self toolTapped:button]; // also syncs tabBar.selectedItem
    [self showOptionsPanel];
}

// v5.58: options in a system popover anchored to the tool tab
// bar. System supplies material, arrow and dismiss animation;
// tapping the canvas dismisses (popover outside-tap), double-tap
// tool toggles, keyboard repositions it natively.
- (CGRect)tmTabSlotRect:(NSInteger)slot {
    // Actual icon geometry (floating capsule is inset, slots are
    // not screen-width/8); falls back to even division.
    NSArray<UIImageView *> *icons = [self tmTabIconViews];
    if (slot >= 0 && slot < (NSInteger)icons.count) {
        CGRect f = [icons[slot] convertRect:icons[slot].bounds
                                     toView:self.toolTabBar];
        return CGRectMake(f.origin.x - 10, 0, f.size.width + 20,
                          self.toolTabBar.bounds.size.height);
    }
    CGFloat itemW = [self tmToolItemWidth];
    return CGRectMake(itemW * slot, 0, itemW,
                      self.toolTabBar.bounds.size.height);
}

- (NSArray<UIImageView *> *)tmTabIconViews {
    NSMutableArray<UIImageView *> *icons = [NSMutableArray array];
    NSMutableArray<UIView *> *stack =
        [NSMutableArray arrayWithObject:self.toolTabBar];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:[UIImageView class]] &&
            v.bounds.size.width > 8 && v.bounds.size.width < 60 &&
            v.bounds.size.height > 8 && v.bounds.size.height < 60) {
            [icons addObject:(UIImageView *)v];
        }
        [stack addObjectsFromArray:v.subviews];
    }
    if (icons.count != self.toolTabItems.count) return @[];
    [icons sortUsingComparator:^NSComparisonResult(UIImageView *a,
                                                    UIImageView *b) {
        CGFloat ax = [a convertRect:a.bounds toView:self.toolTabBar].origin.x;
        CGFloat bx = [b convertRect:b.bounds toView:self.toolTabBar].origin.x;
        if (fabs(ax - bx) < 0.5) return NSOrderedSame;
        return ax < bx ? NSOrderedAscending : NSOrderedDescending;
    }];
    return icons;
}

- (void)showOptionsPanel {
    if (self.optionsOpen && self.optionsVC &&
        self.presentedViewController == self.optionsVC) {
        // Refresh anchor/content for the (possibly new) tool.
        self.optionsVC.popoverPresentationController.sourceRect =
            [self tmTabSlotRect:[self tmSelectedSlot]];
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        return;
    }
    if (self.presentedViewController) {
        // Dismissal (context menu / previous popover) may still be
        // animating; retry once instead of silently dropping.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!weakSelf.optionsOpen &&
                !weakSelf.presentedViewController) {
                [weakSelf showOptionsPanel];
            }
        });
        return;
    }
    self.optionsOpen = YES;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded]; // computes optionsPanelHeight
    TMOptionsViewController *vc = [[TMOptionsViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    __weak typeof(self) weakSelf = self;
    vc.layoutBlock = ^(CGSize size) {
        [weakSelf layoutOptionsContentsWithWidth:size.width];
    };
    [vc.view addSubview:self.optionsPanel];
    CGFloat panelW = MIN(MAX(0, self.view.bounds.size.width - 16), 460);
    vc.preferredContentSize = CGSizeMake(panelW, self.optionsPanelHeight);
    vc.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController *pop = vc.popoverPresentationController;
    pop.delegate = self;
    pop.sourceView = self.toolTabBar;
    pop.sourceRect = [self tmTabSlotRect:[self tmSelectedSlot]];
    pop.permittedArrowDirections = UIPopoverArrowDirectionDown |
                                   UIPopoverArrowDirectionUp;
    // Tool bar + undo/delete stay tappable while panel is open
    // (double-tap switch/close, delete circle) like the old panel.
    pop.passthroughViews = @[self.toolTabBar, self.actionGlassContainer,
                             self.scrollView];
    self.optionsVC = vc;
    [self presentViewController:vc animated:YES completion:nil];
    [self.overlay setNeedsDisplay];
    [self tmSpringActionGlass]; // lift undo/delete above popover
}

- (void)tmDropPhantomOptionsUndo {
    NSDictionary *snap = self.optionsUndoSnapshot;
    self.optionsUndoSnapshot = nil;
    if (!snap || ![self.undoStack containsObject:snap]) return;
    BOOL same = [snap[@"marks"] isEqual:self.marks] &&
        [snap[@"elements"] isEqual:self.elements];
    if (same) {
        [self.undoStack removeObject:snap];
        [self syncUndoVisibility];
    }
}

- (void)hideOptionsPanel {
    if (!self.optionsOpen) return;
    self.optionsOpen = NO;
    [self tmDropPhantomOptionsUndo];
    [self.editContentField resignFirstResponder];
    if (self.optionsVC &&
        self.presentedViewController == self.optionsVC) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
    self.optionsVC = nil;
    [self tmSpringActionGlass];
}

- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:
    (UIPresentationController *)controller {
    return UIModalPresentationNone; // popover even on iPhone
}

- (void)presentationControllerDidDismiss:
    (UIPresentationController *)presentationController {
    if (presentationController.presentedViewController == self.optionsVC) {
        self.optionsOpen = NO;
        self.optionsVC = nil;
        [self tmDropPhantomOptionsUndo];
        [self.editContentField resignFirstResponder];
        [self tmSpringActionGlass];
        [self syncDeleteVisibility];
    }
}

- (void)applyTextBG {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (self.textBGRGBA) [defaults setObject:self.textBGRGBA forKey:@"tm_text_bg_rgba"];
    else [defaults removeObjectForKey:@"tm_text_bg_rgba"];
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
        NSMutableDictionary *el = self.elements[self.selectedIndex];
        if ([el[@"type"] integerValue] == TMToolText) {
            if (self.textBGRGBA) el[@"bgRGBA"] = self.textBGRGBA;
            else [el removeObjectForKey:@"bgRGBA"];
            [el removeObjectForKey:@"bg"];
            self.cacheDirty = YES;
            self.lastDragBounds = CGRectNull;
            [self.overlay setNeedsDisplay];
        }
    }
    [self syncBGDots];
}

- (void)syncBGDots {
    NSArray<UIColor *> *bgPresets = TMHighlightColors();
    BOOL matched = NO;
    for (NSUInteger i = 0; i < self.bgDotViews.count; i++) {
        BOOL selected = self.textBGRGBA &&
            [TMColorToRGBA(bgPresets[i]) isEqual:self.textBGRGBA];
        if (selected) matched = YES;
        self.bgDotViews[i].layer.borderWidth = selected ? 2.5 : 1;
        self.bgDotViews[i].layer.borderColor = selected
            ? [UIColor blackColor].CGColor
            : [UIColor colorWithWhite:0.0 alpha:0.18].CGColor;
    }
    if (self.bgPaletteButton) {
        self.bgPaletteButton.selectedColor = self.textBGRGBA
            ? TMColorFromRGBA(self.textBGRGBA) : nil;
    }
    self.bgNoneButton.tintColor = self.textBGRGBA
        ? [UIColor colorWithWhite:0.45 alpha:1.0] : [UIColor blackColor];
}

- (void)bgNoneTapped {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    self.textBGRGBA = nil;
    [self applyTextBG];
}

- (void)bgColorTapped:(UIButton *)sender {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    NSArray<UIColor *> *bgPresets = TMHighlightColors();
    self.textBGRGBA = TMColorToRGBA(bgPresets[sender.tag]);
    [self applyTextBG];
}


- (void)applyTextStroke {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (self.textStrokeRGBA) [defaults setObject:self.textStrokeRGBA forKey:@"tm_text_stroke_rgba"];
    else [defaults removeObjectForKey:@"tm_text_stroke_rgba"];
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
        NSMutableDictionary *el = self.elements[self.selectedIndex];
        if ([el[@"type"] integerValue] == TMToolText) {
            if (self.textStrokeRGBA) el[@"strokeRGBA"] = self.textStrokeRGBA;
            else [el removeObjectForKey:@"strokeRGBA"];
            el[@"strokeWidth"] = @(self.textStrokeWidth);
            self.cacheDirty = YES;
            self.lastDragBounds = CGRectNull;
            [self.overlay setNeedsDisplay];
        }
    }
    [self syncStrokeDots];
}

- (void)syncStrokeDots {
    NSArray<UIColor *> *presets = TMHighlightColors();
    BOOL matched = NO;
    for (NSUInteger i = 0; i < self.strokeDotViews.count; i++) {
        BOOL selected = self.textStrokeRGBA &&
            [TMColorToRGBA(presets[i]) isEqual:self.textStrokeRGBA];
        if (selected) matched = YES;
        self.strokeDotViews[i].layer.borderWidth = selected ? 2.5 : 1;
        self.strokeDotViews[i].layer.borderColor = selected
            ? [UIColor blackColor].CGColor
            : [UIColor colorWithWhite:0.0 alpha:0.18].CGColor;
    }
    if (self.strokePaletteButton) {
        self.strokePaletteButton.selectedColor = self.textStrokeRGBA
            ? TMColorFromRGBA(self.textStrokeRGBA) : nil;
    }
    self.strokeNoneButton.tintColor = self.textStrokeRGBA
        ? [UIColor colorWithWhite:0.45 alpha:1.0] : [UIColor blackColor];
    // v5.47: width slider only works with an outline color on.
    BOOL strokeOn = self.textStrokeRGBA != nil;
    self.strokeWidthSlider.enabled = strokeOn;
    self.strokeWidthSlider.alpha = strokeOn ? 1.0 : 0.35;
    self.strokeWidthLabel.alpha = strokeOn ? 1.0 : 0.35;
    if (fabs(self.strokeWidthSlider.value - self.textStrokeWidth) > 0.01) {
        self.strokeWidthSlider.value = self.textStrokeWidth;
    }
}

#pragma mark - Slider preview (v5.51)

// Touch-down on the size / outline-width slider: enter preview mode.
// The static scene is cached once with the selected element excluded
// (same path as element dragging), so each frame only re-rasterizes
// the element's dirty rect instead of the whole image-pixel overlay.
- (void)startPreviewLink {
    if (self.previewLink) return;
    self.previewRedrawPending = NO;
    self.previewDirtyRect = CGRectNull;
    self.previewLink = [CADisplayLink displayLinkWithTarget:self
                                                    selector:@selector(previewLinkTick)];
    [self.previewLink addToRunLoop:[NSRunLoop mainRunLoop]
                           forMode:NSRunLoopCommonModes];
}

- (void)stopPreviewLinkIfIdle {
    if (self.sliderPreview || self.dragPreview) return;
    [self.previewLink invalidate];
    self.previewLink = nil;
    self.previewRedrawPending = NO;
    self.previewDirtyRect = CGRectNull;
    [self.previewOutlineCache removeAllObjects];
}

- (void)beginSliderPreview {
    if (self.sliderPreview) return;
    self.sliderPreview = YES;
    self.cacheDirty = YES; // rebuild excluding the selected element
    [self startPreviewLink];
}

// v5.52: blue-dot resize drags (text corners, rect/blur/spotlight
// corners, arrow endpoints) get the same preview treatment as the
// sliders: display-resolution outline stamping, dirty-rect-only
// redraws coalesced to one per display frame, static scene from
// cache. Before this, every touch move re-stamped the text outline
// at full image resolution (font size changes every move, so the
// outline cache always missed) and the drag stuttered.
- (void)beginDragPreview {
    if (self.dragPreview) return;
    self.dragPreview = YES;
    [self startPreviewLink];
}

- (void)endDragPreview {
    if (!self.dragPreview) return;
    self.dragPreview = NO;
    [self stopPreviewLinkIfIdle];
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [self.overlay setNeedsDisplay]; // one full-quality redraw
}

// Touch-up: leave preview mode and do one full-quality redraw
// (full-resolution outline, exact slider value, specs persisted).
- (void)endSliderPreview {
    if (!self.sliderPreview) return;
    self.sliderPreview = NO;
    [self stopPreviewLinkIfIdle];
    [self saveSpecs];
    [[NSUserDefaults standardUserDefaults]
        setDouble:self.textStrokeWidth forKey:@"tm_text_stroke_width"];
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [self.overlay setNeedsDisplay];
}

// Coalesce the slider's valueChanged stream to at most one redraw
// per display frame, invalidating only the union of where the
// element was and where it is now.
- (void)schedulePreviewRedrawFromRect:(CGRect)oldRect toRect:(CGRect)newRect {
    CGRect dirty = CGRectIsNull(oldRect) ? newRect
                 : CGRectIsNull(newRect) ? oldRect
                 : CGRectUnion(oldRect, newRect);
    self.previewDirtyRect = CGRectIsNull(self.previewDirtyRect)
        ? dirty : CGRectUnion(self.previewDirtyRect, dirty);
    self.previewRedrawPending = YES;
}

- (void)previewLinkTick {
    if (!self.previewRedrawPending) return;
    self.previewRedrawPending = NO;
    CGRect dirty = self.previewDirtyRect;
    self.previewDirtyRect = CGRectNull;
    if (CGRectIsNull(dirty) || CGRectIsEmpty(dirty)) {
        [self.overlay setNeedsDisplay];
    } else {
        [self.overlay setNeedsDisplayInRect:dirty];
    }
}

- (CGRect)selectedElementBounds {
    if (self.selectedIndex < 0 ||
        self.selectedIndex >= (NSInteger)self.elements.count)
        return CGRectNull;
    return [self boundsOfElement:self.elements[self.selectedIndex]];
}

// v5.47: live outline width. The undo snapshot was already pushed
// when the edit panel opened, so dragging stays one undo step.
// v5.51: during the drag, preview path (throttled, dirty rect,
// display-resolution outline); defaults written once on touch-up.
- (void)strokeWidthSliderChanged {
    self.textStrokeWidth = self.strokeWidthSlider.value;
    if (!self.sliderPreview) {
        [[NSUserDefaults standardUserDefaults]
            setDouble:self.textStrokeWidth forKey:@"tm_text_stroke_width"];
    }
    if (self.selectedIndex >= 0 &&
        self.selectedIndex < (NSInteger)self.elements.count) {
        NSMutableDictionary *el = self.elements[self.selectedIndex];
        if ([el[@"type"] integerValue] == TMToolText) {
            CGRect oldRect = [self boundsOfElement:el];
            el[@"strokeWidth"] = @(self.textStrokeWidth);
            if (self.sliderPreview) {
                [self schedulePreviewRedrawFromRect:oldRect
                                             toRect:[self boundsOfElement:el]];
            } else {
                self.cacheDirty = YES;
                self.lastDragBounds = CGRectNull;
                [self.overlay setNeedsDisplay];
            }
        }
    }
}

- (void)strokeNoneTapped {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    self.textStrokeRGBA = nil;
    [self applyTextStroke];
}

- (void)strokeColorTapped:(UIButton *)sender {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    NSArray<UIColor *> *presets = TMHighlightColors();
    self.textStrokeRGBA = TMColorToRGBA(presets[sender.tag]);
    [self applyTextStroke];
}


// v5.39: live in-panel content editing. The undo snapshot was
// already pushed when the edit panel opened, so content + style
// changes together stay one undo step. Empty text is not applied
// (the element keeps its last non-empty string).
- (void)editContentFieldChanged {
    if (self.selectedIndex < 0 ||
        self.selectedIndex >= (NSInteger)self.elements.count) return;
    NSMutableDictionary *el = self.elements[self.selectedIndex];
    if ([el[@"type"] integerValue] != TMToolText) return;
    NSString *text = self.editContentField.text ?: @"";
    el[@"string"] = text;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [self.overlay setNeedsDisplay];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)tmKeyboardFrameChanged:(NSNotification *)note {
    CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect inView = [self.view convertRect:end fromView:nil];
    CGFloat overlap = MAX(0, self.view.bounds.size.height - inView.origin.y);
    self.keyboardHeight = overlap;
    NSTimeInterval duration =
        [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (duration <= 0) duration = 0.25;
    [self.view setNeedsLayout];
    [UIView animateWithDuration:duration animations:^{
        [self.view layoutIfNeeded];
    }];
}

- (void)confirmOptions {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    [self.editContentField resignFirstResponder];
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    [self hideOptionsPanel];
    [self.overlay setNeedsDisplay];
    [self syncDeleteVisibility];
}

// v5.37: double-tap a mark -> edit panel (was long-press). Text and
// number keep their own double-tap actions in canvasDoubleTapped:.
- (void)openEditPanelAtPoint:(CGPoint)point {
    if (!self.image) return;
    self.movingIndex = -1;
    self.previewElement = nil;
    self.dragMode = 0;
    NSInteger idx = [self elementIndexAtPoint:point ofTypes:nil];
    if (idx >= 0) {
        [self pushUndo];
        self.optionsUndoSnapshot = self.touchUndoSnapshot;
        self.selectedIndex = idx;
        self.editingMarkStyle = nil;
        NSDictionary *el = self.elements[idx];
        self.tool = (TMTool)[el[@"type"] integerValue];
        [self tmPersistLastTool]; // v5.61: now the active tool
        if (el[@"rgba"]) self.currentColor = TMColorFromRGBA(el[@"rgba"]);
        if ([el[@"type"] integerValue] == TMToolText) {
            if ([el[@"bgRGBA"] isKindOfClass:[NSArray class]]) {
                self.textBGRGBA = el[@"bgRGBA"];
            } else if (el[@"bg"] && [el[@"bg"] integerValue] != 0) {
                self.textBGRGBA = TMColorToRGBA([el[@"bg"] integerValue] == 1
                    ? [UIColor whiteColor] : [UIColor blackColor]);
            } else {
                self.textBGRGBA = nil;
            }
            [self syncBGDots];
            self.textStrokeRGBA =
                [el[@"strokeRGBA"] isKindOfClass:[NSArray class]]
                    ? el[@"strokeRGBA"] : nil;
            if (self.textStrokeRGBA) {
                // Old elements carry no width: they were drawn at 16.
                self.textStrokeWidth = el[@"strokeWidth"]
                    ? MAX(0, MIN(40, [el[@"strokeWidth"] doubleValue])) : 22;
            }
            [self syncStrokeDots];
            self.editContentField.text = el[@"string"];
        }
        if (el[@"level"]) {
            self.sizeIndex = [el[@"level"] integerValue];
            self.sizeControl.selectedSegmentIndex = self.sizeIndex;
        }
        if ([el[@"type"] integerValue] == TMToolSpotlight) {
            if (el[@"dimAlpha"]) {
                self.spotlightAlpha = [el[@"dimAlpha"] doubleValue];
            } else {
                CGFloat alphas[] = {0.38, 0.55, 0.72};
                self.spotlightAlpha = alphas[MAX(0, MIN(2, [el[@"level"] integerValue]))];
            }
            self.alphaSlider.value = self.spotlightAlpha;
        }
        [self syncSliderToSelected];
        [self syncColorDots];
        [self refreshToolUI];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium]
            impactOccurred];
        [self showOptionsPanel];
        [self syncDeleteVisibility];
        return;
    }
    // Highlight mark under finger?
    for (NSUInteger i = 0; i < self.chars.count; i++) {
        NSDictionary *mark = self.marks[@(i)];
        if (!mark) continue;
        CGRect r = [self.chars[i][@"rect"] CGRectValue];
        if (!CGRectContainsPoint(CGRectInset(r, -r.size.height * 0.2, -r.size.height * 0.2), point)) continue;
        [self pushUndo];
        self.optionsUndoSnapshot = self.touchUndoSnapshot;
        self.selectedIndex = -1;
        self.editingMarkStyle = mark;
        self.tool = TMToolHighlight;
        [self tmPersistLastTool]; // v5.61: now the active tool
        self.currentColor = TMColorFromRGBA(mark[@"rgba"]);
        self.highlightAlpha = [mark[@"alpha"] doubleValue];
        self.alphaSlider.value = self.highlightAlpha;
        [self syncColorDots];
        [self refreshToolUI];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium]
            impactOccurred];
        [self showOptionsPanel];
        [self syncDeleteVisibility];
        return;
    }
}

- (void)applyToEditingMarks:(NSDictionary *)newStyle {
    if (!self.editingMarkStyle) return;
    for (NSNumber *key in [self.marks allKeys]) {
        if ([self.marks[key] isEqual:self.editingMarkStyle]) self.marks[key] = newStyle;
    }
    self.editingMarkStyle = newStyle;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [self.overlay setNeedsDisplay];
}

- (void)canvasDoubleTapped:(UITapGestureRecognizer *)recognizer {
    if (!self.image) return;
    // v5.46: the recognizer fires before overlayTouchesEnded: for the
    // second tap, and openEditPanelAtPoint: resets movingIndex to -1,
    // so the trailing touch-end fell into the text tool's add branch
    // and stacked the 添加文字 alert over the edit panel. Suppress it.
    self.suppressTouchEnd = YES;
    CGPoint point = [recognizer locationInView:self.overlay];
    // v5.38: double-tap text opens the text options panel (font
    // color / bg color / size slider, live on the element) with an
    // in-panel 编辑内容 entry; handled by openEditPanelAtPoint:.
    // v5.59: every mark type (numbers included) double-taps into
    // the same edit panel. Deleting is the delete circle / panel
    // flow only -- double-tap never deletes.
    [self openEditPanelAtPoint:point];
}

- (void)toggleStylePopover {
    if (!self.stylePopoverOpen) [self closeColorPopoverIfOpen];
    self.stylePopoverOpen = !self.stylePopoverOpen;
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    if (self.stylePopoverOpen) {
        self.stylePopover.hidden = NO;
        self.stylePopover.transform = CGAffineTransformMakeScale(0.85, 0.85);
        [UIView animateWithDuration:0.3 delay:0
             usingSpringWithDamping:0.75 initialSpringVelocity:0.5
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.stylePopover.alpha = 1;
            self.stylePopover.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.18 animations:^{
            self.stylePopover.alpha = 0;
            self.stylePopover.transform = CGAffineTransformMakeScale(0.9, 0.9);
        } completion:^(BOOL finished) {
            self.stylePopover.hidden = YES;
            self.stylePopover.transform = CGAffineTransformIdentity;
        }];
    }
}

- (void)closeStylePopoverIfOpen {
    if (self.stylePopoverOpen) [self toggleStylePopover];
}

- (void)toggleColorPopover {
    if (!self.colorPopoverOpen) [self closeStylePopoverIfOpen];
    self.colorPopoverOpen = !self.colorPopoverOpen;
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    if (self.colorPopoverOpen) {
        self.colorPopover.hidden = NO;
        self.colorPopover.transform = CGAffineTransformMakeScale(0.85, 0.85);
        [UIView animateWithDuration:0.3 delay:0
             usingSpringWithDamping:0.75 initialSpringVelocity:0.5
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.colorPopover.alpha = 1;
            self.colorPopover.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.18 animations:^{
            self.colorPopover.alpha = 0;
            self.colorPopover.transform = CGAffineTransformMakeScale(0.9, 0.9);
        } completion:^(BOOL finished) {
            self.colorPopover.hidden = YES;
            self.colorPopover.transform = CGAffineTransformIdentity;
        }];
    }
}

- (void)syncColorButton {
    self.colorButtonDot.backgroundColor = self.currentColor;
}

- (void)closeColorPopoverIfOpen {
    if (self.colorPopoverOpen) [self toggleColorPopover];
}

- (void)togglePalette {
    self.paletteOpen = !self.paletteOpen;
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    if (self.paletteOpen) {
        self.paletteView.hidden = NO;
        self.paletteView.transform = CGAffineTransformMakeScale(0.8, 0.8);
        [UIView animateWithDuration:0.38 delay:0
             usingSpringWithDamping:0.72 initialSpringVelocity:0.6
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.paletteView.alpha = 1;
            self.paletteView.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.22 animations:^{
            self.paletteView.alpha = 0;
            self.paletteView.transform = CGAffineTransformMakeScale(0.85, 0.85);
        } completion:^(BOOL finished) {
            self.paletteView.hidden = YES;
            self.paletteView.transform = CGAffineTransformIdentity;
        }];
    }
}

- (void)buildEmptyView {
    self.emptyView = [[UIView alloc] init];
    self.emptyView.backgroundColor = [UIColor whiteColor];
    [self.view addSubview:self.emptyView];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"荧光标记";
    title.textColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    title.font = [UIFont systemFontOfSize:34 weight:UIFontWeightBold];
    title.textAlignment = NSTextAlignmentCenter;
    title.tag = 401;
    [self.emptyView addSubview:title];

    UILabel *sub = [[UILabel alloc] init];
    sub.text = @"选一张图片，划字高亮、框选、箭头、打码";
    sub.textColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    sub.font = [UIFont systemFontOfSize:15];
    sub.textAlignment = NSTextAlignmentCenter;
    sub.tag = 402;
    [self.emptyView addSubview:sub];

    NSArray<NSString *> *titles = @[@"从相册选择", @"粘贴剪贴板图片", @"拍照"];
    NSArray<NSString *> *actions = @[@"pickFromLibrary", @"pasteFromClipboard", @"takePhoto"];
    for (NSUInteger i = 0; i < titles.count; i++) {
        // v5.58: native UIButtonConfiguration (filled / tinted,
        // capsule) instead of hand-drawn glass containers.
        UIButtonConfiguration *config = (i == 0)
            ? [UIButtonConfiguration filledButtonConfiguration]
            : [UIButtonConfiguration tintedButtonConfiguration];
        config.title = titles[i];
        config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        config.titleTextAttributesTransformer =
            ^NSDictionary *(NSDictionary *attrs) {
                NSMutableDictionary *m = [attrs mutableCopy];
                m[NSFontAttributeName] =
                    [UIFont systemFontOfSize:17
                                      weight:UIFontWeightSemibold];
                return m;
            };
        if (i == 0) {
            config.baseBackgroundColor =
                [UIColor colorWithWhite:0.08 alpha:1.0];
            config.baseForegroundColor = [UIColor whiteColor];
        } else {
            config.baseForegroundColor =
                [UIColor colorWithWhite:0.08 alpha:1.0];
        }
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.configuration = config;
        button.tag = 420 + (NSInteger)i;
        [button addTarget:self
                   action:NSSelectorFromString(actions[i])
         forControlEvents:UIControlEventTouchUpInside];
        [self.emptyView addSubview:button];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.inLayout = YES;
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    self.scrollView.frame = b;

    CGFloat topY = safe.top + 6;
    self.topBar.frame = CGRectMake(14, topY, b.size.width - 28, 52);
    UIView *bar = self.topBar.contentView;
    CGFloat barW = b.size.width - 28;
    [bar viewWithTag:201].frame = CGRectMake(8, 4, 52, 44);
    [bar viewWithTag:203].frame = CGRectMake(barW - 60, 4, 52, 44);
    [bar viewWithTag:202].frame = CGRectMake(barW - 120, 4, 54, 44);
    [bar viewWithTag:206].frame = CGRectMake(barW - 180, 4, 52, 44);

    CGFloat bottomH = 166;
    self.bottomBar.frame = CGRectMake(14, b.size.height - safe.bottom - bottomH - 8,
                                      b.size.width - 28, bottomH);
    UIView *bb = self.bottomBar.contentView;
    CGFloat bw = bb.bounds.size.width;
    // v5.28: tool buttons were reparented to self.view long ago; the legacy
    // bottomBar layout must NOT write their frames (y=8 in bar coordinates
    // became y=8 on screen). During a long-press drag the floating layout
    // below skipped the dragged button, so it stayed at the top and then
    // animated back down on release -- the "falls from above" bug.
    self.divider1.frame = CGRectMake(16, 70, bw - 32, 0.5);
    self.divider2.frame = CGRectMake(16, 118, bw - 32, 0.5);
    self.bottomHighlight.frame = CGRectMake(24, 0.5, bw - 48, 14);
    self.topHighlight.frame = CGRectMake(24, 0.5, self.topBar.bounds.size.width - 48, 12);
    // v5.59: migrated controls (sliders/dots) are laid out only by
    // layoutOptionsContentsWithWidth:; legacy bottomBar coordinates
    // must not overwrite their frames every layout pass.
    CGFloat btnW = (bw - 44) / 2;
    [bb viewWithTag:204].frame = CGRectMake(16, 122, btnW, 38);
    [bb viewWithTag:205].frame = CGRectMake(28 + btnW, 122, btnW, 38);

    // v5.62: bounds-only insets; layout (keyboard/panel/tool
    // switches) must never reset image position or zoom.
    [self tmUpdateFreePlacementInsets];

    [self syncUndoVisibility]; // catches direct undoStack removals
    [self syncDeleteVisibility];
    CGFloat safeBottom = safe.bottom;
    self.expandPill.frame = CGRectMake(b.size.width - 72, b.size.height - safeBottom - 64, 56, 48);
    [self.expandPill.contentView viewWithTag:501].frame = self.expandPill.bounds;

    // Floating UI layout
    for (UIVisualEffectView *glass in @[self.undoGlass, self.deleteGlass]) {
        UIView *sheen = [glass.contentView viewWithTag:999];
        sheen.frame = CGRectMake(0, 0, glass.bounds.size.width,
                                 glass.bounds.size.height * 0.55);
        sheen.layer.sublayers.firstObject.frame = sheen.bounds;
    }
    // v5.58: native top toolbar (system Liquid Glass items).
    // v5.64: shifted down 7pt (user red-line measurement on the
    // share-extension sheet: button bottom was ~7pt above the
    // line) so the glass circle/pill bottom sits on the line.
    // Relative to safe area, same shift in app and extension.
    self.topToolbar.frame = CGRectMake(8, safe.top + 9,
                                       MAX(0, b.size.width - 16), 52);

    // v5.53: system tab bar at the bottom; guard against
    // unreasonable bounds (early layout / extension form).
    CGRect capsule = [self tmCapsuleFrame];
    CGFloat rowY = capsule.origin.y;
    BOOL toolRowSane = b.size.height >= 300 && b.size.width >= 200 && rowY > 100;
    if (toolRowSane) {
        self.toolTabBar.frame = capsule;
    }
    if (self.cropActive) [self layoutCropUI];
    // Options popover content height (v5.58 system popover).
    BOOL hasColor = !(self.tool == TMToolBlur || self.tool == TMToolSpotlight);
    BOOL isText = (self.tool == TMToolText);
    BOOL editingText = isText && self.selectedIndex >= 0 &&
        self.selectedIndex < (NSInteger)self.elements.count &&
        [self.elements[self.selectedIndex][@"type"] integerValue] == TMToolText;
    CGFloat panelW = MIN(MAX(0, b.size.width - 16), 460);
    CGFloat panelH = hasColor ? (isText ? (editingText ? 292 : 240) : 112) : 60;
    self.optionsPanelHeight = panelH;
    CGFloat panelY = rowY - panelH - 12;
    // Undo/delete glass container above the tab bar's right end;
    // while options are open it lifts above the popover.
    CGFloat actionY = self.optionsOpen ? panelY - 8 - 48 : rowY - 56;
    [self layoutActionGlassAtY:actionY];
    if (self.optionsOpen) {
        if (self.optionsVC &&
            !CGSizeEqualToSize(self.optionsVC.preferredContentSize,
                               CGSizeMake(panelW, panelH))) {
            self.optionsVC.preferredContentSize =
                CGSizeMake(panelW, panelH);
        }
        if (self.optionsVC) {
            self.optionsVC.popoverPresentationController.sourceRect =
                [self tmTabSlotRect:[self tmSelectedSlot]];
            // Content follows the popover's actual width only.
            [self.optionsVC.view setNeedsLayout];
        } else {
            [self layoutOptionsContentsWithWidth:panelW];
        }
    }

    BOOL sizeChanged = !CGSizeEqualToSize(b.size, self.lastLayoutSize);
    self.lastLayoutSize = b.size;
    BOOL atFitZoom = self.fitZoomScale > 0 &&
        fabs(self.scrollView.zoomScale - self.fitZoomScale) < 0.001;
    if (self.image && b.size.width > 0 &&
        (self.needsFit || (sizeChanged && atFitZoom))) {
        self.needsFit = NO;
        CGSize pixelSize = self.contentView.bounds.size;
        if (pixelSize.width <= 0 || pixelSize.height <= 0) return;
        CGFloat fit = MIN(b.size.width / pixelSize.width,
                          [self visibleHeight] / pixelSize.height);
        // v5.58: after a crop (or undoing one) a small selection
        // must fill the available area like it did in the crop
        // frame; plain image loads keep the no-upscale rule.
        if (!self.fitAllowUpscale) fit = MIN(fit, 1.0);
        self.fitZoomScale = fit;
        // v5.62: minimum zoom well below fit so the image can
        // shrink smaller than the viewport and be parked anywhere.
        self.scrollView.minimumZoomScale = fit * 0.2;
        self.scrollView.maximumZoomScale = MAX(fit * 6, 2.0);
        self.scrollView.zoomScale = fit;
        [self tmUpdateFreePlacementInsets];
        self.scrollView.contentOffset = [self tmFitContentOffset];
        [self updateOverlayScale];
    }

    for (UIVisualEffectView *glass in @[self.undoGlass, self.deleteGlass]) {
        UIView *sheen = [glass.contentView viewWithTag:999];
        sheen.frame = CGRectMake(0, 0, glass.bounds.size.width,
                                 glass.bounds.size.height * 0.55);
        sheen.layer.sublayers.firstObject.frame = sheen.bounds;
    }
    self.emptyView.frame = b;
    CGFloat cy = b.size.height * 0.30;
    [self.emptyView viewWithTag:401].frame = CGRectMake(0, cy, b.size.width, 44);
    [self.emptyView viewWithTag:402].frame = CGRectMake(0, cy + 52, b.size.width, 24);
    for (NSInteger i = 0; i < 3; i++) {
        [self.emptyView viewWithTag:420 + i].frame =
            CGRectMake(40, cy + 110 + i * 72, b.size.width - 80, 56);
    }
    self.inLayout = NO;
}

// v5.58: options popover contents layout (frames inside the
// popover, width = popover width). Same rows as the old panel.
- (void)layoutOptionsContentsWithWidth:(CGFloat)panelW {
    BOOL hasColor = !(self.tool == TMToolBlur || self.tool == TMToolSpotlight);
    BOOL isText = (self.tool == TMToolText);
    BOOL editingText = isText && self.selectedIndex >= 0 &&
        self.selectedIndex < (NSInteger)self.elements.count &&
        [self.elements[self.selectedIndex][@"type"] integerValue] == TMToolText;
    self.optionsPanel.frame = CGRectMake(0, 0, panelW,
                                         self.optionsPanelHeight);
    // Editing: input field first row so the keyboard (which lifts
    // the popover from below) can never cover it.
    CGFloat dy = editingText ? 48 : 0;
    self.editContentField.hidden = !editingText;
    self.editContentField.frame = CGRectMake(16, 8, panelW - 32, 40);
    CGFloat colorX = isText ? 54 : 16;
    // Narrow panels: shrink dot step so rows + confirm never overlap.
    CGFloat step = MIN(40.0, MAX(30.0, (panelW - 54 - 68) / 6.0));
    if (!isText) step = 40.0;
    self.fontColorLabel.hidden = !isText;
    self.fontColorLabel.frame = CGRectMake(16, 14 + dy, 34, 28);
    for (NSUInteger i = 0; i < self.colorButtons.count; i++) {
        self.colorButtons[i].hidden = !hasColor;
        self.colorButtons[i].frame = CGRectMake(colorX + i * step, 8 + dy, step, 40);
    }
    self.paletteButton.hidden = !hasColor;
    self.paletteButton.frame = CGRectMake(
        colorX + self.colorButtons.count * step, 8 + dy, step, 40);
    self.bgColorLabel.hidden = !isText;
    self.bgColorLabel.frame = CGRectMake(16, 62 + dy, 34, 28);
    self.bgNoneButton.hidden = !isText;
    self.bgNoneButton.frame = CGRectMake(54, 56 + dy, step, 40);
    for (NSUInteger i = 0; i < self.bgColorButtons.count; i++) {
        self.bgColorButtons[i].hidden = !isText;
        self.bgColorButtons[i].frame =
            CGRectMake(54 + (i + 1) * step, 56 + dy, step, 40);
    }
    self.bgPaletteButton.hidden = !isText;
    self.bgPaletteButton.frame = CGRectMake(
        54 + (self.bgColorButtons.count + 1) * step, 56 + dy, step, 40);
    self.strokeColorLabel.hidden = !isText;
    self.strokeColorLabel.frame = CGRectMake(16, 110 + dy, 34, 28);
    self.strokeNoneButton.hidden = !isText;
    self.strokeNoneButton.frame = CGRectMake(54, 104 + dy, step, 40);
    for (NSUInteger i = 0; i < self.strokeColorButtons.count; i++) {
        self.strokeColorButtons[i].hidden = !isText;
        self.strokeColorButtons[i].frame =
            CGRectMake(54 + (i + 1) * step, 104 + dy, step, 40);
    }
    self.strokePaletteButton.hidden = !isText;
    self.strokePaletteButton.frame = CGRectMake(
        54 + (self.strokeColorButtons.count + 1) * step, 104 + dy, step, 40);
    self.strokeWidthLabel.hidden = !isText;
    self.strokeWidthLabel.frame = CGRectMake(16, 158 + dy, 34, 28);
    self.strokeWidthSlider.hidden = !isText;
    self.strokeWidthSlider.frame = CGRectMake(54, 152 + dy, panelW - 70, 34);
    self.confirmButton.frame = CGRectMake(panelW - 68, 6 + dy, 56, 40);
    self.sizeControl.hidden = !(self.tool == TMToolBlur);
    self.alphaSlider.hidden = !(self.tool == TMToolHighlight ||
                                self.tool == TMToolSpotlight);
    self.sizeSlider.hidden = !(self.tool == TMToolRect ||
                               self.tool == TMToolArrow ||
                               self.tool == TMToolText ||
                               self.tool == TMToolNumber);
    CGFloat styleY = (isText ? 196 : (hasColor ? 60 : 12)) + dy;
    self.sizeLabel.frame = CGRectMake(16, styleY, 34, 34);
    CGFloat controlW = hasColor ? panelW - 70 : panelW - 70 - 60;
    self.sizeSlider.frame = CGRectMake(54, styleY, controlW, 34);
    self.alphaSlider.frame = CGRectMake(54, styleY, controlW, 34);
    self.sizeControl.frame = CGRectMake(54, styleY, controlW, 34);
}

// v5.58: undo/delete glass container geometry. Undo keeps its
// right slot; delete slides in to its left and the container
// frame springs wider/narrower so the glass morphs natively.
// No alpha/scale animation on the glass layers themselves.
- (void)layoutActionGlassAtY:(CGFloat)actionY {
    CGFloat w = self.view.bounds.size.width;
    BOOL showUndo = self.undoShown;
    BOOL showDelete = self.deleteShown;
    CGFloat containerW = (showUndo && showDelete) ? 104 : 48;
    self.actionGlassContainer.frame =
        CGRectMake(w - 16 - containerW, actionY, containerW, 48);
    self.actionGlassContainer.hidden = !(showUndo || showDelete);
    self.undoGlass.frame = CGRectMake(containerW - 48, 0, 48, 48);
    self.undoPillButton.frame = self.undoGlass.bounds;
    self.deleteGlass.frame = CGRectMake(0, 0, 48, 48);
    self.deleteButton.frame = self.deleteGlass.bounds;
}

- (void)tmSpringActionGlass {
    if (self.inLayout) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf tmSpringActionGlass];
        });
        return;
    }
    if ([self tmReduceMotion]) {
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        return;
    }
    CGRect from = self.actionGlassContainer.frame;
    CGRect undoFrom = self.undoGlass.frame;
    CGRect deleteFrom = self.deleteGlass.frame;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    CGRect to = self.actionGlassContainer.frame;
    CGRect undoTo = self.undoGlass.frame;
    CGRect deleteTo = self.deleteGlass.frame;
    self.actionGlassContainer.frame = from;
    self.undoGlass.frame = undoFrom;
    self.deleteGlass.frame = deleteFrom;
    [UIView animateWithDuration:0.45 delay:0
         usingSpringWithDamping:0.8 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.actionGlassContainer.frame = to;
        self.undoGlass.frame = undoTo;
        self.deleteGlass.frame = deleteTo;
    } completion:nil];
}

// v5.62: free placement. The old centerContent set contentInset
// to exactly the centering margins, so the scrollable range was
// a single point whenever the image fit the viewport: pinch or
// two-finger drag always snapped back to center / an edge, and
// minimumZoomScale == fit meant the image could not shrink at
// all. Now the inset only encodes an anti-lost clamp: the image
// may be placed anywhere as long as at least 80pt of it overlaps
// the viewport on each axis (origin range is
// [-(content-80), bounds-80] per axis, from inset = bounds-80).
// The inset depends on bounds only -- never on zoom or content
// size -- so zooming/panning/layout never move the image; the
// scroll view's own elastic bounce is the only end-of-range feel.
- (void)tmUpdateFreePlacementInsets {
    CGSize boundsSize = self.scrollView.bounds.size;
    if (boundsSize.width <= 0 || boundsSize.height <= 0) return;
    CGFloat overlap = 80.0;
    CGFloat insetX = MAX(0, boundsSize.width - overlap);
    CGFloat insetY = MAX(0, boundsSize.height - overlap);
    UIEdgeInsets insets = UIEdgeInsetsMake(insetY, insetX, insetY, insetX);
    if (!UIEdgeInsetsEqualToEdgeInsets(self.scrollView.contentInset, insets)) {
        self.scrollView.contentInset = insets;
    }
}

// Content offset that centers the image in the visible area at
// the fit zoom. Used only by explicit fit moments (new image,
// crop done, undo restore, rotation at fit, fitToScreen).
- (CGPoint)tmFitContentOffset {
    CGSize pixelSize = self.contentView.bounds.size;
    CGFloat fit = self.fitZoomScale > 0 ? self.fitZoomScale
                                        : self.scrollView.zoomScale;
    CGSize displayed = CGSizeMake(pixelSize.width * fit,
                                  pixelSize.height * fit);
    CGSize boundsSize = self.scrollView.bounds.size;
    CGFloat topVisible = self.view.safeAreaInsets.top + 65;
    CGFloat originX = (boundsSize.width - displayed.width) / 2;
    CGFloat originY = topVisible +
        ([self visibleHeight] - displayed.height) / 2;
    return CGPointMake(-originX, -originY);
}

- (CGFloat)visibleHeight {
    CGFloat topVisible = self.view.safeAreaInsets.top + 65; // below native toolbar (v5.64: +7 shift)
    CGFloat bottomVisible = self.view.bounds.size.height - self.view.safeAreaInsets.bottom - 96;
    if (bottomVisible < 100) bottomVisible = self.view.bounds.size.height - 84;
    return MAX(100.0, bottomVisible - topVisible);
}

#pragma mark - Long-press edit (v5.59 unified with double-tap)

// Long-press on any mark (element or highlight) opens the same
// options/edit panel as double-tap -- identical for every tool,
// numbers included. Blank canvas: nothing happens and the touch
// keeps drawing (highlight stroke is not rolled back).
- (void)canvasLongPressed:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    if (!self.image || self.cropActive || self.optionsOpen) return;
    CGPoint point = [recognizer locationInView:self.overlay];
    NSInteger idx = [self elementIndexAtPoint:point ofTypes:nil];
    BOOL onHighlight = NO;
    if (idx < 0) {
        for (NSUInteger i = 0; i < self.chars.count; i++) {
            if (!self.marks[@(i)]) continue;
            CGRect r = [self.chars[i][@"rect"] CGRectValue];
            if (CGRectContainsPoint(
                    CGRectInset(r, -r.size.height * 0.2,
                                -r.size.height * 0.2), point)) {
                onHighlight = YES;
                break;
            }
        }
    }
    if (idx < 0 && !onHighlight) return;
    self.suppressTouchEnd = YES;
    [self tmRollbackTouchBegin];
    [self openEditPanelAtPoint:point];
}

#pragma mark - Tool UI state

- (void)toolTapped:(UIButton *)sender {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    [self.editContentField resignFirstResponder];
    self.tool = (TMTool)(sender.tag - 300);
    [self tmPersistLastTool]; // v5.61: remember last-used tool
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    // Display-only clamp; toolScales keeps the real (possibly >2.6) scale.
    self.sizeSlider.value = MIN(self.sizeSlider.maximumValue, [self currentScale]);
    self.highlightAlpha = MAX(0.12, MIN(0.9, self.highlightAlpha ?: 0.45));
    self.spotlightAlpha = MAX(0.12, MIN(0.9, self.spotlightAlpha ?: 0.55));
    self.alphaSlider.value = (self.tool == TMToolSpotlight) ? self.spotlightAlpha : self.highlightAlpha;
    NSArray<NSNumber *> *rgba = self.toolColors[@(self.tool)];
    self.currentColor = rgba ? TMColorFromRGBA(rgba)
                             : [self defaultColorForTool:self.tool];
    [self syncColorDots];
    [self.overlay setNeedsDisplay];
    [self syncDeleteVisibility];
    [self refreshToolUI];
    if (self.optionsOpen) {
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    }
    if (self.paletteOpen) [self togglePalette];
    if (self.tool == TMToolBlur) [self prepareBlurImages];
}

- (void)refreshToolUI {
    // Keep the system tab bar selection in sync with every
    // programmatic tool switch (long-press mark, panel, etc.).
    for (UITabBarItem *item in self.toolTabItems) {
        if (item.tag == self.tool &&
            self.toolTabBar.selectedItem != item) {
            self.toolTabBar.selectedItem = item;
        }
    }
    BOOL isHighlight = (self.tool == TMToolHighlight);
    BOOL needsSize = (self.tool == TMToolBlur);
    BOOL needsScale = (self.tool == TMToolRect || self.tool == TMToolArrow ||
                       self.tool == TMToolText || self.tool == TMToolNumber);
    BOOL needsColor = (self.tool != TMToolBlur && self.tool != TMToolSpotlight);
    self.modeControl.hidden = YES;
    self.alphaSlider.hidden = !(isHighlight || self.tool == TMToolSpotlight);
    self.alphaLabel.hidden = YES;
    self.sizeControl.hidden = !needsSize;
    self.sizeSlider.hidden = !needsScale;
    self.sizeLabel.hidden = NO;
    self.sizeLabel.text = isHighlight ? @"透明"
        : (self.tool == TMToolBlur ? @"模糊"
        : (self.tool == TMToolSpotlight ? @"浓淡" : @"大小"));
    for (UIButton *dot in self.colorButtons) dot.hidden = !needsColor;
    self.paletteButton.hidden = !needsColor;

    if (self.tool == TMToolBlur) {
        [self.sizeControl setTitle:@"轻" forSegmentAtIndex:0];
        [self.sizeControl setTitle:@"中" forSegmentAtIndex:1];
        [self.sizeControl setTitle:@"重" forSegmentAtIndex:2];
    } else if (self.tool == TMToolSpotlight) {
        [self.sizeControl setTitle:@"淡" forSegmentAtIndex:0];
        [self.sizeControl setTitle:@"中" forSegmentAtIndex:1];
        [self.sizeControl setTitle:@"浓" forSegmentAtIndex:2];
    }

    if (self.tool < (NSInteger)self.toolImages.count) {
        [self.mainButton setImage:self.toolImages[self.tool] forState:UIControlStateNormal];
    }
    NSString *hint = nil;
    switch (self.tool) {
        case TMToolBlur: hint = @"拖动框选要模糊的区域"; break;
        case TMToolSpotlight: hint = @"拖动框选要突出显示的区域"; break;
        default: break;
    }
    self.hintLabel.text = hint;
    self.hintLabel.hidden = (hint == nil) || needsColor;
    self.hintLabel.hidden = YES;
}

- (void)modeChanged {
    self.mode = self.modeControl.selectedSegmentIndex;
    [self saveSpecs];
}

- (CGFloat)currentScale {
    NSNumber *scale = self.toolScales[@(self.tool)];
    return scale ? scale.doubleValue : 1.0;
}

- (void)sizeSliderChanged {
    self.toolScales[@(self.tool)] = @(self.sizeSlider.value);
    // v5.51: specs persisted once on touch-up, not per tick.
    if (!self.sliderPreview) [self saveSpecs];
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
        NSMutableDictionary *el = self.elements[self.selectedIndex];
        if ([el[@"type"] integerValue] == self.tool) {
            CGRect oldRect = [self boundsOfElement:el];
            el[@"scale"] = @([self currentScale]);
            if (self.tool == TMToolNumber) {
                // Growing a label parked at an edge must not push part of
                // the circle off-image (clipped on save, hard to grab).
                el[@"center"] = [NSValue valueWithCGPoint:
                    [self clampedNumberCenter:[el[@"center"] CGPointValue]
                                        scale:[self currentScale]]];
            }
            if (self.sliderPreview) {
                [self schedulePreviewRedrawFromRect:oldRect
                                             toRect:[self boundsOfElement:el]];
            } else {
                self.cacheDirty = YES;
                self.lastDragBounds = CGRectNull;
                [self.overlay setNeedsDisplay];
            }
        }
    }
}

- (void)alphaSliderChanged {
    if (self.tool == TMToolSpotlight) {
        self.spotlightAlpha = self.alphaSlider.value;
        [self saveSpecs];
        if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
            NSMutableDictionary *el = self.elements[self.selectedIndex];
            if ([el[@"type"] integerValue] == TMToolSpotlight) {
                el[@"dimAlpha"] = @(self.spotlightAlpha);
                self.cacheDirty = YES;
                self.lastDragBounds = CGRectNull;
                [self.overlay setNeedsDisplay];
            }
        }
        return;
    }
    self.highlightAlpha = self.alphaSlider.value;
    [self saveSpecs];
    if (self.editingMarkStyle && self.tool == TMToolHighlight) {
        NSMutableDictionary *style = [self.editingMarkStyle mutableCopy];
        style[@"alpha"] = @(self.highlightAlpha);
        [self applyToEditingMarks:style];
    }
}
- (void)sizeChanged {
    self.sizeIndex = self.sizeControl.selectedSegmentIndex;
    // v5.61: blur level persists (only written here, on explicit
    // segment change -- opening an existing blur mark's panel
    // must not overwrite the remembered default).
    [[NSUserDefaults standardUserDefaults]
        setInteger:self.sizeIndex forKey:@"tm_blur_level"];
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
        NSMutableDictionary *el = self.elements[self.selectedIndex];
        if ([el[@"type"] integerValue] == TMToolText) {
            if ([el[@"bgRGBA"] isKindOfClass:[NSArray class]]) {
                self.textBGRGBA = el[@"bgRGBA"];
            } else if (el[@"bg"] && [el[@"bg"] integerValue] != 0) {
                self.textBGRGBA = TMColorToRGBA([el[@"bg"] integerValue] == 1
                    ? [UIColor whiteColor] : [UIColor blackColor]);
            } else {
                self.textBGRGBA = nil;
            }
            [self syncBGDots];
        }
        if (el[@"level"]) {
            el[@"level"] = @(self.sizeIndex);
            self.cacheDirty = YES;
            self.lastDragBounds = CGRectNull;
            [self.overlay setNeedsDisplay];
        }
    }
}

- (void)colorTapped:(UIButton *)sender {
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    self.currentColor = TMHighlightColors()[sender.tag];
    self.toolColors[@(self.tool)] = TMColorToRGBA(self.currentColor);
    [self saveSpecs];
    [self syncColorDots];
    if (self.tool == TMToolHighlight && self.mode != 0) {
        self.modeControl.selectedSegmentIndex = self.mode;
        [self modeChanged];
    }
    [self applyColorToSelected];
    if (self.editingMarkStyle && self.tool == TMToolHighlight) {
        NSMutableDictionary *style = [self.editingMarkStyle mutableCopy];
        style[@"rgba"] = TMColorToRGBA(self.currentColor);
        [self applyToEditingMarks:style];
    }
    [self syncColorButton];
}

- (void)applyColorToSelected {
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
        NSMutableDictionary *el = self.elements[self.selectedIndex];
        if ([el[@"type"] integerValue] == self.tool && el[@"rgba"]) {
            el[@"rgba"] = TMColorToRGBA(self.currentColor);
            self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
            [self.overlay setNeedsDisplay];
        }
    }
}

- (void)tmPersistSpecsSoon {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
        selector:@selector(saveSpecs) object:nil];
    [self performSelector:@selector(saveSpecs) withObject:nil
               afterDelay:0.35];
}

// v5.58: UIColorWell value changes (system picker popover).
- (void)paletteWellChanged:(UIColorWell *)well {
    if (!well.selectedColor) return;
    self.currentColor = well.selectedColor;
    self.toolColors[@(self.tool)] = TMColorToRGBA(self.currentColor);
    [self tmPersistSpecsSoon];
    [self syncColorDots];
    [self applyColorToSelected];
    if (self.editingMarkStyle && self.tool == TMToolHighlight) {
        NSMutableDictionary *style = [self.editingMarkStyle mutableCopy];
        style[@"rgba"] = TMColorToRGBA(self.currentColor);
        [self applyToEditingMarks:style];
    }
    [self syncColorButton];
}

- (void)bgWellChanged:(UIColorWell *)well {
    if (!well.selectedColor) return;
    self.textBGRGBA = TMColorToRGBA(well.selectedColor);
    [self applyTextBG];
}

- (void)strokeWellChanged:(UIColorWell *)well {
    if (!well.selectedColor) return;
    self.textStrokeRGBA = TMColorToRGBA(well.selectedColor);
    [self applyTextStroke];
}

#pragma mark - Image picking

- (void)pickFromLibrary {
    if (self.extensionMode) {
        if (self.onClose) self.onClose();
        return;
    }
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.filter = [PHPickerFilter imagesFilter];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    [results.firstObject.itemProvider loadObjectOfClass:[UIImage class]
        completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
            if (![object isKindOfClass:[UIImage class]]) return;
            dispatch_async(dispatch_get_main_queue(), ^{ [self loadImage:(UIImage *)object]; });
        }];
}

- (void)pasteFromClipboard {
    UIImage *img = [UIPasteboard generalPasteboard].image;
    if (img) {
        [self loadImage:img];
    } else {
        [self tmShowStatus:@"剪贴板里没有图片"];
    }
}

- (void)takePhoto {
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) return;
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypeCamera;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController *)picker
didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    [picker dismissViewControllerAnimated:YES completion:nil];
    UIImage *img = info[UIImagePickerControllerOriginalImage];
    if (img) [self loadImage:img];
}

// v5.60 ROOT CAUSE of "highlight/blur dead after crop": contentView
// is the scroll view's zooming view, so while zoomed it carries a
// scale transform (fit zoom ~0.25 for a screenshot). Setting its
// frame under a non-identity transform is undefined -- UIKit
// derives bounds as frame.size / transformScale, so after cropDone
// set frame=(660x1434) at zoom 0.247, bounds silently became
// ~2672x5806. The layout fit then used the inflated bounds and
// picked a proportionally smaller zoom, so the image still LOOKED
// right, but the touch coordinate space (overlay bounds) was 4.05x
// the pixel space chars/elements/blur-cache live in. Highlight:
// applyStrokeAtPoint compared inflated touch points against
// 660-space char rects -> no candidates outside the top-left
// quarter. Blur: preview rect in inflated coords, cropped from
// the 660px blur CGImage -> nil -> nothing drawn. Vector tools
// (rect/arrow/text/number) are self-consistent in either space,
// which is why only highlight+blur appeared dead. Fix: always
// reset zoom to 1 (identity transform) before resizing content,
// and set bounds/center instead of frame. Callers set needsFit
// so layout re-applies the fit zoom afterwards.
- (void)tmSetContentPixelSize:(CGSize)pixelSize {
    if (pixelSize.width <= 0 || pixelSize.height <= 0) return;
    // Widen limits first: after an upscale fit minimumZoomScale
    // can exceed 1, which would clamp the reset below. Layout
    // fit re-sets min/max from the new pixel size.
    self.scrollView.minimumZoomScale = 0.01;
    self.scrollView.maximumZoomScale = MAX(self.scrollView.maximumZoomScale, 4.0);
    self.scrollView.zoomScale = 1.0;
    self.contentView.transform = CGAffineTransformIdentity;
    self.contentView.bounds = CGRectMake(0, 0, pixelSize.width,
                                         pixelSize.height);
    self.contentView.center = CGPointMake(pixelSize.width / 2,
                                          pixelSize.height / 2);
    self.imageView.frame = self.contentView.bounds;
    self.overlay.frame = self.contentView.bounds;
    self.scrollView.contentSize = pixelSize;
    self.scrollView.contentOffset = CGPointZero;
}

- (void)loadImage:(UIImage *)image {
    // Normalize orientation so pixel coords match display.
    UIGraphicsBeginImageContextWithOptions(image.size, YES, image.scale);
    [image drawInRect:CGRectMake(0, 0, image.size.width, image.size.height)];
    UIImage *normalized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    self.image = normalized ?: image;

    CGSize pixelSize = CGSizeMake(self.image.size.width * self.image.scale,
                                  self.image.size.height * self.image.scale);
    [self tmSetContentPixelSize:pixelSize]; // v5.60: no frame-under-zoom
    self.imageView.image = self.image;

    if (self.cropActive) [self exitCropMode];
    if (self.optionsOpen) [self hideOptionsPanel];
    self.imageGeneration++;
    self.ocrRunning = NO;
    [self.marks removeAllObjects];
    [self.elements removeAllObjects];
    [self.undoStack removeAllObjects];
    [self.blurCache removeAllObjects];
    [self.textOutlineCache removeAllObjects];
    [self.previewOutlineCache removeAllObjects];
    self.chars = @[];
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    self.movingIndex = -1;
    self.previewElement = nil;
    self.strokeMarksSnapshot = nil;
    self.strokeSnapshotActive = NO;
    self.touchUndoSnapshot = nil;
    self.touchBeginElements = nil;
    self.suppressTouchEnd = NO;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    self.sceneCache = nil;
    [self.overlay setNeedsDisplay];

    self.emptyView.hidden = YES;
    self.fitAllowUpscale = NO; // plain load: never upscale
    self.needsFit = YES;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self syncUndoVisibility]; // stack was cleared above
    [self syncDeleteVisibility];

    // v5.36: system tab bar needs no entrance stagger (and glass
    // alpha must not be animated).
    self.didStaggerTools = YES;

    [self runOCR];
    if (self.tool == TMToolBlur) [self prepareBlurImages];
}

- (void)fitToScreen {
    if (!self.image) return;
    CGFloat fit = self.fitZoomScale > 0 ? self.fitZoomScale
                                        : self.scrollView.zoomScale;
    [self tmUpdateFreePlacementInsets];
    [self.scrollView setZoomScale:fit animated:YES];
    [self.scrollView setContentOffset:[self tmFitContentOffset]
                             animated:YES];
}

#pragma mark - OCR

- (void)runOCR {
    if (self.ocrRunning) return;
    self.ocrRunning = YES;
    NSInteger generation = self.imageGeneration;
    UIImage *source = self.image;
    CGImageRef cgImage = self.image.CGImage;
    if (!cgImage) { self.ocrRunning = NO; return; }
    CGSize pixelSize = CGSizeMake(CGImageGetWidth(cgImage), CGImageGetHeight(cgImage));

    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc]
        initWithCompletionHandler:^(VNRequest *req, NSError *error) {
            NSMutableArray<NSDictionary *> *chars = [NSMutableArray array];
            NSInteger lineIndex = 0;
            for (VNRecognizedTextObservation *obs in req.results) {
                VNRecognizedText *top = [obs topCandidates:1].firstObject;
                if (!top) continue;
                NSString *string = top.string;
                for (NSUInteger i = 0; i < string.length; i++) {
                    NSRange range = NSMakeRange(i, 1);
                    NSString *ch = [string substringWithRange:range];
                    if ([ch isEqualToString:@" "] || [ch isEqualToString:@"\n"]) continue;
                    NSError *boxError = nil;
                    VNRectangleObservation *box = [top boundingBoxForRange:range error:&boxError];
                    if (!box) continue;
                    CGRect norm = box.boundingBox;
                    CGRect rect = CGRectMake(norm.origin.x * pixelSize.width,
                                             (1.0 - norm.origin.y - norm.size.height) * pixelSize.height,
                                             norm.size.width * pixelSize.width,
                                             norm.size.height * pixelSize.height);
                    if (rect.size.width < 2 || rect.size.height < 2) continue;
                    [chars addObject:@{@"rect": [NSValue valueWithCGRect:rect],
                                       @"line": @(lineIndex)}];
                }
                lineIndex++;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                self.ocrRunning = NO;
                if (generation != self.imageGeneration ||
                    source != self.image) return;
                self.chars = chars;
                // v5.63: OCR count never displayed (user request).
            });
        }];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.recognitionLanguages = @[@"zh-Hans", @"en-US"];
    request.usesLanguageCorrection = NO;
    request.minimumTextHeight = 0.006;

    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:cgImage options:@{}];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        [handler performRequests:@[request] error:&error];
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.ocrRunning = NO;
                // v5.63: OCR failure stays silent; highlight tool
                // retries with its own hint when actually used.
            });
        }
    });
}

#pragma mark - Blur preparation

- (void)prepareBlurImages {
    if (!self.image || self.blurCache.count == 3) return;
    UIImage *source = self.image;
    NSInteger generation = self.imageGeneration;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CIImage *ci = [CIImage imageWithCGImage:source.CGImage];
        CIContext *context = [CIContext contextWithOptions:nil];
        CGFloat minDim = MIN(ci.extent.size.width, ci.extent.size.height);
        NSArray<NSNumber *> *factors = @[@0.006, @0.014, @0.028];
        for (NSUInteger i = 0; i < factors.count; i++) {
            CGFloat radius = MAX(4.0, minDim * factors[i].doubleValue);
            CIFilter *filter = [CIFilter filterWithName:@"CIGaussianBlur"];
            [filter setValue:ci forKey:kCIInputImageKey];
            [filter setValue:@(radius) forKey:kCIInputRadiusKey];
            CIImage *output = [filter.outputImage imageByCroppingToRect:ci.extent];
            CGImageRef cg = [context createCGImage:output fromRect:ci.extent];
            if (cg) {
                UIImage *blurred = [UIImage imageWithCGImage:cg scale:source.scale
                                                 orientation:UIImageOrientationUp];
                CGImageRelease(cg);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self.imageGeneration ||
                        source != self.image) return;
                    self.blurCache[@(i)] = blurred;
                    self.cacheDirty = YES;
                    [self.overlay setNeedsDisplay];
                });
            }
        }
    });
}

#pragma mark - Undo

- (BOOL)tmHasBlurElements {
    for (NSDictionary *el in self.elements)
        if ([el[@"type"] integerValue] == TMToolBlur) return YES;
    return NO;
}

- (void)tmRemoveTouchUndo {
    if (self.touchUndoSnapshot) {
        [self.undoStack removeObject:self.touchUndoSnapshot];
        self.touchUndoSnapshot = nil;
        [self syncUndoVisibility];
    }
}

// Roll back everything the current touch-begin did (context menu /
// touch cancel): highlight stroke, element geometry drift,
// selection, and its undo snapshot. Stale snapshots from earlier
// touches are never applied (strokeSnapshotActive gate).
- (void)tmRollbackTouchBegin {
    if (self.strokeSnapshotActive && self.strokeMarksSnapshot) {
        self.marks = [self.strokeMarksSnapshot mutableCopy];
    }
    self.strokeSnapshotActive = NO;
    self.strokeMarksSnapshot = nil;
    self.strokeChanged = NO;
    if (self.touchBeginElements) {
        NSMutableArray *restored = [NSMutableArray array];
        for (NSDictionary *el in self.touchBeginElements)
            [restored addObject:[el mutableCopy]];
        self.elements = restored;
        self.touchBeginElements = nil;
    }
    self.selectedIndex = self.touchBeginSelectedIndex;
    self.editingMarkStyle = self.touchBeginEditingStyle;
    [self tmRemoveTouchUndo];
    self.previewElement = nil;
    self.movingIndex = -1;
    self.dragMode = 0;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [self endDragPreview];
    [self.overlay setNeedsDisplay];
    [self syncUndoVisibility];
    [self syncDeleteVisibility];
}

- (void)pushUndo {
    NSMutableArray *elementsCopy = [NSMutableArray array];
    for (NSDictionary *el in self.elements) [elementsCopy addObject:[el mutableCopy]];
    // v5.54: image + chars ride along (references, cheap) so undoing
    // a crop restores the pre-crop image and OCR geometry.
    NSMutableDictionary *snapshot = [@{
        @"marks": [self.marks copy],
        @"elements": elementsCopy,
        @"chars": self.chars ?: @[],
    } mutableCopy];
    if (self.image) snapshot[@"image"] = self.image;
    self.touchUndoSnapshot = snapshot;
    [self.undoStack addObject:snapshot];
    if (self.undoStack.count > 60) [self.undoStack removeObjectAtIndex:0];
    [self syncUndoVisibility];
}

- (void)undo {
    NSDictionary *snapshot = self.undoStack.lastObject;
    if (!snapshot) return;
    [self.undoStack removeLastObject];
    self.imageGeneration++;
    self.strokeMarksSnapshot = nil;
    self.strokeSnapshotActive = NO;
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    self.movingIndex = -1;
    self.previewElement = nil;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    self.marks = [snapshot[@"marks"] mutableCopy] ?: [NSMutableDictionary dictionary];
    self.elements = [snapshot[@"elements"] mutableCopy] ?: [NSMutableArray array];
    // Elements must stay mutable for later edits.
    for (NSUInteger i = 0; i < self.elements.count; i++) {
        if (![self.elements[i] isKindOfClass:[NSMutableDictionary class]]) {
            self.elements[i] = [self.elements[i] mutableCopy];
        }
    }
    UIImage *snapImage = snapshot[@"image"];
    if (snapImage && snapImage != self.image) {
        if (snapshot[@"chars"]) self.chars = snapshot[@"chars"];
        // Undoing a crop: restore image geometry and refit.
        self.image = snapImage;
        CGSize pixelSize = CGSizeMake(self.image.size.width * self.image.scale,
                                      self.image.size.height * self.image.scale);
        [self tmSetContentPixelSize:pixelSize]; // v5.60
        self.imageView.image = self.image;
        [self.blurCache removeAllObjects];
        [self.textOutlineCache removeAllObjects];
        [self.previewOutlineCache removeAllObjects];
        self.sceneCache = nil;
        self.cacheDirty = YES;
        self.selectedIndex = -1;
        self.editingMarkStyle = nil;
        self.fitAllowUpscale = YES; // refit fills like crop did
        self.needsFit = YES;
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        if ([self tmHasBlurElements] || self.tool == TMToolBlur)
            [self prepareBlurImages];
    }
    if (self.selectedIndex >= (NSInteger)self.elements.count) self.selectedIndex = -1;
    [self.overlay setNeedsDisplay];
    [self syncUndoVisibility];
    [self syncDeleteVisibility];
}

- (void)clearAll {
    if (self.marks.count == 0 && self.elements.count == 0) return;
    [self pushUndo];
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    [self.marks removeAllObjects];
    [self.elements removeAllObjects];
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    self.strokeMarksSnapshot = nil;
    self.strokeSnapshotActive = NO;
    [self.overlay setNeedsDisplay];
    [self syncDeleteVisibility];
}

#pragma mark - Touch handling

- (CGFloat)hitThreshold {
    CGFloat zoom = MAX(self.scrollView.zoomScale, 0.01);
    return 26.0 / zoom; // ~26 screen points in image pixels
}

- (CGRect)boundsOfElement:(NSDictionary *)el {
    TMTool type = (TMTool)[el[@"type"] integerValue];
    CGRect bounds;
    if (type == TMToolText) {
        bounds = [self textRectForElement:el];
    } else if (type == TMToolNumber) {
        CGPoint center = [el[@"center"] CGPointValue];
        CGFloat radius = [self minImageDim] * 0.026 * [self scaleOfElement:el];
        bounds = CGRectMake(center.x - radius, center.y - radius, radius * 2, radius * 2);
    } else if (type == TMToolArrow) {
        CGPoint from = [el[@"from"] CGPointValue];
        CGPoint to = [el[@"to"] CGPointValue];
        bounds = CGRectMake(MIN(from.x, to.x), MIN(from.y, to.y),
                            fabs(to.x - from.x), fabs(to.y - from.y));
    } else {
        bounds = [el[@"rect"] CGRectValue];
    }
    CGFloat pad = [self minImageDim] * 0.035;
    if (type == TMToolText && [el[@"strokeRGBA"] isKindOfClass:[NSArray class]]) {
        // v5.48: fused outline ring extends past the text rect.
        CGFloat w = el[@"strokeWidth"]
            ? MAX(0, MIN(40, [el[@"strokeWidth"] doubleValue])) : 22;
        pad += [self outlineRadiusForWidth:w
                                  fontSize:[self fontSizeForElement:el]]
             + [self fontSizeForElement:el] * 0.06;
    }
    return CGRectInset(bounds, -pad, -pad);
}

// Keep a number label's whole circle inside the image. With the
// six-position drag lift, dragging near the top edge would otherwise push
// the centre off-image: the saved circle gets clipped and the label can no
// longer be tapped to move or delete it.
- (CGPoint)clampedNumberCenter:(CGPoint)center scale:(CGFloat)scale {
    CGFloat radius = [self minImageDim] * 0.026 * MAX(0.2, scale);
    CGSize size = self.contentView.bounds.size;
    CGFloat maxX = MAX(radius, size.width - radius);
    CGFloat maxY = MAX(radius, size.height - radius);
    return CGPointMake(MIN(MAX(center.x, radius), maxX),
                       MIN(MAX(center.y, radius), maxY));
}

// Invalidate only where the dragged element was and is now, instead of
// re-rasterizing the whole overlay on every touch move.
- (void)invalidateDragBounds:(CGRect)current {
    if (self.dragPreview) {
        // v5.52: coalesce touch moves to one dirty-rect redraw per
        // display frame instead of invalidating on every move.
        [self schedulePreviewRedrawFromRect:self.lastDragBounds
                                     toRect:current];
        self.lastDragBounds = current;
        return;
    }
    CGRect dirty = CGRectIsNull(self.lastDragBounds)
        ? current : CGRectUnion(self.lastDragBounds, current);
    [self.overlay setNeedsDisplayInRect:dirty];
    self.lastDragBounds = current;
}

// v5.31: which corner (0 TL, 1 TR, 2 BL, 3 BR) is grabbed, or -1 for
// "not a corner grab" (i.e. a move). The old text grab radius was ~36
// screen points with corner priority, so on small/short text the four
// corner zones covered the whole box and dragging the middle resized
// instead of moving. Now: grab radius is tighter, the interior is a
// protected move zone (12 screen points from each edge; on small boxes
// at least the central 40% in each axis stays move-only), and the
// nearest corner must also be nearer than the box centre, so edge
// midpoints of small boxes move rather than resize. The mode is decided
// once at touch-begin and never switches mid-drag.
- (NSInteger)cornerIndexForRect:(CGRect)r atPoint:(CGPoint)point grab:(CGFloat)grab {
    CGFloat pt = [self hitThreshold] / 26.0; // one screen point, image coords
    CGFloat mx = MIN(12.0 * pt, r.size.width * 0.30);
    CGFloat my = MIN(12.0 * pt, r.size.height * 0.30);
    if (CGRectContainsPoint(CGRectInset(r, mx, my), point)) return -1;
    CGPoint corners[4] = {
        r.origin, CGPointMake(CGRectGetMaxX(r), r.origin.y),
        CGPointMake(r.origin.x, CGRectGetMaxY(r)),
        CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))};
    NSInteger best = -1;
    CGFloat bestDist = CGFLOAT_MAX;
    for (int c = 0; c < 4; c++) {
        CGFloat d = hypot(point.x - corners[c].x, point.y - corners[c].y);
        if (d < bestDist) { bestDist = d; best = c; }
    }
    if (bestDist >= grab) return -1;
    CGFloat centerDist = hypot(point.x - CGRectGetMidX(r),
                               point.y - CGRectGetMidY(r));
    if (bestDist >= centerDist) return -1;
    return best;
}

// v5.31: blue-dot grab radius tightened to ~24 screen points.
- (BOOL)textCornerHitForElement:(NSDictionary *)el atPoint:(CGPoint)point {
    CGRect r = [self textRectForElement:el];
    CGFloat grab = [self hitThreshold] * (24.0 / 26.0);
    return [self cornerIndexForRect:r atPoint:point grab:grab] >= 0;
}

- (void)beginTextResizeAtPoint:(CGPoint)point index:(NSInteger)idx {
    self.movingIndex = idx;
    self.selectedIndex = idx;
    self.dragMode = 4;
    NSDictionary *el = self.elements[idx];
    self.textResizeCenter = [el[@"center"] CGPointValue];
    self.textResizeStartScale = [self scaleOfElement:el];
    self.textResizeStartDist = MAX(hypot(point.x - self.textResizeCenter.x,
                                         point.y - self.textResizeCenter.y),
                                   [self hitThreshold] * 0.5);
    [self syncSliderToSelected];
    [self pushUndo]; // one snapshot for the whole drag
}

- (void)overlayTouchesBegan:(CGPoint)point {
    self.suppressTouchEnd = NO;
    self.touchUndoSnapshot = nil;
    self.strokeSnapshotActive = NO;
    self.undoCountAtTouchBegin = (NSInteger)self.undoStack.count;
    self.touchBeginSelectedIndex = self.selectedIndex;
    self.touchBeginEditingStyle = self.editingMarkStyle;
    NSMutableArray *snapshot = [NSMutableArray array];
    for (NSDictionary *el in self.elements)
        [snapshot addObject:[el mutableCopy]];
    self.touchBeginElements = snapshot;
    if (!self.image) return;
    if (self.paletteOpen) {
        [self togglePalette];
        self.suppressTouchEnd = YES; // v5.46: close-only tap
        return;
    }
    if (self.colorPopoverOpen) {
        [self toggleColorPopover];
        self.suppressTouchEnd = YES;
        return;
    }
    self.dragStart = point;
    self.lastPoint = point;
    self.movedFar = NO;
    self.movingIndex = -1;
    self.previewElement = nil;
    self.dragMode = 0;
    self.lastDragBounds = CGRectNull;
    // v5.26: blue dots are visible while the panel is open, so a corner
    // grab on the selected text must start a resize instead of being
    // swallowed by the tap-to-close-panel path below.
    if (self.tool == TMToolText &&
        self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count &&
        [self.elements[self.selectedIndex][@"type"] integerValue] == TMToolText &&
        [self textCornerHitForElement:self.elements[self.selectedIndex] atPoint:point]) {
        [self beginTextResizeAtPoint:point index:self.selectedIndex];
        [self beginDragPreview];
        [self ensureSceneCache];
        self.lastDragBounds = [self boundsOfElement:self.elements[self.movingIndex]];
        [self.overlay setNeedsDisplay];
        return;
    }
    // v5.31: panel open + drag on the selected text's interior moves it
    // (mode locked to move at touch-begin); only blank canvas closes.
    if (self.optionsOpen && self.tool == TMToolText &&
        self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count &&
        [self.elements[self.selectedIndex][@"type"] integerValue] == TMToolText) {
        NSDictionary *el = self.elements[self.selectedIndex];
        CGRect r = [self textRectForElement:el];
        if (CGRectContainsPoint(CGRectInset(r, -[self hitThreshold] * 0.4,
                                            -[self hitThreshold] * 0.4), point)) {
            self.movingIndex = self.selectedIndex;
            self.dragMode = 0;
            CGPoint center = [el[@"center"] CGPointValue];
            self.moveOffset = CGPointMake(point.x - center.x, point.y - center.y);
            [self pushUndo];
            [self ensureSceneCache];
            self.lastDragBounds = [self boundsOfElement:el];
            [self.overlay setNeedsDisplay];
            return;
        }
    }
    if (self.optionsOpen) {
        [self hideOptionsPanel];
        // v5.46: this tap only closes the panel; its touch-end must
        // not fall through to the text/number add branches.
        self.suppressTouchEnd = YES;
        return;
    }

    switch (self.tool) {
        case TMToolHighlight:
            if (self.chars.count == 0) {
                [self tmShowStatus:self.ocrRunning
                    ? @"文字识别中，稍等再画" : @"未识别到文字，正在重试"];
                if (!self.ocrRunning) [self runOCR];
            }
            self.strokeChanged = NO;
            self.paragraphMode = NO;
            self.strokeMarksSnapshot = [self.marks copy];
            self.strokeSnapshotActive = YES;
            self.strokeStartChar = [self nearestCharAtPoint:point];
            [self pushUndo];
            [self applyStrokeAtPoint:point];
            break;
        case TMToolRect:
        case TMToolBlur:
        case TMToolSpotlight: {
            if (self.tool == TMToolBlur && self.blurCache.count < 3)
                [self prepareBlurImages];
            NSInteger idx = [self elementIndexAtPoint:point ofTypes:@[@(self.tool)]];
            if (idx >= 0) {
                self.movingIndex = idx;
                self.selectedIndex = idx;
                [self syncSliderToSelected];
                CGRect r = [self.elements[idx][@"rect"] CGRectValue];
                self.moveOffset = CGPointMake(point.x - r.origin.x, point.y - r.origin.y);
                // Grab near a corner = resize from the opposite corner.
                // v5.31: same protected-interior rule as text, so small
                // rects can still be moved by their middle.
                NSInteger corner = [self cornerIndexForRect:r atPoint:point
                                                       grab:[self hitThreshold]];
                if (corner >= 0) {
                    CGPoint corners[4] = {
                        r.origin, CGPointMake(CGRectGetMaxX(r), r.origin.y),
                        CGPointMake(r.origin.x, CGRectGetMaxY(r)),
                        CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))};
                    self.dragMode = 3;
                    self.resizeAnchor = corners[3 - corner];
                }
                [self pushUndo];
            }
            break;
        }
        case TMToolArrow: {
            NSInteger idx = [self elementIndexAtPoint:point ofTypes:@[@(TMToolArrow)]];
            if (idx >= 0) {
                self.movingIndex = idx;
                self.selectedIndex = idx;
                [self syncSliderToSelected];
                CGPoint from = [self.elements[idx][@"from"] CGPointValue];
                CGPoint to = [self.elements[idx][@"to"] CGPointValue];
                self.moveOffset = CGPointMake(point.x - from.x, point.y - from.y);
                // Grab near an endpoint = change direction / length.
                // v5.31: endpoint must be nearer than the midpoint, so
                // dragging a short arrow by its middle moves it.
                CGFloat grab = [self hitThreshold];
                CGFloat dTo = hypot(point.x - to.x, point.y - to.y);
                CGFloat dFrom = hypot(point.x - from.x, point.y - from.y);
                CGFloat dMid = hypot(point.x - (from.x + to.x) / 2,
                                     point.y - (from.y + to.y) / 2);
                if (dTo < grab && dTo < dMid && dTo <= dFrom) self.dragMode = 2;
                else if (dFrom < grab && dFrom < dMid) self.dragMode = 1;
                [self pushUndo];
            }
            break;
        }
        case TMToolText: {
            NSInteger idx = [self elementIndexAtPoint:point ofTypes:@[@(TMToolText)]];
            if (idx >= 0) {
                if ([self textCornerHitForElement:self.elements[idx] atPoint:point]) {
                    [self beginTextResizeAtPoint:point index:idx];
                } else {
                    self.movingIndex = idx;
                    self.selectedIndex = idx;
                    [self syncSliderToSelected];
                    CGPoint center = [self.elements[idx][@"center"] CGPointValue];
                    self.moveOffset = CGPointMake(point.x - center.x, point.y - center.y);
                    [self pushUndo];
                }
            }
            break;
        }
        case TMToolNumber: {
            NSInteger idx = [self elementIndexAtPoint:point ofTypes:@[@(TMToolNumber)]];
            if (idx >= 0) {
                self.movingIndex = idx;
                self.selectedIndex = idx;
                [self syncSliderToSelected];
                CGPoint center = [self.elements[idx][@"center"] CGPointValue];
                self.moveOffset = CGPointMake(point.x - center.x, point.y - center.y);
                [self pushUndo];
            }
            break;
        }
    }
    // v5.52: resize drags (dragMode 1-4) run in preview mode.
    if (self.movingIndex >= 0 && self.dragMode >= 1 && self.dragMode <= 4) {
        [self beginDragPreview];
    }
    if (self.tool == TMToolRect || self.tool == TMToolArrow ||
        self.tool == TMToolBlur || self.tool == TMToolSpotlight ||
        self.movingIndex >= 0) {
        [self ensureSceneCache];
    }
    if (self.movingIndex >= 0) {
        // Erase the element's original position on the first drag frame,
        // otherwise a stub of it stays behind.
        self.lastDragBounds = [self boundsOfElement:self.elements[self.movingIndex]];
        [self.overlay setNeedsDisplay];
    }
}

- (void)overlayTouchesMoved:(CGPoint)point {
    if (!self.image) return;
    if (hypot(point.x - self.dragStart.x, point.y - self.dragStart.y) > [self hitThreshold] * 0.4) {
        self.movedFar = YES;
    }
    switch (self.tool) {
        case TMToolHighlight: {
            // Swipe right then pull down without lifting: whole-paragraph select.
            NSInteger curChar = [self nearestCharAtPoint:point];
            if (self.strokeStartChar >= 0 && curChar >= 0 &&
                ![self.chars[curChar][@"line"] isEqual:self.chars[self.strokeStartChar][@"line"]]) {
                self.paragraphMode = YES;
            }
            if (self.paragraphMode && curChar >= 0) {
                [self applyParagraphSelectionToChar:curChar];
                break;
            }
            CGFloat dist = hypot(point.x - self.lastPoint.x, point.y - self.lastPoint.y);
            CGFloat step = MAX(4.0, [self hitThreshold] * 0.25);
            NSInteger steps = MAX(1, (NSInteger)(dist / step));
            for (NSInteger s = 1; s <= steps; s++) {
                CGPoint p = CGPointMake(self.lastPoint.x + (point.x - self.lastPoint.x) * s / steps,
                                        self.lastPoint.y + (point.y - self.lastPoint.y) * s / steps);
                [self applyStrokeAtPoint:p];
            }
            break;
        }
        case TMToolRect:
        case TMToolBlur:
        case TMToolSpotlight:
            if (self.movingIndex >= 0) {
                NSMutableDictionary *el = self.elements[self.movingIndex];
                CGRect r = [el[@"rect"] CGRectValue];
                if (self.dragMode == 3) {
                    r = CGRectMake(MIN(self.resizeAnchor.x, point.x),
                                   MIN(self.resizeAnchor.y, point.y),
                                   fabs(point.x - self.resizeAnchor.x),
                                   fabs(point.y - self.resizeAnchor.y));
                } else {
                    r.origin = CGPointMake(point.x - self.moveOffset.x, point.y - self.moveOffset.y);
                }
                el[@"rect"] = [NSValue valueWithCGRect:r];
                [self invalidateDragBounds:[self boundsOfElement:el]];
            } else {
                self.previewElement = [self makeRectElementFrom:self.dragStart to:point];
                [self invalidateDragBounds:[self boundsOfElement:self.previewElement]];
            }
            break;
        case TMToolArrow:
            if (self.movingIndex >= 0) {
                NSMutableDictionary *el = self.elements[self.movingIndex];
                if (self.dragMode == 1) {
                    el[@"from"] = [NSValue valueWithCGPoint:point];
                } else if (self.dragMode == 2) {
                    el[@"to"] = [NSValue valueWithCGPoint:point];
                } else {
                    CGPoint from = [el[@"from"] CGPointValue];
                    CGPoint to = [el[@"to"] CGPointValue];
                    CGPoint delta = CGPointMake(point.x - self.lastPoint.x, point.y - self.lastPoint.y);
                    el[@"from"] = [NSValue valueWithCGPoint:CGPointMake(from.x + delta.x, from.y + delta.y)];
                    el[@"to"] = [NSValue valueWithCGPoint:CGPointMake(to.x + delta.x, to.y + delta.y)];
                }
                [self invalidateDragBounds:[self boundsOfElement:el]];
            } else {
                self.previewElement = [self makeArrowElementFrom:self.dragStart to:point];
                [self invalidateDragBounds:[self boundsOfElement:self.previewElement]];
            }
            break;
        case TMToolNumber:
            // Only once the finger has clearly started dragging: applying
            // the six-position lift on the first micro-move of a tap would
            // teleport the label, and touch-end then discards the undo
            // snapshot for a "tap", leaving the jump un-undoable.
            if (self.movingIndex >= 0 && self.movedFar) {
                NSMutableDictionary *el = self.elements[self.movingIndex];
                // Float above the finger so it stays visible while dragging.
                CGFloat lift = [self minImageDim] * 0.026 *
                    [self scaleOfElement:el] * 6.0;
                CGPoint center = CGPointMake(point.x - self.moveOffset.x,
                                             point.y - self.moveOffset.y - lift);
                el[@"center"] = [NSValue valueWithCGPoint:
                    [self clampedNumberCenter:center
                                        scale:[self scaleOfElement:el]]];
                [self invalidateDragBounds:[self boundsOfElement:el]];
            }
            break;
        case TMToolText:
            if (self.movingIndex >= 0 && self.dragMode == 4) {
                // Blue-dot drag: scale by finger distance from the fixed
                // centre. v5.31: no upper limit (user asked text can grow
                // without bound); only the 0.35 floor remains so it can't
                // shrink away. The panel slider keeps its 0.35-2.6 range
                // for display only: over-range scales park the thumb at
                // max, the real scale in the element/toolScales (and thus
                // persistence) is never pulled back.
                NSMutableDictionary *el = self.elements[self.movingIndex];
                CGFloat dist = hypot(point.x - self.textResizeCenter.x,
                                     point.y - self.textResizeCenter.y);
                CGFloat scale = self.textResizeStartScale * dist / self.textResizeStartDist;
                scale = MAX(self.sizeSlider.minimumValue, scale);
                el[@"scale"] = @(scale);
                self.toolScales[@(TMToolText)] = @(scale);
                self.sizeSlider.value = MIN(self.sizeSlider.maximumValue, scale);
                [self invalidateDragBounds:CGRectInset([self boundsOfElement:el],
                    -[self hitThreshold], -[self hitThreshold])];
            } else if (self.movingIndex >= 0) {
                NSMutableDictionary *el = self.elements[self.movingIndex];
                el[@"center"] = [NSValue valueWithCGPoint:
                    CGPointMake(point.x - self.moveOffset.x, point.y - self.moveOffset.y)];
                [self invalidateDragBounds:[self boundsOfElement:el]];
            }
            break;
    }
    self.lastPoint = point;
}

- (void)overlayTouchesCancelled {
    self.suppressTouchEnd = NO;
    [self tmRollbackTouchBegin];
}

- (void)overlayTouchesEnded:(CGPoint)point {
    self.touchBeginElements = nil;
    if (!self.image) return;
    if (self.suppressTouchEnd) {
        self.suppressTouchEnd = NO;
        [self endDragPreview];
        self.movingIndex = -1;
        self.previewElement = nil;
        [self.overlay setNeedsDisplay];
        return;
    }
    [self endDragPreview]; // v5.52: full-quality redraw on release
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    switch (self.tool) {
        case TMToolHighlight:
            if (!self.strokeChanged) [self tmRemoveTouchUndo];
            break;
        case TMToolRect:
        case TMToolBlur:
        case TMToolSpotlight:
            if (self.movingIndex >= 0) {
                if (!self.movedFar) [self tmRemoveTouchUndo];
            } else if (self.previewElement) {
                CGRect r = [self.previewElement[@"rect"] CGRectValue];
                CGFloat minSize = [self hitThreshold] * 0.8;
                if (r.size.width > minSize && r.size.height > minSize) {
                    [self pushUndo];
                    [self.elements addObject:self.previewElement];
                    self.selectedIndex = (NSInteger)self.elements.count - 1;
                }
                self.previewElement = nil;
                [self.overlay setNeedsDisplay];
            }
            break;
        case TMToolArrow:
            if (self.movingIndex >= 0) {
                if (!self.movedFar) [self tmRemoveTouchUndo];
            } else if (self.previewElement) {
                CGPoint from = [self.previewElement[@"from"] CGPointValue];
                CGPoint to = [self.previewElement[@"to"] CGPointValue];
                if (hypot(to.x - from.x, to.y - from.y) > [self hitThreshold]) {
                    [self pushUndo];
                    [self.elements addObject:self.previewElement];
                    self.selectedIndex = (NSInteger)self.elements.count - 1;
                }
                self.previewElement = nil;
                [self.overlay setNeedsDisplay];
            }
            break;
        case TMToolText:
            if (self.movingIndex >= 0) {
                if (!self.movedFar) {
                    [self tmRemoveTouchUndo];
                } else if (self.dragMode == 4) {
                    [self saveSpecs]; // persist the dragged text size
                    [self syncSliderToSelected];
                }
            } else if (!self.movedFar &&
                       [self elementIndexAtPoint:point
                                         ofTypes:@[@(TMToolText)]] < 0) {
                // v5.46: only a tap on blank canvas adds text; a tap
                // landing on existing text never does.
                [self addTextAtPoint:point];
            }
            break;
        case TMToolNumber:
            if (self.movingIndex >= 0) {
                if (!self.movedFar) [self tmRemoveTouchUndo];
            } else if (!self.movedFar) {
                [self pushUndo];
                NSInteger next = 1;
                for (NSDictionary *el in self.elements) {
                    if ([el[@"type"] integerValue] == TMToolNumber) next++;
                }
                [self.elements addObject:[@{
                    @"type": @(TMToolNumber),
                    @"number": @(next),
                    @"center": [NSValue valueWithCGPoint:
                        [self clampedNumberCenter:point
                                            scale:[self currentScale]]],
                    @"rgba": TMColorToRGBA(self.currentColor),
                    @"scale": @([self currentScale]),
                } mutableCopy]];
                self.selectedIndex = (NSInteger)self.elements.count - 1;
                [self.overlay setNeedsDisplay];
            }
            break;
    }
    self.movingIndex = -1;
    self.dragMode = 0;
    self.strokeSnapshotActive = NO;
    self.strokeMarksSnapshot = nil;
    self.touchUndoSnapshot = nil;
    [self syncDeleteVisibility];
    [self syncUndoVisibility];
}

- (void)syncSliderToSelected {
    if (self.selectedIndex >= 0 && self.selectedIndex < (NSInteger)self.elements.count) {
        CGFloat scale = [self scaleOfElement:self.elements[self.selectedIndex]];
        self.toolScales[@(self.tool)] = @(scale); // real scale, may exceed slider
        self.sizeSlider.value = MIN(self.sizeSlider.maximumValue, scale);
    }
    [self.overlay setNeedsDisplay];
}

- (NSMutableDictionary *)makeRectElementFrom:(CGPoint)a to:(CGPoint)b {
    CGRect rect = CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y),
                             fabs(b.x - a.x), fabs(b.y - a.y));
    NSMutableDictionary *el = [@{@"type": @(self.tool),
                                 @"rect": [NSValue valueWithCGRect:rect]} mutableCopy];
    if (self.tool == TMToolRect) {
        el[@"rgba"] = TMColorToRGBA(self.currentColor);
        el[@"scale"] = @([self currentScale]);
    } else if (self.tool == TMToolBlur) {
        el[@"level"] = @(self.sizeIndex);
    } else if (self.tool == TMToolSpotlight) {
        el[@"dimAlpha"] = @(self.spotlightAlpha);
    }
    return el;
}

- (NSMutableDictionary *)makeArrowElementFrom:(CGPoint)a to:(CGPoint)b {
    return [@{@"type": @(TMToolArrow),
              @"from": [NSValue valueWithCGPoint:a],
              @"to": [NSValue valueWithCGPoint:b],
              @"rgba": TMColorToRGBA(self.currentColor),
              @"scale": @([self currentScale])} mutableCopy];
}

- (NSInteger)nearestCharAtPoint:(CGPoint)point {
    NSInteger best = -1;
    CGFloat bestDist = CGFLOAT_MAX;
    for (NSUInteger i = 0; i < self.chars.count; i++) {
        CGRect r = [self.chars[i][@"rect"] CGRectValue];
        CGFloat dx = MAX(0, MAX(r.origin.x - point.x, point.x - CGRectGetMaxX(r)));
        CGFloat dy = fabs(point.y - CGRectGetMidY(r));
        CGFloat dist = hypot(dx, dy);
        if (dist < bestDist) { bestDist = dist; best = (NSInteger)i; }
    }
    return best;
}

// Lines in reading order (top to bottom), chars left to right within a line.
- (NSArray<NSArray<NSNumber *> *> *)orderedLines {
    NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *byLine =
        [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < self.chars.count; i++) {
        NSNumber *line = self.chars[i][@"line"];
        if (!byLine[line]) byLine[line] = [NSMutableArray array];
        [byLine[line] addObject:@(i)];
    }
    NSArray<NSNumber *> *lineKeys = [byLine.allKeys sortedArrayUsingComparator:
        ^NSComparisonResult(NSNumber *a, NSNumber *b) {
            CGFloat ya = CGRectGetMidY([self.chars[byLine[a].firstObject.unsignedIntegerValue][@"rect"] CGRectValue]);
            CGFloat yb = CGRectGetMidY([self.chars[byLine[b].firstObject.unsignedIntegerValue][@"rect"] CGRectValue]);
            return ya < yb ? NSOrderedAscending : NSOrderedDescending;
        }];
    NSMutableArray *lines = [NSMutableArray array];
    for (NSNumber *key in lineKeys) {
        NSArray *sorted = [byLine[key] sortedArrayUsingComparator:
            ^NSComparisonResult(NSNumber *a, NSNumber *b) {
                CGFloat xa = CGRectGetMidX([self.chars[a.unsignedIntegerValue][@"rect"] CGRectValue]);
                CGFloat xb = CGRectGetMidX([self.chars[b.unsignedIntegerValue][@"rect"] CGRectValue]);
                return xa < xb ? NSOrderedAscending : NSOrderedDescending;
            }];
        [lines addObject:sorted];
    }
    return lines;
}

- (void)applyParagraphSelectionToChar:(NSInteger)curChar {
    NSArray<NSArray<NSNumber *> *> *lines = [self orderedLines];
    NSInteger startLine = -1, curLine = -1, startPos = 0, curPos = 0;
    for (NSUInteger l = 0; l < lines.count; l++) {
        NSUInteger sp = [lines[l] indexOfObject:@(self.strokeStartChar)];
        if (sp != NSNotFound) { startLine = (NSInteger)l; startPos = (NSInteger)sp; }
        NSUInteger cp = [lines[l] indexOfObject:@(curChar)];
        if (cp != NSNotFound) { curLine = (NSInteger)l; curPos = (NSInteger)cp; }
    }
    if (startLine < 0 || curLine < 0) return;
    // Restore pre-stroke marks, then paint the selection range.
    self.marks = [self.strokeMarksSnapshot mutableCopy];
    NSDictionary *mark = @{@"mode": @0,
                           @"rgba": TMColorToRGBA(self.currentColor),
                           @"alpha": @(self.highlightAlpha)};
    NSInteger loLine = MIN(startLine, curLine), hiLine = MAX(startLine, curLine);
    for (NSInteger l = loLine; l <= hiLine; l++) {
        NSArray<NSNumber *> *line = lines[l];
        NSInteger from = 0, to = (NSInteger)line.count - 1;
        if (l == startLine && l == curLine) {
            from = MIN(startPos, curPos); to = MAX(startPos, curPos);
        } else if (l == loLine) {
            from = (loLine == startLine) ? startPos : curPos;
        } else if (l == hiLine) {
            to = (hiLine == startLine) ? startPos : curPos;
        }
        for (NSInteger p = from; p <= to; p++) {
            self.marks[line[p]] = mark;
        }
    }
    self.strokeChanged = YES;
    self.cacheDirty = YES;
    [self.overlay setNeedsDisplay];
}

- (void)applyStrokeAtPoint:(CGPoint)point {
    CGRect dirty = CGRectNull;
    // Collect chars near the point, keep only the closest text line.
    NSMutableArray<NSNumber *> *candidates = [NSMutableArray array];
    CGFloat bestDist = CGFLOAT_MAX;
    CGFloat bestMidY = 0;
    for (NSUInteger i = 0; i < self.chars.count; i++) {
        CGRect r = [self.chars[i][@"rect"] CGRectValue];
        CGFloat h = r.size.height;
        if (point.x < r.origin.x - h * 0.35 || point.x > CGRectGetMaxX(r) + h * 0.35) continue;
        CGFloat dist = fabs(point.y - CGRectGetMidY(r));
        if (dist > h * 1.0) continue;
        [candidates addObject:@(i)];
        if (dist < bestDist) { bestDist = dist; bestMidY = CGRectGetMidY(r); }
    }
    for (NSNumber *num in candidates) {
        NSUInteger i = num.unsignedIntegerValue;
        CGRect r = [self.chars[i][@"rect"] CGRectValue];
        if (fabs(CGRectGetMidY(r) - bestMidY) > r.size.height * 0.35) continue;
        BOOL changed = NO;
        NSDictionary *mark = @{@"mode": @(self.mode == 1 ? 1 : 0),
                               @"rgba": TMColorToRGBA(self.currentColor),
                               @"alpha": @(self.highlightAlpha)};
        if (![self.marks[num] isEqual:mark]) {
            self.marks[num] = mark;
            changed = YES;
        }
        if (changed) {
            self.strokeChanged = YES;
            CGRect charDirty = CGRectInset(r, -r.size.height * 0.3, -r.size.height * 0.3);
            dirty = CGRectIsNull(dirty) ? charDirty : CGRectUnion(dirty, charDirty);
        }
    }
    if (!CGRectIsNull(dirty)) [self.overlay setNeedsDisplayInRect:dirty];
}

#pragma mark - Element hit testing

- (CGRect)textRectForElement:(NSDictionary *)el {
    NSString *string = el[@"string"];
    CGFloat fontSize = [self fontSizeForElement:el];
    UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
    CGSize textSize = [string sizeWithAttributes:@{NSFontAttributeName: font}];
    CGPoint center = [el[@"center"] CGPointValue];
    CGRect rect = CGRectMake(center.x - textSize.width / 2, center.y - textSize.height / 2,
                             textSize.width, textSize.height);
    if ([el[@"bgRGBA"] isKindOfClass:[NSArray class]] ||
        (el[@"bg"] && [el[@"bg"] integerValue] != 0)) {
        rect = CGRectInset(rect, -fontSize * 0.38, -fontSize * 0.20);
    }
    return rect;
}

- (NSInteger)elementIndexAtPoint:(CGPoint)point ofTypes:(NSArray<NSNumber *> *)types {
    CGFloat threshold = [self hitThreshold];
    for (NSInteger i = (NSInteger)self.elements.count - 1; i >= 0; i--) {
        NSDictionary *el = self.elements[i];
        TMTool type = (TMTool)[el[@"type"] integerValue];
        if (types && ![types containsObject:@(type)]) continue;
        BOOL hit = NO;
        switch (type) {
            case TMToolRect:
            case TMToolBlur:
            case TMToolSpotlight: {
                CGRect r = [el[@"rect"] CGRectValue];
                hit = CGRectContainsPoint(CGRectInset(r, -threshold * 0.4, -threshold * 0.4), point);
                break;
            }
            case TMToolArrow: {
                CGPoint from = [el[@"from"] CGPointValue];
                CGPoint to = [el[@"to"] CGPointValue];
                hit = [self distanceFromPoint:point toSegmentFrom:from to:to] < threshold * 0.7;
                break;
            }
            case TMToolNumber: {
                CGPoint center = [el[@"center"] CGPointValue];
                CGFloat radius = [self minImageDim] * 0.026 * [self scaleOfElement:el];
                hit = hypot(point.x - center.x, point.y - center.y) < MAX(radius, threshold * 0.7);
                break;
            }
            case TMToolText: {
                CGRect r = [self textRectForElement:el];
                hit = CGRectContainsPoint(CGRectInset(r, -threshold * 0.4, -threshold * 0.4), point);
                break;
            }
            default: break;
        }
        if (hit) return i;
    }
    return -1;
}

- (CGFloat)distanceFromPoint:(CGPoint)p toSegmentFrom:(CGPoint)a to:(CGPoint)b {
    CGFloat dx = b.x - a.x, dy = b.y - a.y;
    CGFloat len2 = dx * dx + dy * dy;
    CGFloat t = len2 > 0 ? MAX(0, MIN(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0;
    CGPoint proj = CGPointMake(a.x + t * dx, a.y + t * dy);
    return hypot(p.x - proj.x, p.y - proj.y);
}

#pragma mark - Text elements

- (void)addTextAtPoint:(CGPoint)point {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加文字"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"输入文字";
        field.returnKeyType = UIReturnKeyDone;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            NSString *text = alert.textFields.firstObject.text;
            if (text.length == 0) return;
            [weakSelf pushUndo];
            [weakSelf.elements addObject:[@{
                @"type": @(TMToolText),
                @"string": text,
                @"center": [NSValue valueWithCGPoint:point],
                @"rgba": TMColorToRGBA(weakSelf.currentColor),
                @"scale": @([weakSelf currentScale]),
                @"bgRGBA": weakSelf.textBGRGBA ?: [NSNull null],
                @"strokeRGBA": weakSelf.textStrokeRGBA ?: [NSNull null],
                @"strokeWidth": @(weakSelf.textStrokeWidth),
            } mutableCopy]];
            [weakSelf.overlay setNeedsDisplay];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Drawing

- (CGFloat)minImageDim {
    CGSize s = self.contentView.bounds.size;
    return MAX(100.0, MIN(s.width, s.height));
}

- (CGFloat)scaleOfElement:(NSDictionary *)el {
    NSNumber *scale = el[@"scale"];
    return scale ? MAX(0.2, scale.doubleValue) : 1.0;
}

- (CGFloat)lineWidthForElement:(NSDictionary *)el {
    return [self minImageDim] * 0.006 * [self scaleOfElement:el];
}

- (CGFloat)fontSizeForElement:(NSDictionary *)el {
    return [self minImageDim] * 0.042 * [self scaleOfElement:el];
}


// v5.49: slider (0..40, continuous) -> outline dilation radius in
// image pixels. Square curve so the front of the slider is fine:
// radius = fontSize * 12% * (w/40)^2. w=14 -> 1.5% of font size
// (hairline rim), default w=22 -> 3.6%, w=40 -> 12% (sticker edge).
// The old linear w/200 mapping put the default at 8% already, so a
// slight drag filled the counters and read as a solid white block.
- (CGFloat)outlineRadiusForWidth:(CGFloat)w fontSize:(CGFloat)fontSize {
    CGFloat t = MAX(0, MIN(40, w)) / 40.0;
    return fontSize * 0.12 * t * t;
}

// v5.50: sticker-style outline by offset stamping — the text is drawn
// in the stroke colour at many offsets on rings of radius <= `radius`,
// so neighbouring strokes/characters fuse and only the outer ring
// shows (unlike NSStrokeWidth, which outlines every stroke). The
// v5.48/v5.49 CIMorphologyMaximum dilation filled the whole mask
// bounds on device (slight slider move -> solid block), so morphology
// is gone; stamping expands the silhouette by exactly `radius` and
// grows continuously from a hairline. Returns a stroke-coloured image
// of `textSize` expanded by `pad` on every side; cached per
// string/font/colour/width.
- (UIImage *)textOutlineImageForString:(NSString *)string
                                  font:(UIFont *)font
                              textSize:(CGSize)textSize
                           strokeColor:(UIColor *)strokeColor
                                radius:(CGFloat)radius
                                   pad:(CGFloat)pad {
    CGFloat r, g, b, a;
    [strokeColor getRed:&r green:&g blue:&b alpha:&a];
    // v5.51: while a slider is dragging, stamp at display resolution
    // (image px -> screen px is zoomScale * screenScale; 0.75x of
    // that is plenty for a moving preview) with the radius quantized
    // to 0.5px so slow drags hit the preview cache. Touch-up
    // re-renders at full resolution with the exact radius.
    BOOL preview = self.sliderPreview || self.dragPreview; // v5.52
    CGFloat renderScale = 1.0;
    if (preview) {
        CGFloat displayScale = self.scrollView.zoomScale *
                               [UIScreen mainScreen].scale;
        renderScale = MAX(0.2, MIN(1.0, displayScale * 0.75));
        radius = round(radius * 2.0) / 2.0;
        if (radius < 0.25) return nil;
    }
    NSMutableDictionary<NSString *, UIImage *> *cache =
        preview ? self.previewOutlineCache : self.textOutlineCache;
    // v5.52: in preview, quantize the font size in the cache key
    // (~3% steps) so a blue-dot drag reuses nearby stamps instead
    // of re-stamping every frame; the image is stretched to the
    // current rect, and touch-up re-renders exact.
    CGFloat keyFontSize = font.pointSize;
    if (preview) {
        CGFloat step = MAX(2.0, font.pointSize * 0.03);
        keyFontSize = round(font.pointSize / step) * step;
    }
    NSString *key = [NSString stringWithFormat:@"%@|%.1f|%.3f,%.3f,%.3f|%.2f|%.2f",
                     string, keyFontSize, r, g, b, radius, renderScale];
    UIImage *cached = cache[key];
    if (cached) return cached;
    if (cache.count > (preview ? 32 : 64)) [cache removeAllObjects];

    CGSize canvas = CGSizeMake(ceil(textSize.width + pad * 2),
                               ceil(textSize.height + pad * 2));
    if (canvas.width < 1 || canvas.height < 1) return nil;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    format.scale = renderScale; // 1.0 = image pixels; <1 in preview
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:canvas format:format];
    // Pre-render the text once in the stroke colour (alpha is always
    // 1 for stroke colours), then blit it at ring offsets. Direction
    // count keeps arc spacing ~1px so the rim has no scallops; inner
    // rings fill concave notches the outer ring leaves.
    NSDictionary *stampAttrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: strokeColor,
    };
    UIGraphicsImageRenderer *stampRenderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:textSize format:format];
    UIImage *stamp = [stampRenderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        [string drawInRect:CGRectMake(0, 0, textSize.width, textSize.height)
            withAttributes:stampAttrs];
    }];
    if (!stamp) return nil;
    UIImage *outline = [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        // Preview: two rings, direction count by display-px arc
        // length (<= ~57 blits vs ~250 at full quality).
        CGFloat fractions[] = {1.0, 0.7, 0.4};
        NSInteger rings = preview ? 2 : 3;
        for (NSInteger ring = 0; ring < rings; ring++) {
            CGFloat rr = radius * (preview && ring == 1 ? 0.5
                                                         : fractions[ring]);
            if (rr < 0.3) continue;
            NSInteger count = (NSInteger)ceil(2.0 * M_PI * rr *
                                              (preview ? renderScale : 1.0));
            count = preview ? MAX(16, MIN(40, count))
                            : MAX(24, MIN(160, count));
            for (NSInteger i = 0; i < count; i++) {
                CGFloat ang = i * 2.0 * M_PI / count;
                [stamp drawAtPoint:CGPointMake(pad + cos(ang) * rr,
                                               pad + sin(ang) * rr)];
            }
        }
        [stamp drawAtPoint:CGPointMake(pad, pad)];
    }];
    if (outline) cache[key] = outline;
    return outline;
}

- (void)drawElement:(NSDictionary *)el inContext:(CGContextRef)ctx size:(CGSize)size {
    TMTool type = (TMTool)[el[@"type"] integerValue];
    CGFloat minDim = [self minImageDim];
    if (type == TMToolBlur) {
        CGRect rect = [el[@"rect"] CGRectValue];
        UIImage *blurred = self.blurCache[el[@"level"]] ?: self.blurCache[@1];
        CGContextSaveGState(ctx);
        UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:rect
                                                        cornerRadius:minDim * 0.012];
        [clip addClip];
        if (blurred) {
            // Draw only the cropped region, not the full-size image.
            CGRect crop = CGRectIntersection(rect, CGRectMake(0, 0, size.width, size.height));
            CGImageRef cropped = CGImageCreateWithImageInRect(blurred.CGImage, crop);
            if (cropped) {
                [[UIImage imageWithCGImage:cropped] drawInRect:crop];
                CGImageRelease(cropped);
            }
        } else {
            [[UIColor colorWithWhite:0.6 alpha:0.85] setFill];
            UIRectFill(rect);
        }
        CGContextRestoreGState(ctx);
    } else if (type == TMToolRect) {
        CGRect rect = [el[@"rect"] CGRectValue];
        CGFloat width = [self lineWidthForElement:el];
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                        cornerRadius:minDim * 0.016];
        path.lineWidth = width;
        [TMColorFromRGBA(el[@"rgba"]) setStroke];
        [path stroke];
    } else if (type == TMToolArrow) {
        CGPoint from = [el[@"from"] CGPointValue];
        CGPoint to = [el[@"to"] CGPointValue];
        CGFloat width = [self lineWidthForElement:el];
        UIColor *color = TMColorFromRGBA(el[@"rgba"]);
        CGFloat angle = atan2(to.y - from.y, to.x - from.x);
        CGFloat headLen = MAX(width * 4.2, minDim * 0.028);
        CGPoint headBase = CGPointMake(to.x - cos(angle) * headLen * 0.82,
                                       to.y - sin(angle) * headLen * 0.82);
        UIBezierPath *shaft = [UIBezierPath bezierPath];
        [shaft moveToPoint:from];
        [shaft addLineToPoint:headBase];
        shaft.lineWidth = width;
        shaft.lineCapStyle = kCGLineCapRound;
        [color setStroke];
        [shaft stroke];
        CGFloat spread = 0.46;
        UIBezierPath *head = [UIBezierPath bezierPath];
        [head moveToPoint:to];
        [head addLineToPoint:CGPointMake(to.x - cos(angle - spread) * headLen,
                                         to.y - sin(angle - spread) * headLen)];
        [head addLineToPoint:CGPointMake(to.x - cos(angle + spread) * headLen,
                                         to.y - sin(angle + spread) * headLen)];
        [head closePath];
        [color setFill];
        [head fill];
    } else if (type == TMToolNumber) {
        CGPoint center = [el[@"center"] CGPointValue];
        CGFloat radius = minDim * 0.026 * [self scaleOfElement:el];
        CGRect circle = CGRectMake(center.x - radius, center.y - radius, radius * 2, radius * 2);
        UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:circle];
        [TMColorFromRGBA(el[@"rgba"]) setFill];
        [path fill];
        path.lineWidth = MAX(1.5, radius * 0.09);
        [[UIColor whiteColor] setStroke];
        [path stroke];
        NSString *text = [NSString stringWithFormat:@"%ld", (long)[el[@"number"] integerValue]];
        CGFloat fontSize = radius * (text.length > 1 ? 0.95 : 1.15);
        NSDictionary *attrs = @{
            NSFontAttributeName: [UIFont boldSystemFontOfSize:fontSize],
            NSForegroundColorAttributeName: [UIColor whiteColor],
        };
        CGSize textSize = [text sizeWithAttributes:attrs];
        [text drawAtPoint:CGPointMake(center.x - textSize.width / 2,
                                      center.y - textSize.height / 2)
           withAttributes:attrs];
    } else if (type == TMToolText) {
        CGRect rect = [self textRectForElement:el];
        CGFloat fontSize = [self fontSizeForElement:el];
        UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
        UIColor *bgColor = nil;
        if ([el[@"bgRGBA"] isKindOfClass:[NSArray class]]) {
            bgColor = TMColorFromRGBA(el[@"bgRGBA"]);
        } else if (el[@"bg"] && [el[@"bg"] integerValue] != 0) {
            bgColor = [el[@"bg"] integerValue] == 1
                ? [UIColor colorWithWhite:1.0 alpha:0.92]
                : [UIColor colorWithWhite:0.0 alpha:0.82];
        }
        CGContextSaveGState(ctx);
        if (bgColor) {
            UIBezierPath *bgPath = [UIBezierPath bezierPathWithRoundedRect:rect
                                                              cornerRadius:fontSize * 0.28];
            [bgColor setFill];
            [bgPath fill];
            rect = CGRectInset(rect, fontSize * 0.38, fontSize * 0.20);
        } else if (![el[@"strokeRGBA"] isKindOfClass:[NSArray class]]) {
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, fontSize * 0.04),
                                        fontSize * 0.08,
                                        [UIColor colorWithWhite:0 alpha:0.45].CGColor);
        }
        NSDictionary *attrs = @{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: TMColorFromRGBA(el[@"rgba"]),
        };
        if ([el[@"strokeRGBA"] isKindOfClass:[NSArray class]]) {
            // v5.48: outline is one fused ring around the whole text
            // (sticker style), not per-stroke. v5.49: radius via the
            // square-curve mapping (see outlineRadiusForWidth:).
            CGFloat strokeWidth = el[@"strokeWidth"]
                ? MAX(0, MIN(40, [el[@"strokeWidth"] doubleValue])) : 22;
            CGFloat radius = [self outlineRadiusForWidth:strokeWidth
                                                fontSize:fontSize];
            if (radius > 0.25) {
                CGFloat pad = radius + fontSize * 0.06;
                UIImage *outline = [self textOutlineImageForString:el[@"string"]
                                                              font:font
                                                          textSize:rect.size
                                                       strokeColor:TMColorFromRGBA(el[@"strokeRGBA"])
                                                            radius:radius
                                                               pad:pad];
                if (outline) {
                    [outline drawInRect:CGRectInset(rect, -pad, -pad)];
                }
            }
        }
        [el[@"string"] drawInRect:rect withAttributes:attrs];
        CGContextRestoreGState(ctx);
    }
}

- (void)drawSpotlightDimInContext:(CGContextRef)ctx size:(CGSize)size
                   includePreview:(BOOL)includePreview {
    NSMutableArray<NSDictionary *> *spots = [NSMutableArray array];
    CGFloat dimAlpha = 0.55;
    NSMutableArray *all = [self.elements mutableCopy];
    if (includePreview && self.previewElement) [all addObject:self.previewElement];
    for (NSDictionary *el in all) {
        if ([el[@"type"] integerValue] == TMToolSpotlight) {
            [spots addObject:el];
            if (el[@"dimAlpha"]) {
                dimAlpha = [el[@"dimAlpha"] doubleValue];
            } else {
                CGFloat alphas[] = {0.38, 0.55, 0.72};
                dimAlpha = alphas[MAX(0, MIN(2, [el[@"level"] integerValue]))];
            }
        }
    }
    if (!spots.count) return;
    CGFloat minDim = [self minImageDim];
    UIBezierPath *path = [UIBezierPath bezierPathWithRect:CGRectMake(0, 0, size.width, size.height)];
    for (NSDictionary *el in spots) {
        CGRect rect = [el[@"rect"] CGRectValue];
        [path appendPath:[UIBezierPath bezierPathWithRoundedRect:rect
                                                      cornerRadius:minDim * 0.016]];
    }
    path.usesEvenOddFillRule = YES;
    [[UIColor colorWithWhite:0.0 alpha:dimAlpha] setFill];
    [path fill];
}

- (void)drawSceneInContext:(CGContextRef)ctx size:(CGSize)size
                 excluding:(NSInteger)excluded
              excludeSpots:(BOOL)excludeSpots
            includePreview:(BOOL)includePreview {
    if (!self.image) return;
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)self.elements.count; i++) {
        if (i == excluded) continue;
        [all addObject:self.elements[i]];
    }
    if (includePreview && self.previewElement) [all addObject:self.previewElement];

    // 1. Blur regions
    for (NSDictionary *el in all) {
        if ([el[@"type"] integerValue] == TMToolBlur) {
            [self drawElement:el inContext:ctx size:size];
        }
    }

    // 2. Spotlight dim
    if (!excludeSpots) {
        [self drawSpotlightDimInContext:ctx size:size includePreview:includePreview];
    }

    // 3. Highlight marks, merged into runs per line
    NSArray<NSNumber *> *sorted = [[self.marks allKeys]
        sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            return [a compare:b];
        }];
    NSUInteger idx = 0;
    while (idx < sorted.count) {
        NSUInteger start = sorted[idx].unsignedIntegerValue;
        NSDictionary *style = self.marks[sorted[idx]];
        if (start >= self.chars.count) { idx++; continue; }
        CGRect run = [self.chars[start][@"rect"] CGRectValue];
        NSInteger line = [self.chars[start][@"line"] integerValue];
        NSUInteger j = idx + 1;
        while (j < sorted.count) {
            NSUInteger cur = sorted[j].unsignedIntegerValue;
            NSDictionary *s2 = self.marks[sorted[j]];
            if (cur >= self.chars.count) break;
            if (![s2[@"mode"] isEqual:style[@"mode"]] ||
                ![s2[@"rgba"] isEqual:style[@"rgba"]] ||
                ![s2[@"alpha"] isEqual:style[@"alpha"]]) break;
            if ([self.chars[cur][@"line"] integerValue] != line) break;
            CGRect r = [self.chars[cur][@"rect"] CGRectValue];
            CGFloat gap = r.origin.x - CGRectGetMaxX(run);
            if (gap > run.size.height * 1.2) break;
            run = CGRectUnion(run, r);
            j++;
        }
        CGFloat h = run.size.height;
        // OCR boxes pad mostly below the glyphs: keep the top covered,
        // trim the bottom so adjacent lines' bars never overlap.
        CGRect draw = CGRectMake(run.origin.x - h * 0.08, run.origin.y + h * 0.01,
                                 run.size.width + h * 0.16, h * 0.84);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:draw cornerRadius:h * 0.18];
        if ([style[@"mode"] integerValue] == 1) {
            [[UIColor colorWithWhite:0.08 alpha:1.0] setFill];
        } else {
            CGFloat alpha = style[@"alpha"] ? [style[@"alpha"] doubleValue] : 0.45;
            [[TMColorFromRGBA(style[@"rgba"]) colorWithAlphaComponent:alpha] setFill];
        }
        [path fill];
        idx = j;
    }

    // 4. Rects, arrows, texts
    for (NSDictionary *el in all) {
        TMTool type = (TMTool)[el[@"type"] integerValue];
        if (type == TMToolRect || type == TMToolArrow || type == TMToolText || type == TMToolNumber) {
            [self drawElement:el inContext:ctx size:size];
        }
    }
}

- (void)drawSelectionInContext:(CGContextRef)ctx {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.elements.count) return;
    NSDictionary *el = self.elements[self.selectedIndex];
    TMTool type = (TMTool)[el[@"type"] integerValue];
    if (type != TMToolRect && type != TMToolArrow && type != TMToolText) return;
    CGRect bounds;
    if (type == TMToolText) {
        bounds = [self textRectForElement:el];
    } else if (type == TMToolArrow) {
        CGPoint from = [el[@"from"] CGPointValue];
        CGPoint to = [el[@"to"] CGPointValue];
        bounds = CGRectMake(MIN(from.x, to.x), MIN(from.y, to.y),
                            fabs(to.x - from.x), fabs(to.y - from.y));
    } else {
        bounds = [el[@"rect"] CGRectValue];
    }
    CGFloat zoom = MAX(self.scrollView.zoomScale, 0.01);
    CGFloat pad = 10.0 / zoom;
    CGRect rect = CGRectInset(bounds, -pad, -pad);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:pad * 0.8];
    path.lineWidth = 1.6 / zoom;
    CGFloat dashes[] = {6.0 / zoom, 4.0 / zoom};
    [path setLineDash:dashes count:2 phase:0];
    [[UIColor colorWithWhite:0 alpha:0.55] setStroke];
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, 1.2 / zoom);
    [path stroke];
    CGContextRestoreGState(ctx);
    [[UIColor whiteColor] setStroke];
    [path stroke];
}

// During a drag, the static scene is cached once and only the moving /
// preview element is drawn live — full-scene redraw per touch move was
// the spotlight lag.
- (void)ensureSceneCache {
    [self ensureSceneCacheExcluding:self.movingIndex];
}

- (void)ensureSceneCacheExcluding:(NSInteger)excluded {
    if (!self.cacheDirty && self.sceneCache &&
        self.cacheExcludedIndex == excluded) return;
    CGSize size = self.contentView.bounds.size;
    if (size.width < 1 || size.height < 1) return;
    CGFloat cacheScale = MIN(1.0, self.overlay.contentScaleFactor);
    UIGraphicsBeginImageContextWithOptions(size, NO, cacheScale);
    [self drawSceneInContext:UIGraphicsGetCurrentContext() size:size
                   excluding:excluded
                excludeSpots:(self.tool == TMToolSpotlight)
              includePreview:NO];
    self.sceneCache = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    self.cacheDirty = NO;
    self.cacheExcludedIndex = excluded;
}

- (void)drawOverlayInContext:(CGContextRef)ctx size:(CGSize)size {
    if (!self.image) return;
    // v5.51: slider preview reuses the drag path — cached static
    // scene (selected element excluded) + the element drawn live,
    // clipped by UIKit to the invalidated dirty rect.
    if ((self.sliderPreview || self.dragPreview) && self.selectedIndex >= 0 &&
        self.selectedIndex < (NSInteger)self.elements.count) {
        [self ensureSceneCacheExcluding:self.selectedIndex];
        [self.sceneCache drawInRect:CGRectMake(0, 0, size.width, size.height)];
        if (self.tool == TMToolSpotlight) {
            // Scene cache excludes spots; draw the dim live so a
            // spotlight corner drag keeps its dim (v5.52).
            [self drawSpotlightDimInContext:ctx size:size
                             includePreview:NO];
        }
        [self drawElement:self.elements[self.selectedIndex]
                inContext:ctx size:size];
        [self drawEditHandlesInContext:ctx];
        return;
    }
    BOOL dragging = (self.previewElement != nil || self.movingIndex >= 0);
    if (!dragging) {
        [self drawSceneInContext:ctx size:size excluding:-1
                    excludeSpots:NO includePreview:NO];
        [self drawEditHandlesInContext:ctx];
        return;
    }
    BOOL excludeSpots = (self.tool == TMToolSpotlight);
    [self ensureSceneCache];
    [self.sceneCache drawInRect:CGRectMake(0, 0, size.width, size.height)];
    if (excludeSpots) {
        [self drawSpotlightDimInContext:ctx size:size includePreview:YES];
    } else if (self.previewElement) {
        [self drawElement:self.previewElement inContext:ctx size:size];
    } else if (self.movingIndex >= 0) {
        [self drawElement:self.elements[self.movingIndex] inContext:ctx size:size];
    }
    [self drawEditHandlesInContext:ctx]; // v5.26: dots above the element
}

// Blue dots on the selected element: corners / endpoints you can drag.
- (void)drawEditHandlesInContext:(CGContextRef)ctx {
    if (self.selectedIndex < 0 || self.selectedIndex >= (NSInteger)self.elements.count) return;
    if (!self.optionsOpen && self.movingIndex < 0) return;
    NSDictionary *el = self.elements[self.selectedIndex];
    TMTool type = (TMTool)[el[@"type"] integerValue];
    NSMutableArray<NSValue *> *points = [NSMutableArray array];
    if (type == TMToolRect || type == TMToolBlur || type == TMToolSpotlight) {
        CGRect r = [el[@"rect"] CGRectValue];
        [points addObject:[NSValue valueWithCGPoint:r.origin]];
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), r.origin.y)]];
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(r.origin.x, CGRectGetMaxY(r))]];
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))]];
    } else if (type == TMToolArrow) {
        [points addObject:el[@"from"]];
        [points addObject:el[@"to"]];
    } else if (type == TMToolText) {
        CGRect r = [self textRectForElement:el];
        [points addObject:[NSValue valueWithCGPoint:r.origin]];
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), r.origin.y)]];
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(r.origin.x, CGRectGetMaxY(r))]];
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))]];
    }
    CGFloat radius = MAX(6.0, [self hitThreshold] * 0.32);
    for (NSValue *value in points) {
        CGPoint p = [value CGPointValue];
        CGRect dot = CGRectMake(p.x - radius, p.y - radius, radius * 2, radius * 2);
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, radius * 0.15), radius * 0.4,
                                    [UIColor colorWithWhite:0 alpha:0.35].CGColor);
        [[UIColor whiteColor] setFill];
        CGContextFillEllipseInRect(ctx, dot);
        CGContextRestoreGState(ctx);
        [[UIColor systemBlueColor] setStroke];
        CGContextSetLineWidth(ctx, MAX(2.0, radius * 0.32));
        CGContextStrokeEllipseInRect(ctx, CGRectInset(dot, radius * 0.16, radius * 0.16));
    }
}

#pragma mark - v5.54 crop mode

// v5.58: crop screen restyled to match the iOS Photos crop
// screen: black background, native top/bottom UIToolbars and a
// native UISegmentedControl for ratios. (Apple does not expose
// the Photos crop editor to third-party apps; the only native
// crop is UIImagePickerController allowsEditing, which forces
// re-picking a square and cannot carry marks -- not usable.)
- (void)buildCropUI {
    self.cropView = [[UIView alloc] init];
    self.cropView.backgroundColor = [UIColor blackColor];
    self.cropView.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.cropView.hidden = YES;
    [self.view addSubview:self.cropView];

    self.cropImageView = [[UIImageView alloc] init];
    self.cropImageView.contentMode = UIViewContentModeScaleToFill;
    [self.cropView addSubview:self.cropImageView];

    self.cropOverlay = [[TMCropView alloc] init];
    self.cropOverlay.backgroundColor = [UIColor clearColor];
    self.cropOverlay.opaque = NO;
    [self.cropView addSubview:self.cropOverlay];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(cropPan:)];
    pan.maximumNumberOfTouches = 1;
    [self.cropOverlay addGestureRecognizer:pan];

    // Top native toolbar: cancel / reset / done (done semibold,
    // no filled background -- Photos style on black).
    self.cropTopToolbar = [[UIToolbar alloc] init];
    self.cropTopToolbar.tintColor = [UIColor whiteColor];
    [self.cropTopToolbar setBackgroundImage:[[UIImage alloc] init]
                         forToolbarPosition:UIBarPositionAny
                                 barMetrics:UIBarMetricsDefault];
    [self.cropTopToolbar setShadowImage:[[UIImage alloc] init]
                     forToolbarPosition:UIBarPositionAny];
    UIBarButtonItem *cancel = [[UIBarButtonItem alloc]
        initWithTitle:@"取消" style:UIBarButtonItemStylePlain
               target:self action:@selector(cropCancelTapped)];
    UIBarButtonItem *reset = [[UIBarButtonItem alloc]
        initWithTitle:@"复位" style:UIBarButtonItemStylePlain
               target:self action:@selector(cropResetTapped)];
    reset.tintColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    UIBarButtonItem *done = [[UIBarButtonItem alloc]
        initWithTitle:@"完成" style:UIBarButtonItemStyleDone
               target:self action:@selector(cropDoneTapped)];
    [done setTitleTextAttributes:@{
        NSFontAttributeName:
            [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor whiteColor],
    } forState:UIControlStateNormal];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    self.cropTopToolbar.items = @[cancel, flex, reset, flex, done];
    [self.cropView addSubview:self.cropTopToolbar];

    // Bottom native toolbar carrying the ratio segmented control.
    self.cropBottomToolbar = [[UIToolbar alloc] init];
    self.cropBottomToolbar.tintColor = [UIColor whiteColor];
    [self.cropBottomToolbar setBackgroundImage:[[UIImage alloc] init]
                            forToolbarPosition:UIBarPositionAny
                                    barMetrics:UIBarMetricsDefault];
    [self.cropBottomToolbar setShadowImage:[[UIImage alloc] init]
                        forToolbarPosition:UIBarPositionAny];
    self.cropRatioControl = [[UISegmentedControl alloc]
        initWithItems:@[@"自由", @"原图", @"1:1", @"3:4",
                        @"4:5", @"9:16", @"16:9"]];
    self.cropRatioControl.selectedSegmentIndex = 0;
    [self.cropRatioControl addTarget:self
                              action:@selector(cropRatioChanged:)
                    forControlEvents:UIControlEventValueChanged];
    UIBarButtonItem *ratioItem = [[UIBarButtonItem alloc]
        initWithCustomView:self.cropRatioControl];
    UIBarButtonItem *flexL = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    UIBarButtonItem *flexR = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                             target:nil action:nil];
    self.cropBottomToolbar.items = @[flexL, ratioItem, flexR];
    [self.cropView addSubview:self.cropBottomToolbar];

    self.cropRectNorm = CGRectMake(0, 0, 1, 1);
    self.cropRatioIndex = 0;
    self.cropAspect = 0;
}

// v5.58: downsampled crop preview (longest edge ~1600px).
// Rendering the full-resolution scene here was the big-photo
// crash: a 48MP image plus scene cache blew the memory limit
// before the crop screen even appeared. Marks are drawn under a
// scaled CTM so they land proportionally; normalized crop
// coordinates are unaffected.
- (UIImage *)cropPreviewImage {
    if (!self.image) return nil;
    CGSize pixelSize = self.contentView.bounds.size;
    if (pixelSize.width <= 0 || pixelSize.height <= 0) return nil;
    CGFloat longest = MAX(pixelSize.width, pixelSize.height);
    CGFloat scale = MIN(1.0, 1600.0 / longest);
    CGSize out = CGSizeMake(MAX(1, llround(pixelSize.width * scale)),
                            MAX(1, llround(pixelSize.height * scale)));
    UIGraphicsBeginImageContextWithOptions(out, YES, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextScaleCTM(ctx, out.width / pixelSize.width,
                      out.height / pixelSize.height);
    [self.image drawInRect:CGRectMake(0, 0, pixelSize.width,
                                      pixelSize.height)];
    [self drawSceneInContext:ctx size:pixelSize
                   excluding:-1 excludeSpots:NO includePreview:NO];
    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return result;
}

// v5.58: make the coordinate space match the CGImage's real
// pixels. contentView bounds and CGImage size should agree, but
// if they ever drift (scale/orientation edge cases) every crop
// conversion after this point would be silently wrong.
- (void)tmSyncCoordinateSpaceToCGImage {
    CGImageRef cg = self.image.CGImage;
    if (!cg) return;
    CGSize cgSize = CGSizeMake(CGImageGetWidth(cg), CGImageGetHeight(cg));
    CGSize cur = self.contentView.bounds.size;
    if (cgSize.width <= 0 || cgSize.height <= 0 ||
        cur.width <= 0 || cur.height <= 0) return;
    if (fabs(cgSize.width - cur.width) < 0.5 &&
        fabs(cgSize.height - cur.height) < 0.5) return;
    CGFloat sx = cgSize.width / cur.width;
    CGFloat sy = cgSize.height / cur.height;
    for (NSMutableDictionary *el in self.elements) {
        if (![el isKindOfClass:[NSMutableDictionary class]]) continue;
        if (el[@"rect"]) {
            CGRect r = [el[@"rect"] CGRectValue];
            el[@"rect"] = [NSValue valueWithCGRect:CGRectMake(
                r.origin.x * sx, r.origin.y * sy,
                r.size.width * sx, r.size.height * sy)];
        }
        for (NSString *key in @[@"center", @"from", @"to"]) {
            if (el[key]) {
                CGPoint pt = [el[key] CGPointValue];
                el[key] = [NSValue valueWithCGPoint:
                    CGPointMake(pt.x * sx, pt.y * sy)];
            }
        }
    }
    NSMutableArray *chars = [NSMutableArray array];
    for (NSDictionary *ch in self.chars) {
        CGRect r = [ch[@"rect"] CGRectValue];
        [chars addObject:@{
            @"rect": [NSValue valueWithCGRect:CGRectMake(
                r.origin.x * sx, r.origin.y * sy,
                r.size.width * sx, r.size.height * sy)],
            @"line": ch[@"line"] ?: @0,
        }];
    }
    self.chars = chars;
    [self tmSetContentPixelSize:cgSize]; // v5.60
    self.needsFit = YES; // zoom was reset; refit on crop exit
    self.cacheDirty = YES;
    self.sceneCache = nil;
}

- (void)enterCropMode {
    if (self.cropActive) return;
    if (!self.image || !self.image.CGImage) {
        [self tmShowStatus:@"先选一张图片再裁切"];
        return;
    }
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    [self.editContentField resignFirstResponder];
    if (self.optionsOpen) [self hideOptionsPanel];
    [self tmSyncCoordinateSpaceToCGImage];
    // Show the image with marks baked in (downsampled), so what
    // you frame is what you keep.
    self.cropImageView.image = [self cropPreviewImage] ?: self.image;
    self.cropAspect = 0; // free crop is the default
    self.cropRatioIndex = 0;
    self.cropRectNorm = CGRectMake(0, 0, 1, 1);
    self.cropDragMode = 0;
    self.cropActive = YES;
    self.cropView.hidden = NO;
    self.cropView.userInteractionEnabled = YES;
    self.cropView.alpha = 1;
    [self.view bringSubviewToFront:self.cropView];
    [self setNeedsStatusBarAppearanceUpdate];
    [self syncCropRatioUI];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    // Photos-style spring in: image+frame together (toolbars are
    // native glass -- never animate their alpha/scale).
    if (![self tmReduceMotion]) {
        self.cropImageView.alpha = 0;
        self.cropOverlay.alpha = 0;
        self.cropImageView.transform =
            CGAffineTransformMakeScale(0.96, 0.96);
        self.cropOverlay.transform =
            CGAffineTransformMakeScale(0.96, 0.96);
        [UIView animateWithDuration:0.45 delay:0
             usingSpringWithDamping:0.85 initialSpringVelocity:0
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self.cropImageView.alpha = 1;
            self.cropOverlay.alpha = 1;
            self.cropImageView.transform = CGAffineTransformIdentity;
            self.cropOverlay.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)exitCropMode {
    [self tmStopCropAnim:NO];
    self.cropActive = NO;
    self.cropDragMode = 0;
    // v5.59: hide the crop layer immediately. The v5.58 fade-out
    // left a full-screen view over the canvas during (and, if the
    // animation was interrupted, after) the transition, swallowing
    // drag touches -- highlight/blur appeared dead after cropping.
    self.cropView.hidden = YES;
    self.cropView.userInteractionEnabled = NO;
    self.cropView.alpha = 1;
    self.cropImageView.alpha = 1;
    self.cropOverlay.alpha = 1;
    self.cropImageView.transform = CGAffineTransformIdentity;
    self.cropOverlay.transform = CGAffineTransformIdentity;
    self.cropImageView.image = nil; // free the preview bitmap
    [self setNeedsStatusBarAppearanceUpdate];
    // Restore canvas interaction state unconditionally.
    self.scrollView.userInteractionEnabled = YES;
    self.overlay.userInteractionEnabled = YES;
    self.scrollView.panGestureRecognizer.enabled = YES;
    self.suppressTouchEnd = NO;
    self.previewElement = nil;
    self.movingIndex = -1;
    self.strokeSnapshotActive = NO;
    self.strokeMarksSnapshot = nil;
    [self.view bringSubviewToFront:self.topToolbar];
    [self.view bringSubviewToFront:self.toolTabBar];
    [self.view bringSubviewToFront:self.actionGlassContainer];
    // v5.60: if coordinate sync reset the zoom, refit now so a
    // cancelled crop doesn't leave the canvas at zoom 1.
    if (self.needsFit) {
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    }
    [self refreshToolUI];
}

- (CGRect)tmCropDisplayRect {
    CGRect img = self.cropImageRect;
    CGRect n = self.cropRectNorm;
    return CGRectMake(img.origin.x + n.origin.x * img.size.width,
                      img.origin.y + n.origin.y * img.size.height,
                      n.size.width * img.size.width,
                      n.size.height * img.size.height);
}

// Clamp a display rect into the image rect (min edge 44pt where the
// image allows) and store it back as normalized coordinates.
- (void)tmSetCropDisplayRect:(CGRect)r {
    CGRect img = self.cropImageRect;
    if (CGRectIsEmpty(img)) return;
    CGFloat minW = MIN(14.0, img.size.width);
    CGFloat minH = MIN(14.0, img.size.height);
    if (self.cropAspect > 0) {
        // Ratio-linked clamp: never break the locked ratio.
        CGFloat w = MAX(MAX(minW, minH * self.cropAspect),
                        MIN(img.size.width, r.size.width));
        CGFloat h = w / self.cropAspect;
        if (h > img.size.height) {
            h = img.size.height;
            w = h * self.cropAspect;
        }
        r.size = CGSizeMake(w, h);
    } else {
        r.size.width = MAX(minW, MIN(img.size.width, r.size.width));
        r.size.height = MAX(minH, MIN(img.size.height, r.size.height));
    }
    r.origin.x = MAX(img.origin.x,
                     MIN(CGRectGetMaxX(img) - r.size.width, r.origin.x));
    r.origin.y = MAX(img.origin.y,
                     MIN(CGRectGetMaxY(img) - r.size.height, r.origin.y));
    self.cropRectNorm = CGRectMake(
        (r.origin.x - img.origin.x) / img.size.width,
        (r.origin.y - img.origin.y) / img.size.height,
        r.size.width / img.size.width,
        r.size.height / img.size.height);
    self.cropOverlay.imageRect = img;
    self.cropOverlay.cropRect = r;
    [self.cropOverlay setNeedsDisplay];
}

- (void)layoutCropUI {
    if (!self.cropView) return;
    CGRect b = self.view.bounds;
    if (!CGSizeEqualToSize(b.size, self.cropView.bounds.size) &&
        self.cropView.bounds.size.width > 0) {
        [self tmStopCropAnim:NO];
        self.cropDragMode = 0;
    }
    UIEdgeInsets safe = self.view.safeAreaInsets;
    self.cropView.frame = b;
    CGFloat topY = safe.top + 2;
    self.cropTopToolbar.frame =
        CGRectMake(8, topY, MAX(0, b.size.width - 16), 52);
    CGFloat bottomH = 62;
    CGFloat bottomY = b.size.height - safe.bottom - 10 - bottomH;
    self.cropBottomToolbar.frame =
        CGRectMake(8, bottomY, MAX(0, b.size.width - 16), bottomH);
    self.cropRatioControl.frame =
        CGRectMake(0, 0, MAX(0, b.size.width - 32), 40);
    // Image fits between the native toolbars. The crop rect is
    // stored normalized, so rotation/resize just re-derives the
    // display rect -- the framing survives.
    CGFloat availTop = topY + 60;
    CGFloat availBottom = bottomY - 16;
    CGRect avail = CGRectMake(20, availTop, MAX(0, b.size.width - 40),
                              MAX(0, availBottom - availTop));
    CGSize pixelSize = self.contentView.bounds.size;
    if (pixelSize.width <= 0 || pixelSize.height <= 0 ||
        avail.size.width <= 0 || avail.size.height <= 0) return;
    CGFloat scale = MIN(avail.size.width / pixelSize.width,
                        avail.size.height / pixelSize.height);
    CGSize fit = CGSizeMake(pixelSize.width * scale,
                            pixelSize.height * scale);
    self.cropImageRect = CGRectMake(
        avail.origin.x + (avail.size.width - fit.width) / 2,
        avail.origin.y + (avail.size.height - fit.height) / 2,
        fit.width, fit.height);
    self.cropImageView.frame = self.cropImageRect;
    self.cropOverlay.frame = b;
    [self tmSetCropDisplayRect:[self tmCropDisplayRect]];
}

- (void)syncCropRatioUI {
    if (self.cropRatioControl &&
        self.cropRatioControl.selectedSegmentIndex != self.cropRatioIndex) {
        self.cropRatioControl.selectedSegmentIndex = self.cropRatioIndex;
    }
}

- (void)tmStopCropAnim:(BOOL)snapToTarget {
    if (self.cropAnimLink) {
        [self.cropAnimLink invalidate];
        self.cropAnimLink = nil;
        if (snapToTarget && self.cropActive)
            [self tmSetCropDisplayRect:self.cropAnimTargetRect];
    }
}

- (void)cropRatioChanged:(UISegmentedControl *)sender {
    if (!self.cropActive) return;
    [self tmStopCropAnim:NO];
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    self.cropRatioIndex = sender.selectedSegmentIndex;
    CGSize pixelSize = self.contentView.bounds.size;
    NSArray<NSNumber *> *aspects = @[
        @0, // 自由
        @(pixelSize.height > 0 ? pixelSize.width / pixelSize.height : 0),
        @1.0, @(3.0 / 4.0), @(4.0 / 5.0), @(9.0 / 16.0), @(16.0 / 9.0),
    ];
    if (self.cropRatioIndex < 0 ||
        self.cropRatioIndex >= (NSInteger)aspects.count) return;
    self.cropAspect = aspects[self.cropRatioIndex].doubleValue;
    if (self.cropAspect <= 0) return; // free: keep current frame
    // v5.65 (user): selecting a ratio puts the frame at the
    // largest size that ratio allows inside the image, centred
    // on the image -- one pair of edges flush with the image.
    // Spring to it like Photos via the display-link morph below.
    CGRect img = self.cropImageRect;
    CGRect r = [self tmCropDisplayRect];
    CGFloat w = img.size.width;
    CGFloat h = w / self.cropAspect;
    if (h > img.size.height) { h = img.size.height; w = h * self.cropAspect; }
    CGRect target = CGRectMake(CGRectGetMidX(img) - w / 2,
                               CGRectGetMidY(img) - h / 2, w, h);
    if ([self tmReduceMotion]) {
        [self tmSetCropDisplayRect:target];
        return;
    }
    self.cropAnimTargetRect = target;
    // v5.66: animation state lives in properties. It used to ride
    // on the display link via associated objects keyed by
    // function-local `static char`s -- but cropRatioChanged: and
    // tmCropFrameAnimTick: each declared their own, at different
    // addresses, so the tick always read nil: from=to=zero rect,
    // start=0, t=1, and the frame collapsed to the 14pt minimum
    // at the image's top-left instead of morphing to the target.
    self.cropAnimFromRect = r;
    self.cropAnimToRect = target;
    self.cropAnimStartTime = CACurrentMediaTime();
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self
        selector:@selector(tmCropFrameAnimTick:)];
    self.cropAnimLink = link;
    [link addToRunLoop:[NSRunLoop mainRunLoop]
               forMode:NSRunLoopCommonModes];
}

- (void)tmCropFrameAnimTick:(CADisplayLink *)link {
    if (!self.cropActive || link != self.cropAnimLink) {
        [link invalidate];
        return;
    }
    CGRect from = self.cropAnimFromRect;
    CGRect to = self.cropAnimToRect;
    NSTimeInterval start = self.cropAnimStartTime;
    CGFloat t = MIN(1.0, (CACurrentMediaTime() - start) / 0.35);
    // ease-out cubic, system-spring feel without overshoot on a
    // frame the user is about to drag.
    CGFloat e = 1.0 - pow(1.0 - t, 3);
    CGRect r = CGRectMake(
        from.origin.x + (to.origin.x - from.origin.x) * e,
        from.origin.y + (to.origin.y - from.origin.y) * e,
        from.size.width + (to.size.width - from.size.width) * e,
        from.size.height + (to.size.height - from.size.height) * e);
    [self tmSetCropDisplayRect:r];
    if (t >= 1.0) {
        [link invalidate];
        if (self.cropAnimLink == link) self.cropAnimLink = nil;
    }
}

- (void)cropResetTapped {
    if (!self.cropActive) return;
    [self tmStopCropAnim:NO];
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    self.cropAspect = 0;
    self.cropRatioIndex = 0;
    self.cropRectNorm = CGRectMake(0, 0, 1, 1);
    [self syncCropRatioUI];
    [self tmSetCropDisplayRect:self.cropImageRect];
}

- (void)cropCancelTapped {
    [self exitCropMode];
}

// Drag modes: 1 move, 2 TL, 3 TR, 4 BL, 5 BR, 6 left, 7 right,
// 8 top, 9 bottom. Handle grab zones are 48x48pt.
- (void)cropPan:(UIPanGestureRecognizer *)pan {
    if (!self.cropActive) return;
    CGPoint point = [pan locationInView:self.cropOverlay];
    CGRect img = self.cropImageRect;
    if (pan.state == UIGestureRecognizerStateBegan) {
        [self tmStopCropAnim:NO];
        // Pan Began fires after ~10pt of travel; recover touch-down.
        CGPoint translation = [pan translationInView:self.cropOverlay];
        point = CGPointMake(point.x - translation.x,
                            point.y - translation.y);
        CGRect r = [self tmCropDisplayRect];
        self.cropDragStartPoint = point;
        self.cropDragStartRect = r;
        self.cropDragMode = 0;
        self.cropDragGrabOffset = CGPointZero;
        struct { NSInteger mode; CGPoint c; } handles[] = {
            {2, r.origin},
            {3, CGPointMake(CGRectGetMaxX(r), r.origin.y)},
            {4, CGPointMake(r.origin.x, CGRectGetMaxY(r))},
            {5, CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))},
            {6, CGPointMake(r.origin.x, CGRectGetMidY(r))},
            {7, CGPointMake(CGRectGetMaxX(r), CGRectGetMidY(r))},
            {8, CGPointMake(CGRectGetMidX(r), r.origin.y)},
            {9, CGPointMake(CGRectGetMidX(r), CGRectGetMaxY(r))},
        };
        // Interior (away from edges) always moves, even small frames.
        CGRect interior = CGRectInset(r, 16, 16);
        if (interior.size.width > 0 && interior.size.height > 0 &&
            CGRectContainsPoint(interior, point)) {
            self.cropDragMode = 1;
            return;
        }
        CGFloat bestDist = CGFLOAT_MAX;
        for (NSInteger i = 0; i < 8; i++) {
            CGFloat d = hypot(point.x - handles[i].c.x,
                              point.y - handles[i].c.y);
            if (d <= 28 && d < bestDist) {
                bestDist = d;
                self.cropDragMode = handles[i].mode;
                self.cropDragGrabOffset =
                    CGPointMake(point.x - handles[i].c.x,
                                point.y - handles[i].c.y);
            }
        }
        if (self.cropDragMode == 0 && CGRectContainsPoint(r, point)) {
            self.cropDragMode = 1;
        }
        return;
    }
    if (pan.state != UIGestureRecognizerStateChanged) {
        if (pan.state == UIGestureRecognizerStateEnded ||
            pan.state == UIGestureRecognizerStateCancelled) {
            self.cropDragMode = 0;
        }
        return;
    }
    if (self.cropDragMode == 0) return;
    CGRect start = self.cropDragStartRect;
    CGFloat dx = point.x - self.cropDragStartPoint.x;
    CGFloat dy = point.y - self.cropDragStartPoint.y;
    // Effective handle point (no grab-offset jump in ratio mode).
    point = CGPointMake(point.x - self.cropDragGrabOffset.x,
                        point.y - self.cropDragGrabOffset.y);
    CGFloat minEdge = 14.0;
    CGRect r = start;
    if (self.cropDragMode == 1) {
        r.origin.x += dx;
        r.origin.y += dy;
        [self tmSetCropDisplayRect:r];
        return;
    }
    if (self.cropAspect > 0) {
        CGFloat aspect = self.cropAspect;
        if (self.cropDragMode >= 2 && self.cropDragMode <= 5) {
            // Corner: opposite corner anchors, ratio locked.
            BOOL left = (self.cropDragMode == 2 || self.cropDragMode == 4);
            BOOL top = (self.cropDragMode == 2 || self.cropDragMode == 3);
            CGPoint anchor = CGPointMake(
                left ? CGRectGetMaxX(start) : start.origin.x,
                top ? CGRectGetMaxY(start) : start.origin.y);
            CGFloat availW = left ? anchor.x - img.origin.x
                                  : CGRectGetMaxX(img) - anchor.x;
            CGFloat availH = top ? anchor.y - img.origin.y
                                 : CGRectGetMaxY(img) - anchor.y;
            CGFloat relX = left ? anchor.x - point.x : point.x - anchor.x;
            CGFloat relY = top ? anchor.y - point.y : point.y - anchor.y;
            CGFloat wantW = MAX(relX, relY * aspect);
            CGFloat maxW = MIN(availW, availH * aspect);
            CGFloat minW = MIN(maxW, MAX(minEdge, minEdge * aspect));
            CGFloat w = MAX(minW, MIN(maxW, wantW));
            CGFloat h = w / aspect;
            r = CGRectMake(left ? anchor.x - w : anchor.x,
                           top ? anchor.y - h : anchor.y, w, h);
        } else if (self.cropDragMode == 6 || self.cropDragMode == 7) {
            BOOL left = (self.cropDragMode == 6);
            CGFloat anchorX = left ? CGRectGetMaxX(start) : start.origin.x;
            CGFloat availW = left ? anchorX - img.origin.x
                                  : CGRectGetMaxX(img) - anchorX;
            CGFloat maxW = MIN(availW, img.size.height * aspect);
            CGFloat minW = MIN(maxW, MAX(minEdge, minEdge * aspect));
            CGFloat rel = left ? anchorX - point.x : point.x - anchorX;
            CGFloat w = MAX(minW, MIN(maxW, rel));
            CGFloat h = w / aspect;
            r = CGRectMake(left ? anchorX - w : anchorX,
                           CGRectGetMidY(start) - h / 2, w, h);
        } else { // top / bottom edge
            BOOL top = (self.cropDragMode == 8);
            CGFloat anchorY = top ? CGRectGetMaxY(start) : start.origin.y;
            CGFloat availH = top ? anchorY - img.origin.y
                                 : CGRectGetMaxY(img) - anchorY;
            CGFloat maxH = MIN(availH, img.size.width / aspect);
            CGFloat minH = MIN(maxH, MAX(minEdge, minEdge / aspect));
            CGFloat rel = top ? anchorY - point.y : point.y - anchorY;
            CGFloat h = MAX(minH, MIN(maxH, rel));
            CGFloat w = h * aspect;
            r = CGRectMake(CGRectGetMidX(start) - w / 2,
                           top ? anchorY - h : anchorY, w, h);
        }
        [self tmSetCropDisplayRect:r];
        return;
    }
    // Free crop: move the dragged edge(s), clamp to the image and
    // keep at least minEdge between opposite edges.
    CGFloat x0 = start.origin.x, y0 = start.origin.y;
    CGFloat x1 = CGRectGetMaxX(start), y1 = CGRectGetMaxY(start);
    if (self.cropDragMode == 2 || self.cropDragMode == 4 ||
        self.cropDragMode == 6) {
        x0 = MAX(img.origin.x, MIN(x1 - minEdge, x0 + dx));
    }
    if (self.cropDragMode == 3 || self.cropDragMode == 5 ||
        self.cropDragMode == 7) {
        x1 = MIN(CGRectGetMaxX(img), MAX(x0 + minEdge, x1 + dx));
    }
    if (self.cropDragMode == 2 || self.cropDragMode == 3 ||
        self.cropDragMode == 8) {
        y0 = MAX(img.origin.y, MIN(y1 - minEdge, y0 + dy));
    }
    if (self.cropDragMode == 4 || self.cropDragMode == 5 ||
        self.cropDragMode == 9) {
        y1 = MIN(CGRectGetMaxY(img), MAX(y0 + minEdge, y1 + dy));
    }
    [self tmSetCropDisplayRect:CGRectMake(x0, y0, x1 - x0, y1 - y0)];
}

// Raw geometry bounds (no hit-test padding) for crop culling.
- (CGRect)tmRawBoundsOfElement:(NSDictionary *)el {
    TMTool type = (TMTool)[el[@"type"] integerValue];
    if (type == TMToolText) return [self textRectForElement:el];
    if (type == TMToolNumber) {
        CGPoint center = [el[@"center"] CGPointValue];
        CGFloat radius = [self minImageDim] * 0.026 * [self scaleOfElement:el];
        return CGRectMake(center.x - radius, center.y - radius,
                          radius * 2, radius * 2);
    }
    if (type == TMToolArrow) {
        CGPoint from = [el[@"from"] CGPointValue];
        CGPoint to = [el[@"to"] CGPointValue];
        CGFloat pad = MAX([self lineWidthForElement:el] * 2.2,
                          [self minImageDim] * 0.03);
        return CGRectInset(CGRectMake(MIN(from.x, to.x), MIN(from.y, to.y),
                          MAX(1.0, fabs(to.x - from.x)),
                          MAX(1.0, fabs(to.y - from.y))), -pad, -pad);
    }
    CGRect r = [el[@"rect"] CGRectValue];
    CGFloat pad = [self lineWidthForElement:el] / 2;
    return CGRectInset(r, -pad, -pad);
}

- (void)cropDoneTapped {
    if (!self.cropActive || !self.image.CGImage) {
        [self exitCropMode];
        return;
    }
    [self tmStopCropAnim:YES]; // land on selected ratio, not mid-frame
    [self tmSyncCoordinateSpaceToCGImage];
    // Pixel rect from normalized selection x CGImage pixels.
    // All four edges use the same llround rule, then intersect
    // with the real image bounds -- the cropped pixels are
    // exactly the framed region (1320x2868, middle half:
    // norm (0.25,0.25,0.5,0.5) -> (330,717,660,1434)).
    CGSize pixelSize = CGSizeMake(CGImageGetWidth(self.image.CGImage),
                                  CGImageGetHeight(self.image.CGImage));
    CGRect n = self.cropRectNorm;
    n.origin.x = MAX(0, MIN(1, n.origin.x));
    n.origin.y = MAX(0, MIN(1, n.origin.y));
    n.size.width = MAX(0, MIN(1 - n.origin.x, n.size.width));
    n.size.height = MAX(0, MIN(1 - n.origin.y, n.size.height));
    CGFloat x0 = llround(n.origin.x * pixelSize.width);
    CGFloat y0 = llround(n.origin.y * pixelSize.height);
    CGFloat x1 = llround((n.origin.x + n.size.width) * pixelSize.width);
    CGFloat y1 = llround((n.origin.y + n.size.height) * pixelSize.height);
    CGRect pixelRect = CGRectIntersection(
        CGRectMake(x0, y0, x1 - x0, y1 - y0),
        CGRectMake(0, 0, pixelSize.width, pixelSize.height));
    if (CGRectIsNull(pixelRect)) {
        [self exitCropMode];
        return;
    }
    if (pixelRect.size.width < 1) {
        pixelRect.size.width = 1;
        pixelRect.origin.x = MIN(pixelRect.origin.x, pixelSize.width - 1);
    }
    if (pixelRect.size.height < 1) {
        pixelRect.size.height = 1;
        pixelRect.origin.y = MIN(pixelRect.origin.y, pixelSize.height - 1);
    }
    BOOL isFull = (pixelRect.origin.x <= 1 && pixelRect.origin.y <= 1 &&
                   CGRectGetMaxX(pixelRect) >= pixelSize.width - 1 &&
                   CGRectGetMaxY(pixelRect) >= pixelSize.height - 1);
    if (isFull) { // nothing to crop, no undo entry
        [self exitCropMode];
        return;
    }
    CGImageRef croppedRef = CGImageCreateWithImageInRect(self.image.CGImage,
                                                         pixelRect);
    if (!croppedRef) {
        [self exitCropMode];
        return;
    }
    UIImage *cropped = [UIImage imageWithCGImage:croppedRef
                                           scale:self.image.scale
                                     orientation:UIImageOrientationUp];
    CGImageRelease(croppedRef);
    if (!cropped) {
        [self exitCropMode];
        return;
    }

    [self pushUndo]; // snapshot carries pre-crop image + chars
    self.imageGeneration++;
    self.strokeMarksSnapshot = nil;
    self.strokeSnapshotActive = NO;
    CGFloat oldMinDim = [self minImageDim];
    CGFloat newMinDim = MIN(pixelRect.size.width, pixelRect.size.height);
    CGFloat scaleK = newMinDim > 0 ? oldMinDim / newMinDim : 1.0;
    CGPoint origin = pixelRect.origin;

    // Elements: drop fully-outside ones, shift the rest.
    NSMutableArray *kept = [NSMutableArray array];
    for (NSDictionary *rawEl in self.elements) {
        NSMutableDictionary *el = [rawEl isKindOfClass:
            [NSMutableDictionary class]]
            ? (NSMutableDictionary *)rawEl : [rawEl mutableCopy];
        if (!CGRectIntersectsRect([self tmRawBoundsOfElement:el], pixelRect)) {
            continue;
        }
        if (el[@"rect"]) {
            CGRect r = [el[@"rect"] CGRectValue];
            r.origin.x -= origin.x;
            r.origin.y -= origin.y;
            el[@"rect"] = [NSValue valueWithCGRect:r];
        }
        if (el[@"center"]) {
            CGPoint c = [el[@"center"] CGPointValue];
            el[@"center"] = [NSValue valueWithCGPoint:
                CGPointMake(c.x - origin.x, c.y - origin.y)];
        }
        if (el[@"from"]) {
            CGPoint f = [el[@"from"] CGPointValue];
            el[@"from"] = [NSValue valueWithCGPoint:
                CGPointMake(f.x - origin.x, f.y - origin.y)];
        }
        if (el[@"to"]) {
            CGPoint t = [el[@"to"] CGPointValue];
            el[@"to"] = [NSValue valueWithCGPoint:
                CGPointMake(t.x - origin.x, t.y - origin.y)];
        }
        // Element sizes are relative to minImageDim; compensate so
        // text/numbers/line widths keep their pixel size post-crop.
        TMTool elType = (TMTool)[el[@"type"] integerValue];
        if (elType == TMToolRect || elType == TMToolArrow ||
            elType == TMToolText || elType == TMToolNumber) {
            CGFloat cur = el[@"scale"] ? [el[@"scale"] doubleValue] : 1.0;
            el[@"scale"] = @(cur * scaleK);
        }
        [kept addObject:el];
    }
    NSInteger nextNumber = 1;
    for (NSMutableDictionary *el in kept) {
        if ([el[@"type"] integerValue] == TMToolNumber) {
            el[@"number"] = @(nextNumber++);
        }
    }
    self.elements = kept;

    // OCR chars: keep those whose centre survives, shift, and remap
    // highlight marks to the new indices.
    NSMutableArray *newChars = [NSMutableArray array];
    NSMutableDictionary *indexMap = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < self.chars.count; i++) {
        NSDictionary *ch = self.chars[i];
        if (![ch[@"rect"] isKindOfClass:[NSValue class]]) continue;
        CGRect r = [ch[@"rect"] CGRectValue];
        CGPoint center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
        if (!CGRectContainsPoint(pixelRect, center)) continue;
        indexMap[@(i)] = @(newChars.count);
        r.origin.x -= origin.x;
        r.origin.y -= origin.y;
        [newChars addObject:@{@"rect": [NSValue valueWithCGRect:r],
                              @"line": ch[@"line"] ?: @0}];
    }
    NSMutableDictionary *newMarks = [NSMutableDictionary dictionary];
    for (NSNumber *key in self.marks) {
        if (![key isKindOfClass:[NSNumber class]]) continue;
        NSNumber *mapped = indexMap[key];
        if (mapped) newMarks[mapped] = self.marks[key];
    }
    self.chars = newChars;
    self.marks = newMarks;

    // Swap in the cropped image and refit.
    self.image = cropped;
    CGSize newPixelSize = CGSizeMake(
        CGImageGetWidth(self.image.CGImage),
        CGImageGetHeight(self.image.CGImage));
    [self tmSetContentPixelSize:newPixelSize]; // v5.60 root-cause fix
    self.imageView.image = self.image;
    [self.blurCache removeAllObjects];
    [self.textOutlineCache removeAllObjects];
    [self.previewOutlineCache removeAllObjects];
    self.sceneCache = nil;
    self.cacheDirty = YES;
    self.lastDragBounds = CGRectNull;
    self.selectedIndex = -1;
    self.editingMarkStyle = nil;
    self.previewElement = nil;
    self.movingIndex = -1;
    self.fitAllowUpscale = YES; // small crop fills the area
    self.needsFit = YES;
    [self exitCropMode];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self.overlay setNeedsDisplay];
    [self syncUndoVisibility];
    [self syncDeleteVisibility];
    // Blur cache was cleared above; rebuild unconditionally so
    // switching to the blur tool later never finds it empty/stale.
    [self prepareBlurImages];
    // If no OCR chars survived (or OCR had not finished pre-crop),
    // re-recognize on the cropped image or highlight has nothing
    // to paint. Only when no marks depend on the old indices.
    if (self.chars.count == 0 && self.marks.count == 0) {
        self.ocrRunning = NO;
        [self runOCR];
    }
    [[[UINotificationFeedbackGenerator alloc] init]
        notificationOccurred:UINotificationFeedbackTypeSuccess];
}


#pragma mark - Export

- (UIImage *)renderedImage {
    if (!self.image) return nil;
    CGSize pixelSize = self.contentView.bounds.size;
    UIGraphicsBeginImageContextWithOptions(pixelSize, YES, 1.0);
    [self.image drawInRect:CGRectMake(0, 0, pixelSize.width, pixelSize.height)];
    [self drawSceneInContext:UIGraphicsGetCurrentContext() size:pixelSize
                   excluding:-1 excludeSpots:NO includePreview:NO];
    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return result;
}

- (void)saveImage {
    if (self.saveInFlight) return;
    UIImage *result = [self renderedImage];
    if (!result) {
        [self tmShowStatus:@"先选一张图片"];
        return;
    }
    self.saveInFlight = YES;
    self.saveItem.enabled = NO;
    NSInteger token = ++self.saveToken;
    if (self.extensionMode) {
        if (self.onSaveImage) self.onSaveImage(result);
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromImage:result];
    } completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (token != self.saveToken) return;
            self.saveInFlight = NO;
            self.saveItem.enabled = YES;
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
                configurationWithPointSize:17
                                   weight:UIImageSymbolWeightSemibold];
            self.saveItem.image = [UIImage
                systemImageNamed:success ? @"checkmark" : @"xmark"
               withConfiguration:cfg];
            self.saveItem.tintColor = success
                ? [UIColor colorWithRed:0.133 green:0.773 blue:0.369 alpha:1.0]
                : [UIColor systemRedColor];
            [self tmShowStatus:success ? @"已保存到相册"
                                        : @"保存失败，请检查相册权限"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (token != self.saveToken) return;
                self.saveItem.image = [UIImage
                    systemImageNamed:@"square.and.arrow.down"
                   withConfiguration:cfg];
                self.saveItem.tintColor =
                    [UIColor colorWithWhite:0.08 alpha:1.0];
            });
        });
    }];
}

- (void)shareImage {
    if (self.presentedViewController) return;
    UIImage *result = [self renderedImage];
    if (!result) {
        [self tmShowStatus:@"先选一张图片"];
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[result] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.topToolbar;
    share.popoverPresentationController.sourceRect =
        CGRectMake(self.topToolbar.bounds.size.width - 90, 0, 44,
                   self.topToolbar.bounds.size.height);
    [self presentViewController:share animated:YES completion:nil];
}

#pragma mark - Scroll view

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.contentView;
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
}

- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    // v5.62: deliberately nothing -- rewriting insets/offset here
    // was a snap source. Free-placement insets depend on bounds
    // only and are maintained in layout.
}

- (void)scrollViewDidEndZooming:(UIScrollView *)scrollView
                       withView:(UIView *)view atScale:(CGFloat)scale {
    [self updateOverlayScale];
}

- (void)updateOverlayScale {
    CGFloat screenScale = [UIScreen mainScreen].scale;
    CGFloat factor = self.scrollView.zoomScale * screenScale;
    factor = MAX(0.4, MIN(2.0, factor));
    if (fabs(self.overlay.contentScaleFactor - factor) > 0.01) {
        self.overlay.contentScaleFactor = factor;
        [self.overlay setNeedsDisplay];
    }
}

@end
