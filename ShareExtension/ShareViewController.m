#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "../RootViewController.h"

@interface ShareViewController : UIViewController
@property (nonatomic, strong) RootViewController *editor;
@property (nonatomic, strong) UIImage *pendingImage;
@property (nonatomic, assign) BOOL appeared;
@end

@implementation ShareViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    // Ask the system for a full-screen sheet, same as opening the app.
    self.preferredContentSize = [UIScreen mainScreen].bounds.size;
    self.view.backgroundColor = [UIColor whiteColor];
    RootViewController *editor = [[RootViewController alloc] init];
    self.editor = editor;
    editor.extensionMode = YES;
    __weak typeof(self) weakSelf = self;
    editor.onClose = ^{
        [weakSelf.extensionContext cancelRequestWithError:
            [NSError errorWithDomain:@"TextMark" code:1 userInfo:nil]];
    };
    editor.onSaveImage = ^(UIImage *image) {
        // Write straight into Photos first: host apps like Photos/WeChat
        // ignore items returned from a share extension, so returning the
        // image alone would look like the save did nothing.
        __block BOOL finished = NO;
        void (^closeExtension)(void) = ^{
            if (finished) return;
            finished = YES;
            // Echo the original items back so the host stays on the
            // current photo instead of dropping to the grid.
            [weakSelf.extensionContext
                completeRequestReturningItems:weakSelf.extensionContext.inputItems
                            completionHandler:nil];
        };
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImage:image];
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), closeExtension);
        }];
        // Never leave the sheet hanging if the Photos callback stalls.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), closeExtension);
    };
    [self addChildViewController:editor];
    editor.view.frame = self.view.bounds;
    editor.view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                   UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:editor.view];
    [editor didMoveToParentViewController:self];

    for (NSExtensionItem *item in self.extensionContext.inputItems) {
        for (NSItemProvider *provider in item.attachments) {
            if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
                [provider loadObjectOfClass:[UIImage class]
                          completionHandler:^(UIImage *image, NSError *error) {
                    if (!image) return;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        // v5.44: hold the image until the sheet has
                        // appeared and its bounds/safe area settled.
                        // Loading in viewDidLoad fitted against the
                        // pre-settle (taller) sheet geometry, so the
                        // photo opened oversized.
                        self.pendingImage = image;
                        [self loadPendingImageIfReady];
                    });
                }];
                return;
            }
        }
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    self.appeared = YES;
    [self loadPendingImageIfReady];
}

- (void)loadPendingImageIfReady {
    if (!self.appeared || !self.pendingImage) return;
    UIImage *image = self.pendingImage;
    self.pendingImage = nil;
    [self.editor loadImage:image];
}

// v5.44: preferredContentSize is set once in viewDidLoad. Writing
// it on every layout pass fought the system's sheet sizing and
// kept the editor bounds oscillating while the fit was computed.

@end
