#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN
#ifdef __cplusplus
extern "C" {
#endif
void KPBootstrap(void);
void KPShutdown(void (^completion)(void));
#ifdef __cplusplus
}
#endif

NS_SWIFT_UI_ACTOR
@interface KPBrowserView : NSView
@property(nonatomic, copy, nullable) void (^onLocation)(NSString *origin, BOOL canGoBack);
/// Only a newly created, unattached view can start a browser sign-in.
/// Returns the intercepted one-use ChatGPT callback, or nil on failure.
- (BOOL)prepareAuthorization:(NSURL *)url returning:(void (^)(NSURL * _Nullable))completion
    NS_SWIFT_NAME(prepareAuthorization(_:returning:));
- (void)goBack;
- (void)reload;
- (void)restart;
- (void)closeBrowser;
@end
NS_ASSUME_NONNULL_END
