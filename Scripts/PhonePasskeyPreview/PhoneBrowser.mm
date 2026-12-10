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
- (void)showLocation:(NSString*)origin back:(BOOL)back;
@end

namespace {
// No API takes a URL from Swift, a WebKit page, a CLI argument, or an agent.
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
                          public CefLoadHandler, public CefDownloadHandler {
public:
    explicit PhoneClient(KPBrowserView* host) : host_(host) {}
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }

    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefRequest> request, bool, bool) override {
        if (!frame->IsMain() || originOf(request->GetURL())) return false;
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
        if (frame->IsMain() && code != ERR_ABORTED)
            [host_ showLocation:@"Couldn’t load this page. Try Start over." back:browser->CanGoBack()];
    }
    void OnBeforeClose(CefRefPtr<CefBrowser>) override { [host_ browserDidClose]; }
private:
    __weak KPBrowserView* host_;
    IMPLEMENT_REFCOUNTING(PhoneClient);
};
} // namespace

void KPBootstrap() {
    // Register the AppKit event adapter before SwiftUI creates its application.
    [KPApplication sharedApplication];
}

static bool initializeBrowserIfNeeded() {
    // Opening a workspace must never create or lock a Chromium profile.
    static bool attempted = false;
    if (running) return true;
    if (attempted || ![NSApp isKindOfClass:KPApplication.class]) return false;
    attempted = true;
    static CefScopedLibraryLoader loader;
    if (!loader.LoadInMain()) return false;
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
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) dispatch_async(dispatch_get_main_queue(), ^{ [self startIfNeeded]; });
}

- (void)startIfNeeded {
    if (!self.window || _browser || _closed || finish) return;
#ifdef KP_RELEASE
    self.window.restorable = NO;
#endif
    if (!initializeBrowserIfNeeded()) {
        [self showLocation:@"ChatGPT couldn’t start. Quit and reopen Kolmogor to retry." back:NO];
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
    _browser = CefBrowserHost::CreateBrowserSync(info, new PhoneClient(self), entry,
                                                 CefBrowserSettings(), nullptr, nullptr);
    if (!_browser) {
        [self showLocation:@"Couldn’t open ChatGPT. Close this tab and retry." back:NO];
        return;
    }
    [views addObject:self];
    NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(_browser->GetHost()->GetWindowHandle());
    child.frame = self.bounds;
    child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    if (self.window.isKeyWindow && !self.isHidden) _browser->GetHost()->SetFocus(true);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(windowFocused:)
        name:NSWindowDidBecomeKeyNotification object:self.window];
}

- (void)windowFocused:(NSNotification*)notification {
    if (!_closed && _browser && !self.isHidden) _browser->GetHost()->SetFocus(true);
}
- (void)viewDidHide {
    [super viewDidHide];
    if (!_closed && _browser) _browser->GetHost()->SetFocus(false);
}
- (void)viewDidUnhide {
    [super viewDidUnhide];
    if (!_closed && _browser && self.window.isKeyWindow) _browser->GetHost()->SetFocus(true);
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
    [NSNotificationCenter.defaultCenter removeObserver:self];
    self.onLocation = nil;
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
