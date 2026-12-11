// Exercise exactly the same Chromium URL parser and navigation policy as the view.
// This standalone target never initializes a profile, opens a window or makes a request.
#include "PhoneBrowser.mm"

int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc != 2 || !cef_load_library(argv[1])) return 2;
        int failed = 0;
        auto check = [&](const char* input, NSString* expected) {
            NSString* got = originOf(input);
            if (!(got == expected || [got isEqualToString:expected])) {
                ++failed;
                fprintf(stderr, "Unexpected policy result for fixture %s\n", input);
            }
        };
#ifdef KP_LOOPBACK_PORT
        check(kStart, @"localhost");
        check("http://localhost:1/", nil);
        check("http://localhost.evil.test:" KP_STR(KP_LOOPBACK_PORT) "/", nil);
        check("https://chatgpt.com/", nil);
        check("https://accounts.google.com/", nil);
#else
        check(kStart, @"chatgpt.com");
        if (!isAuthorization("https://auth.openai.com/oauth/authorize?state=test") ||
            !isBrowserReturn("https://chatgpt.com/api/auth/callback/openai?state=test")) ++failed;
        for (auto url : {"https://auth.openai.com/oauth/authorize",
                         "https://auth.openai.com/oauth/authorize/evil?state=test",
                         "https://chatgpt.com/api/auth/callback/openai",
                         "https://user@chatgpt.com/api/auth/callback/openai?state=test",
                         "https://chatgpt.com:444/api/auth/callback/openai?state=test",
                         "https://chatgpt.com.evil.example/api/auth/callback/openai?state=test",
                         "https://chatgpt.com/api/auth/callback/openai?state=test#bad"}) {
            if (isAuthorization(url) || isBrowserReturn(url)) ++failed;
        }
        check("https://CHATGPT.com:443/c/example", @"chatgpt.com");
        check("https://auth.openai.com/auth_challenge/passkey?auth_page=fake#foo", @"auth.openai.com");
        check("https://accounts.google.com/signin?continue=private", @"accounts.google.com");
        check("http://localhost:59476/", nil);
#endif
        for (auto url : {"", "data:text/plain,hi", "file:///tmp/index.html", "javascript:alert(1)",
                         "http://chatgpt.com/", "https://chatgpt.com.attacker.test/",
                         "https://accounts.google.com:444/", "https://user:pass@auth.openai.com/",
                         "https://accounts.google.com@evil.example/", "https://evil.example/?next=https://chatgpt.com/",
                         "https://user@localhost:" "59476/"}) check(url, nil);
        cef_unload_library();
        if (!failed) puts("Navigation policy passed");
        return failed ? 1 : 0;
    }
}
