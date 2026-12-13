#import <UIKit/UIKit.h>

@interface RootViewController : UIViewController
@property (nonatomic, assign) BOOL extensionMode;
@property (nonatomic, copy) void (^onClose)(void);
@property (nonatomic, copy) void (^onSaveImage)(UIImage *image);
- (void)loadImage:(UIImage *)image;
@end
