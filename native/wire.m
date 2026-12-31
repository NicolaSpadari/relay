// Sign-in, the Keychain and everything that talks to Slack. Tokens and cookies stay in this file: Blood names a
// method or an address and gets the answer. Requests go through NSURLSession, so macOS does the TLS.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Security/Security.h>
#import <WebKit/WebKit.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

static NSString *const SERVICE = @"com.nicolaspadari.relay";
static NSString *const ACCOUNT = @"session";

enum { TO_API = 1, TO_EDGE = 2, TO_FILE = 3, TO_UPLOAD = 4 };

@interface RelayCall : NSObject
@property dispatch_semaphore_t done;
@property NSURLSessionTask *task;
@property NSData *body;
@property int32_t status;
@property int32_t retry;
@end
@implementation RelayCall
@end

static NSString *g_base;          // a server on this Mac, for tests
static NSDictionary *g_session;   // {cookie, active, teams: [{id, name, host, user, token}]}
static NSURLSession *g_http;
static NSMutableDictionary<NSNumber *, RelayCall *> *g_calls;
static uint64_t g_last_call;
static NSObject *g_lock;

static NSString *text(const uint8_t *s, size_t n) { return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @""; }

static NSDictionary *active_team(void) {
    NSDictionary *session = g_session;
    for (NSDictionary *t in session[@"teams"]) if ([t[@"id"] isEqual:session[@"active"]]) return t;
    return [session[@"teams"] firstObject];
}

// -- The Keychain ---------------------------------------------------------------------------------

static NSDictionary *item(void) {
    return @{(id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: SERVICE, (id)kSecAttrAccount: ACCOUNT};
}

static BOOL save_session(NSDictionary *session) {
    g_session = session;
    if (g_base) return YES;
    if (!session) return SecItemDelete((CFDictionaryRef)item()) == errSecSuccess;
    NSDictionary *value = @{(id)kSecValueData: [NSJSONSerialization dataWithJSONObject:session options:0 error:nil]};
    OSStatus status = SecItemUpdate((CFDictionaryRef)item(), (CFDictionaryRef)value);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *new = [item() mutableCopy];
        [new addEntriesFromDictionary:value];
        status = SecItemAdd((CFDictionaryRef)new, NULL);
    }
    return status == errSecSuccess;
}

// Reads the saved sign-in. Returns how many workspaces there are.
int32_t relay_start(void) {
    @autoreleasepool {
        g_lock = [NSObject new];
        g_calls = [NSMutableDictionary dictionary];
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPShouldSetCookies = NO;
        config.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 30;
        config.HTTPMaximumConnectionsPerHost = 8;
        g_http = [NSURLSession sessionWithConfiguration:config];
        NSString *base = NSProcessInfo.processInfo.environment[@"RELAY_API_BASE"];
        // Loopback only, so a stray variable can never send tokens to another host.
        if ([base hasPrefix:@"http://127.0.0.1:"] && [NSURL URLWithString:base].user == nil) {
            g_base = base;
            if (!NSProcessInfo.processInfo.environment[@"RELAY_SIGNED_OUT"])
                g_session = @{@"cookie": @"test", @"active": @"T1", @"teams": @[@{@"id": @"T1", @"name": @"Acme", @"host": @"acme.slack.com", @"user": @"U1", @"token": @"xoxc-test"}]};
            return (int32_t)[g_session[@"teams"] count];
        }
        NSMutableDictionary *query = [item() mutableCopy];
        query[(id)kSecReturnData] = @YES;
        CFTypeRef found = NULL;
        if (SecItemCopyMatching((CFDictionaryRef)query, &found) != errSecSuccess) return 0;
        id saved = [NSJSONSerialization JSONObjectWithData:CFBridgingRelease(found) options:0 error:nil];
        if ([saved isKindOfClass:NSDictionary.class]) g_session = saved;
        return (int32_t)[g_session[@"teams"] count];
    }
}

int32_t relay_fake(void) { return g_base ? 1 : 0; }

// -- Requests -------------------------------------------------------------------------------------

static uint64_t keep(RelayCall *call) {
    @synchronized(g_lock) {
        g_calls[@(++g_last_call)] = call;
        return g_last_call;
    }
}

static RelayCall *call_at(uint64_t ident) { @synchronized(g_lock) { return g_calls[@(ident)]; } }

// The workspaces, without their tokens, as a finished call.
uint64_t relay_teams(void) {
    @autoreleasepool {
        NSMutableArray *out = [NSMutableArray array];
        for (NSDictionary *t in g_session[@"teams"])
            [out addObject:@{@"id": t[@"id"], @"name": t[@"name"], @"host": t[@"host"], @"active": @([t isEqual:active_team()])}];
        RelayCall *call = [RelayCall new];
        call.done = dispatch_semaphore_create(0);
        dispatch_semaphore_signal(call.done);
        call.status = 200;
        call.body = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
        return keep(call);
    }
}

static BOOL is_slack(NSString *host) { return [host isEqualToString:@"slack.com"] || [host hasSuffix:@".slack.com"]; }

static NSMutableURLRequest *request_for(uint32_t kind, NSString *target, NSData *body) {
    NSDictionary *team = active_team();
    NSString *token = team[@"token"];
    NSString *cookie = [@"d=" stringByAppendingString:g_session[@"cookie"] ?: @""];
    NSMutableURLRequest *r = nil;
    if (kind == TO_API) {
        if (!token) return nil;
        NSString *base = g_base ?: [NSString stringWithFormat:@"https://%@", team[@"host"]];
        r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/api/%@", base, target]]];
        NSMutableData *form = [[[@"token=" stringByAppendingString:token] dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        if (body.length) { [form appendBytes:"&" length:1]; [form appendData:body]; }
        r.HTTPMethod = @"POST";
        r.HTTPBody = form;
        [r setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    } else if (kind == TO_EDGE) {
        if (!token) return nil;
        NSString *base = g_base ?: @"https://edgeapi.slack.com";
        NSMutableDictionary *json = [[NSJSONSerialization JSONObjectWithData:body options:0 error:nil] mutableCopy];
        if (!json) return nil;
        json[@"token"] = token;
        r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/cache/%@/%@", base, team[@"id"], target]]];
        r.HTTPMethod = @"POST";
        r.HTTPBody = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
        [r setValue:@"text/plain;charset=UTF-8" forHTTPHeaderField:@"Content-Type"];
        [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    } else {
        NSURL *url = [NSURL URLWithString:target];
        BOOL local = g_base && [target hasPrefix:[g_base stringByAppendingString:@"/"]];
        if (!local && ![url.scheme isEqualToString:@"https"]) return nil;
        r = [NSMutableURLRequest requestWithURL:url];
        // Without a word for this long the connection is dead, and whoever waits for it should not wait on.
        r.timeoutInterval = kind == TO_UPLOAD ? 600 : 30;
        // Shared files need the sign-in; photos, emoji and previews live on other hosts and must not get it.
        if (is_slack(url.host)) [r setValue:cookie forHTTPHeaderField:@"Cookie"];
        if (kind == TO_UPLOAD) {
            if (!local && !is_slack(url.host)) return nil;
            r.HTTPMethod = @"POST";
            r.HTTPBody = body;
            [r setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
        }
    }
    return r;
}

// A video that is played while it loads. The sign-in only goes to Slack.
AVURLAsset *relay_asset(NSString *address) {
    NSURL *url = [NSURL URLWithString:address];
    BOOL local = g_base && [address hasPrefix:[g_base stringByAppendingString:@"/"]];
    if (!local && !([url.scheme isEqualToString:@"https"] && is_slack(url.host))) return nil;
    NSHTTPCookie *cookie = [NSHTTPCookie cookieWithProperties:@{NSHTTPCookieName: @"d", NSHTTPCookieValue: g_session[@"cookie"] ?: @"", NSHTTPCookieDomain: @".slack.com", NSHTTPCookiePath: @"/", NSHTTPCookieSecure: @"TRUE"}];
    return [AVURLAsset URLAssetWithURL:url options:cookie && !local ? @{AVURLAssetHTTPCookiesKey: @[cookie]} : nil];
}

// Starts a request and returns its number. Every number has to go to `relay_wait` and then `relay_take`.
uint64_t relay_send(uint32_t kind, const uint8_t *target, size_t target_len, const uint8_t *body, size_t body_len) {
    @autoreleasepool {
        RelayCall *call = [RelayCall new];
        call.done = dispatch_semaphore_create(0);
        uint64_t ident = keep(call);
        NSURLRequest *request = request_for(kind, text(target, target_len), [NSData dataWithBytes:body length:body_len]);
        if (!request) { call.status = -1; dispatch_semaphore_signal(call.done); return ident; }
        call.task = [g_http dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            call.status = error ? 0 : (int32_t)http.statusCode;
            call.retry = [http valueForHTTPHeaderField:@"Retry-After"].intValue;
            call.body = error ? nil : data;
            dispatch_semaphore_signal(call.done);
        }];
        [call.task resume];
        return ident;
    }
}

// Blocks until the answer is here. Returns the HTTP status: 0 without a connection, -1 when it was never sent.
int32_t relay_wait(uint64_t ident) {
    @autoreleasepool {
        RelayCall *call = call_at(ident);
        if (!call) return -1;
        dispatch_semaphore_wait(call.done, DISPATCH_TIME_FOREVER);
        return call.status;
    }
}

int32_t relay_retry_after(uint64_t ident) { @autoreleasepool { return call_at(ident).retry; } }

uint64_t relay_size(uint64_t ident) { @autoreleasepool { return call_at(ident).body.length; } }

// Copies the answer out and forgets the call.
void relay_take(uint64_t ident, uint8_t *out, size_t len) {
    @autoreleasepool {
        RelayCall *call = call_at(ident);
        if (len) [call.body getBytes:out length:MIN(len, call.body.length)];
        @synchronized(g_lock) { [g_calls removeObjectForKey:@(ident)]; }
    }
}

// -- Live events ----------------------------------------------------------------------------------

static NSURLSessionWebSocketTask *g_socket;
static NSMutableArray<NSData *> *g_frames;
static NSCondition *g_news;
static BOOL g_closed;

static void listen_to(NSURLSessionWebSocketTask *socket) {
    [socket receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *error) {
        [g_news lock];
        if (socket == g_socket) {
            if (error) g_closed = YES;
            else [g_frames addObject:m.string ? [m.string dataUsingEncoding:NSUTF8StringEncoding] : m.data ?: [NSData data]];
            [g_news signal];
        }
        [g_news unlock];
        if (!error) listen_to(socket);
    }];
}

// Opens the address that Slack gave for live events, in place of the one before. Returns 0 when it is not Slack's.
int32_t relay_socket_open(const uint8_t *address, size_t len) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:text(address, len)];
        BOOL local = g_base && [url.host isEqualToString:@"127.0.0.1"];
        if (!local && !([url.scheme isEqualToString:@"wss"] && is_slack(url.host))) return 0;
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
        [r setValue:[@"d=" stringByAppendingString:g_session[@"cookie"] ?: @""] forHTTPHeaderField:@"Cookie"];
        [r setValue:@"https://app.slack.com" forHTTPHeaderField:@"Origin"];
        if (!g_news) g_news = [NSCondition new];
        [g_news lock];
        [g_socket cancel];
        g_socket = [g_http webSocketTaskWithRequest:r];
        g_socket.maximumMessageSize = 16 << 20;
        g_frames = [NSMutableArray array];
        g_closed = NO;
        [g_news unlock];
        [g_socket resume];
        listen_to(g_socket);
        return 1;
    }
}

// Waits for the next event: its size, 0 when none came in time, -1 when the connection is gone.
int64_t relay_socket_next(uint32_t ms) {
    @autoreleasepool {
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        [g_news lock];
        while (g_frames.count == 0 && !g_closed && [g_news waitUntilDate:until]) {}
        int64_t out = g_frames.count ? (int64_t)g_frames[0].length : g_closed ? -1 : 0;
        [g_news unlock];
        return out;
    }
}

void relay_socket_take(uint8_t *out, size_t len) {
    @autoreleasepool {
        [g_news lock];
        if (g_frames.count) { [g_frames[0] getBytes:out length:MIN(len, g_frames[0].length)]; [g_frames removeObjectAtIndex:0]; }
        [g_news unlock];
    }
}

void relay_socket_send(const uint8_t *s, size_t n) {
    @autoreleasepool {
        [g_socket sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:text(s, n)] completionHandler:^(NSError *error) { (void)error; }];
    }
}

// -- Signing in -----------------------------------------------------------------------------------

// Starts the app again: each workspace has its own files and connections, and a fresh start is the simplest way to
// change all of them at once.
void relay_restart(void) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        if (!bundle.bundleIdentifier) { [NSTask launchedTaskWithExecutableURL:bundle.executableURL arguments:@[] error:nil terminationHandler:nil]; exit(0); }
        NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
        config.createsNewApplicationInstance = YES;
        [NSWorkspace.sharedWorkspace openApplicationAtURL:bundle.bundleURL configuration:config completionHandler:^(NSRunningApplication *app, NSError *error) { (void)app; (void)error; exit(0); }];
    }
}

void relay_switch(const uint8_t *team, size_t len) {
    @autoreleasepool {
        NSMutableDictionary *session = [g_session mutableCopy];
        session[@"active"] = text(team, len);
        save_session(session);
        relay_restart();
    }
}

// Forgets the active workspace on this Mac. Other devices stay signed in.
void relay_sign_out(void) {
    @autoreleasepool {
        NSMutableDictionary *session = [g_session mutableCopy];
        NSMutableArray *teams = [session[@"teams"] mutableCopy];
        NSDictionary *gone = active_team();
        if (gone) [teams removeObject:gone];
        session[@"teams"] = teams;
        session[@"active"] = [teams.firstObject objectForKey:@"id"] ?: @"";
        save_session(teams.count ? session : nil);
        relay_restart();
    }
}

// Slack's own sign-in page. Once it has let the person in, the web client keeps the workspaces and their tokens in
// its local storage and the sign-in itself in the `d` cookie.
@interface RelayLogin : NSObject <WKNavigationDelegate, WKUIDelegate, NSWindowDelegate>
@property NSWindow *window;
@property WKWebView *web;
@property NSTimer *timer;
@property BOOL busy;
@end

static RelayLogin *g_login;

@implementation RelayLogin

- (void)open {
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    // Slack turns away browsers without a recent version. This is the engine of the Safari on this Mac, so it has its.
    NSString *safari = [NSBundle bundleWithPath:@"/Applications/Safari.app"].infoDictionary[@"CFBundleShortVersionString"] ?: @"27.0";
    config.applicationNameForUserAgent = [NSString stringWithFormat:@"Version/%@ Safari/605.1.15", safari];
    self.web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 560, 760) configuration:config];
    self.web.navigationDelegate = self;
    self.web.UIDelegate = self;
    self.window = [[NSWindow alloc] initWithContentRect:self.web.frame styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Sign in to Slack";
    self.window.releasedWhenClosed = NO;
    self.window.contentView = self.web;
    self.window.delegate = self;
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [self.web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://slack.com/signin"]]];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { (void)t; [self look]; }];
}

- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    [self.timer invalidate];
    self.timer = nil;
    [self.web stopLoading];
    g_login = nil;
}

- (void)open_client { [self.web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://app.slack.com/client"]]]; }

- (void)webView:(WKWebView *)web decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    (void)web;
    NSString *scheme = action.request.URL.scheme.lowercaseString;
    // Signed in, and the page now wants to hand over to Slack's own app: stay here and open the web client.
    if ([scheme isEqualToString:@"slack"]) { decide(WKNavigationActionPolicyCancel); [self open_client]; return; }
    BOOL web_page = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"about"] || [scheme isEqualToString:@"blob"];
    decide(web_page ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

// Pages that open a second window, such as another company's sign-in, continue in this one.
- (WKWebView *)webView:(WKWebView *)web createWebViewWithConfiguration:(WKWebViewConfiguration *)config forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
    (void)config; (void)features;
    [web loadRequest:action.request];
    return nil;
}

- (void)look {
    if (self.busy || ![self.web.URL.host isEqualToString:@"app.slack.com"]) return;
    self.busy = YES;
    [self.web evaluateJavaScript:@"localStorage.getItem('localConfig_v2')" completionHandler:^(id found, NSError *error) {
        (void)error;
        NSData *data = [found isKindOfClass:NSString.class] ? [found dataUsingEncoding:NSUTF8StringEncoding] : nil;
        id config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id teams = [config isKindOfClass:NSDictionary.class] ? config[@"teams"] : nil;
        NSMutableArray<NSString *> *tokens = [NSMutableArray array];
        if ([teams isKindOfClass:NSDictionary.class])
            for (id t in [teams allValues]) if ([t isKindOfClass:NSDictionary.class] && [t[@"token"] isKindOfClass:NSString.class] && [t[@"token"] length]) [tokens addObject:t[@"token"]];
        if (tokens.count == 0) { self.busy = NO; return; }
        [self.web.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
            NSString *cookie = nil;
            for (NSHTTPCookie *c in cookies) if ([c.name isEqualToString:@"d"] && [c.domain hasSuffix:@"slack.com"]) cookie = c.value;
            if (cookie) [self check:tokens cookie:cookie]; else self.busy = NO;
        }];
    }];
}

// Asks Slack who each token belongs to, then keeps the ones that work.
- (void)check:(NSArray<NSString *> *)tokens cookie:(NSString *)cookie {
    dispatch_group_t all = dispatch_group_create();
    NSMutableArray<NSDictionary *> *teams = [NSMutableArray array];
    for (NSString *token in tokens) {
        NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://slack.com/api/auth.test"]];
        r.HTTPMethod = @"POST";
        r.HTTPBody = [[@"token=" stringByAppendingString:token] dataUsingEncoding:NSUTF8StringEncoding];
        [r setValue:[@"d=" stringByAppendingString:cookie] forHTTPHeaderField:@"Cookie"];
        dispatch_group_enter(all);
        [[g_http dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            (void)response; (void)error;
            NSDictionary *who = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *host = [who isKindOfClass:NSDictionary.class] && [who[@"ok"] boolValue] ? [NSURL URLWithString:who[@"url"]].host : nil;
            if (is_slack(host))
                @synchronized(teams) { [teams addObject:@{@"id": who[@"team_id"], @"name": who[@"team"] ?: @"Slack", @"host": host, @"user": who[@"user_id"], @"token": token}]; }
            dispatch_group_leave(all);
        }] resume];
    }
    dispatch_group_notify(all, dispatch_get_main_queue(), ^{
        self.busy = NO;
        if (teams.count == 0) return;
        [teams sortUsingComparator:^(NSDictionary *a, NSDictionary *b) { return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]]; }];
        if (!save_session(@{@"cookie": cookie, @"active": teams[0][@"id"], @"teams": teams})) {
            [self.timer invalidate];
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"The Keychain did not store the sign-in";
            [alert runModal];
            [self.window close];
            return;
        }
        relay_restart();
    });
}
@end

void relay_sign_in(void) {
    @autoreleasepool {
        if (!g_login) { g_login = [RelayLogin new]; [g_login open]; }
        [g_login.window makeKeyAndOrderFront:nil];
    }
}
