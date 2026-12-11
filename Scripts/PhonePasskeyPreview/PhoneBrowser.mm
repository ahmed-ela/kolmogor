#import "PhoneBrowser.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_client.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_library_loader.h"

namespace { bool pumping = false; }

@interface KPApplication : NSApplication<CefAppProtocol>
@property(nonatomic, getter=isHandlingSendEvent) BOOL handlingSendEvent;
@end

@implementation KPApplication
- (void)sendEvent:(NSEvent*)event {
    CefScopedSendingEvent sending;
    [super sendEvent:event];
}
- (void)terminate:(id)sender {
    // A renderer can forward Cmd-Q from inside CefDoMessageLoopWork. AppKit's
    // modal termination loop must not start until that work has unwound.
    if (pumping) {
        [self performSelector:@selector(terminate:) withObject:nil afterDelay:0];
        return;
    }
    [super terminate:sender];
}
@end

@interface KPBrowserView ()
- (void)browserDidClose;
- (void)finishAuthorization:(NSURL*)url;
- (void)showLocation:(NSString*)origin back:(BOOL)back;
@end

namespace {
// Dedicated tabs have a fixed start page. Only the short-lived authorization
// view may open a site-issued request after validation by both URL parsers.
#ifdef KP_LOOPBACK_PORT
#define KP_STR2(value) #value
#define KP_STR(value) KP_STR2(value)
constexpr char kStart[] = "http://localhost:" KP_STR(KP_LOOPBACK_PORT) "/";
constexpr char kProfile[] = "Kolmogor.PhonePasskeyProbe";
#else
constexpr char kStart[] = "https://chatgpt.com/auth/login";
#ifdef KP_RELEASE
constexpr char kProfile[] = "Kolmogor.ChatGPTBrowser";
#else
constexpr char kProfile[] = "Kolmogor.PhonePasskeyPreview";
#endif
#endif

// Chromium parses and canonicalizes the URL. Only return a fixed, nonsecret label.
NSString* originOf(const CefString& url) {
    CefURLParts parts;
    if (!CefParseURL(url, parts) || parts.username.length || parts.password.length) return nil;
    auto host = CefString(&parts.host).ToString();
    auto port = CefString(&parts.port).ToString();
    auto scheme = CefString(&parts.scheme).ToString();
#ifdef KP_LOOPBACK_PORT
    if (scheme == "http" && host == "localhost" && port == KP_STR(KP_LOOPBACK_PORT)) return @"localhost";
#else
    if (scheme != "https" || (!port.empty() && port != "443")) return nil;
    if (host == "chatgpt.com") return @"chatgpt.com";
    if (host == "auth.openai.com") return @"auth.openai.com";
    if (host == "accounts.google.com") return @"accounts.google.com";
#endif
    return nil;
}

bool isAuthorization(const CefString& url) {
    CefURLParts parts;
    return [originOf(url) isEqualToString:@"auth.openai.com"] && CefParseURL(url, parts)
        && CefString(&parts.path) == "/oauth/authorize" && parts.query.length && !parts.fragment.length;
}

// Never let the phone view redeem a callback, including direct HTTP redirects.
// Only the exact HTTPS endpoint can cross the boundary. Swift checks state,
// PKCE request provenance, the initiating document and the one-use deadline.
bool isBrowserReturn(const CefString& url) {
    CefURLParts parts;
    return [originOf(url) isEqualToString:@"chatgpt.com"] && CefParseURL(url, parts)
        && CefString(&parts.path) == "/api/auth/callback/openai" && parts.query.length && !parts.fragment.length;
}

bool running = false;
NSTimer* pumpTimer;
NSMutableSet<KPBrowserView*>* views;
dispatch_block_t finish;

void pump() {
    if (!running || pumping) return;
    pumping = true;
    CefDoMessageLoopWork();
    pumping = false;
}

class BrowserApplication final : public CefApp, public CefBrowserProcessHandler {
public:
    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
    void OnScheduleMessagePumpWork(int64_t delay) override {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!running) return;
            if (delay <= 0) pumpTimer.fireDate = NSDate.distantPast;
            else if (delay < 34) {
                NSDate* next = [NSDate dateWithTimeIntervalSinceNow:delay / 1000.0];
                if ([next compare:pumpTimer.fireDate] == NSOrderedAscending) pumpTimer.fireDate = next;
            }
        });
    }
private:
    IMPLEMENT_REFCOUNTING(BrowserApplication);
};

void finishIfReady() {
    if (!finish || views.count) return;
    // Never call CefShutdown inside a CEF callback.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!finish || views.count) return;
        [pumpTimer invalidate];
        pumpTimer = nil;
        running = false;
        CefShutdown();
        auto reply = finish;
        finish = nil;
        reply();
    });
}

class PhoneClient final : public CefClient, public CefLifeSpanHandler,
                          public CefDisplayHandler, public CefRequestHandler,
                          public CefLoadHandler, public CefDownloadHandler, public CefResourceRequestHandler {
public:
    PhoneClient(KPBrowserView* host, bool authorization) : host_(host), authorization_(authorization) {}
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }

    bool intercept(CefRefPtr<CefRequest> request) {
        if (!authorization_) return false;
        const auto url = request->GetURL();
        auto host = originOf(url);
        if ([host isEqualToString:@"auth.openai.com"] || [host isEqualToString:@"accounts.google.com"]) return false;
        NSURL* result = nil;
        if (isBrowserReturn(url) && request->GetMethod() == "GET" && !request->GetPostData()
            && url.length() <= 8192) {
            result = [NSURL URLWithString:[NSString stringWithUTF8String:url.ToString().c_str()]];
        }
        __weak KPBrowserView* target = host_;
        dispatch_async(dispatch_get_main_queue(), ^{ [target finishAuthorization:result]; });
        return true;
    }
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
            CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefRequest> request,
            bool navigation, bool, const CefString&, bool&) override {
        if (authorization_ && navigation && request->GetResourceType() == RT_MAIN_FRAME) return this;
        return nullptr;
    }
    ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                                     CefRefPtr<CefRequest> request, CefRefPtr<CefCallback>) override {
        @autoreleasepool { return intercept(request) ? RV_CANCEL : RV_CONTINUE; }
    }

    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefRequest> request, bool, bool) override {
        if (!frame->IsMain()) return false;
        if (intercept(request)) return true;
        if (originOf(request->GetURL())) return false;
        CefURLParts parts;
        NSString* reason = @"Navigation blocked";
        if (CefParseURL(request->GetURL(), parts) && CefString(&parts.scheme) == "https") {
            // Display only the ASCII hostname, never a path, login hint, token, or query.
            auto host = CefString(&parts.host).ToString();
            if (!host.empty() && host.size() <= 100 &&
                host.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789.-") == std::string::npos)
                reason = [NSString stringWithFormat:@"Blocked navigation to %s", host.c_str()];
        }
        [host_ showLocation:reason back:browser->CanGoBack()];
        return true;
    }
    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int, const CefString&,
                       const CefString&, WindowOpenDisposition, bool, const CefPopupFeatures&,
                       CefWindowInfo&, CefRefPtr<CefClient>&, CefBrowserSettings&,
                       CefRefPtr<CefDictionaryValue>&, bool*) override { return true; }
    bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, const CefString&,
                          WindowOpenDisposition, bool) override { return true; }
    bool CanDownload(CefRefPtr<CefBrowser>, const CefString&, const CefString&) override { return false; }
    bool OnConsoleMessage(CefRefPtr<CefBrowser>, cef_log_severity_t, const CefString&,
                          const CefString&, int) override { return true; }
    void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                         const CefString& url) override {
        if (frame->IsMain())
            [host_ showLocation:originOf(url) ?: @"Connecting…" back:browser->CanGoBack()];
    }
    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                     ErrorCode code, const CefString&, const CefString&) override {
        if (frame->IsMain() && code != ERR_ABORTED) {
            if (authorization_) {
                __weak KPBrowserView* target = host_;
                dispatch_async(dispatch_get_main_queue(), ^{ [target finishAuthorization:nil]; });
            } else {
                [host_ showLocation:@"Couldn’t load this page. Try Start over." back:browser->CanGoBack()];
            }
        }
    }
    void OnBeforeClose(CefRefPtr<CefBrowser>) override { [host_ browserDidClose]; }
private:
    __weak KPBrowserView* host_;
    const bool authorization_;
    IMPLEMENT_REFCOUNTING(PhoneClient);
};
} // namespace

static bool frameworkLoaded = false;

void KPBootstrap() {
    // Load before AppKit starts concurrent work. Loading Chromium for the
    // first time during workspace restoration can race its process initializers.
    // No browsing context or profile is opened until a tab is actually attached.
    static CefScopedLibraryLoader loader;
    frameworkLoaded = loader.LoadInMain();
    [KPApplication sharedApplication];
}

static bool initializeBrowserIfNeeded() {
    // Opening a workspace must never create or lock a Chromium profile.
    static bool attempted = false;
    if (running) return true;
    if (attempted || !frameworkLoaded || ![NSApp isKindOfClass:KPApplication.class]) return false;
    attempted = true;
    NSURL* support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                        inDomains:NSUserDomainMask].firstObject;
    NSURL* root = [support URLByAppendingPathComponent:@(kProfile) isDirectory:YES];
    if (!root || ![NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:YES
                                                         attributes:@{NSFilePosixPermissions: @0700} error:nil]) return false;
    CefSettings settings;
    settings.no_sandbox = false;
    settings.command_line_args_disabled = true;
    settings.external_message_pump = true;
    settings.log_severity = LOGSEVERITY_DISABLE;
    CefString(&settings.root_cache_path) = root.fileSystemRepresentation;
#ifndef KP_LOOPBACK_PORT
    CefString(&settings.cache_path) = root.fileSystemRepresentation;
#endif
    const char* executable = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
    char* argv[] = {const_cast<char*>(executable), nullptr};
    if (!CefInitialize(CefMainArgs(1, argv), settings, new BrowserApplication(), nullptr))
        return false;
    views = [NSMutableSet set];
    running = true;
    // Match CEF's sample external pump. A scheduling callback alone can miss later
    // WebAuthn UI work, so enforce the sample's 33 ms upper bound while idle.
    pumpTimer = [NSTimer timerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer*) { pump(); }];
    [NSRunLoop.mainRunLoop addTimer:pumpTimer forMode:NSRunLoopCommonModes];
    dispatch_async(dispatch_get_main_queue(), ^{ pump(); });
    return true;
}

void KPShutdown(void (^completion)(void)) {
    if (!running) { completion(); return; }
    finish = [completion copy];
    for (KPBrowserView* view in views.allObjects) [view closeBrowser];
    finishIfReady();
}

@implementation KPBrowserView {
    CefRefPtr<CefBrowser> _browser;
    BOOL _closed;
    NSURL* _authorization;
    void (^_returnAuthorization)(NSURL*);
}

- (BOOL)prepareAuthorization:(NSURL*)url returning:(void (^)(NSURL *))completion {
    if (_closed || _browser || _authorization || self.window || !url || !completion ||
        url.absoluteString.length > 8192 || !isAuthorization(url.absoluteString.UTF8String)) return NO;
    _authorization = [url copy];
    _returnAuthorization = [completion copy];
    return YES;
}

- (void)finishAuthorization:(NSURL*)url {
    if (_closed || !_returnAuthorization) return;
    auto completion = _returnAuthorization;
    _returnAuthorization = nil;
    completion(url);
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window && _browser && !_closed) _browser->GetHost()->SetFocus(false);
    if (self.window) dispatch_async(dispatch_get_main_queue(), ^{ [self startIfNeeded]; });
}

- (void)startIfNeeded {
    if (!self.window || _browser || _closed || finish) return;
    if (!initializeBrowserIfNeeded()) {
        [self showLocation:@"ChatGPT couldn’t start. Quit and reopen Kolmogor to retry." back:NO];
        [self finishAuthorization:nil];
        return;
    }
    CefWindowInfo info;
    info.SetAsChild(CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(self),
                    CefRect(0, 0, MAX(1, self.bounds.size.width), MAX(1, self.bounds.size.height)));
    info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
#ifdef KP_RELEASE
    // A returning user should land on their chats. Start over goes to sign-in.
    const char* entry = "https://chatgpt.com/";
#else
    const char* entry = kStart;
#endif
    if (_authorization) entry = _authorization.absoluteString.UTF8String;
    _browser = CefBrowserHost::CreateBrowserSync(info, new PhoneClient(self, _authorization != nil), entry,
                                                 CefBrowserSettings(), nullptr, nullptr);
    if (!_browser) {
        [self showLocation:@"Couldn’t open ChatGPT. Close this tab and retry." back:NO];
        [self finishAuthorization:nil];
        return;
    }
    [views addObject:self];
    NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(_browser->GetHost()->GetWindowHandle());
    child.frame = self.bounds;
    child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    // The workspace may also have an editor or an approval sheet. Let AppKit
    // restore the key responder instead of forcing focus on every activation.
    if (self.window.isKeyWindow && !self.isHiddenOrHasHiddenAncestor && !self.window.attachedSheet)
        _browser->GetHost()->SetFocus(true);
}
- (void)viewDidHide {
    [super viewDidHide];
    if (!_closed && _browser) _browser->GetHost()->SetFocus(false);
}
- (void)showLocation:(NSString*)label back:(BOOL)back {
    if (!_closed && self.onLocation) self.onLocation(label, back);
}
- (void)goBack { if (_browser && !_closed && _browser->CanGoBack()) _browser->GoBack(); }
- (void)reload { if (_browser && !_closed) _browser->Reload(); }
- (void)restart { if (_browser && !_closed) _browser->GetMainFrame()->LoadURL(kStart); }

- (void)closeBrowser {
    if (_closed) return;
    _closed = YES;
    self.onLocation = nil;
    _authorization = nil;
    _returnAuthorization = nil;
    if (_browser) {
        // Detach just the child view. Closing its top-level NSWindow would also close the workspace.
        NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(_browser->GetHost()->GetWindowHandle());
        [child removeFromSuperview];
    }
}

- (void)browserDidClose {
    _browser = nullptr;
    [views removeObject:self];
    finishIfReady();
}
@end
