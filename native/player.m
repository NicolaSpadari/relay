// Videos over the window: Slack's own files as a stream, others in the page their site has for them.

#import <AppKit/AppKit.h>
#import <AVKit/AVKit.h>
#import <WebKit/WebKit.h>
#include <stdint.h>

AVURLAsset *relay_asset(NSString *address);
NSView *relay_mac_canvas(void);
void relay_mac_wake(uint32_t ms);

enum { NOTHING, WAITING, SHOWN, FAILED, LEFT };

static NSView *g_view;
static int32_t g_state;
static id g_keys;

@interface RelayPlayer : NSObject <WKNavigationDelegate, WKUIDelegate>
@end

static RelayPlayer *g_player;

static void set_state(int32_t state) { g_state = state; relay_mac_wake(0); }

@implementation RelayPlayer
- (void)observeValueForKeyPath:(NSString *)path ofObject:(AVPlayerItem *)item change:(NSDictionary *)change context:(void *)context {
    (void)path; (void)change; (void)context;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![g_view isKindOfClass:AVPlayerView.class] || ((AVPlayerView *)g_view).player.currentItem != item || g_state != WAITING) return;
        if (item.status == AVPlayerItemStatusFailed) set_state(FAILED);
        else if (item.status == AVPlayerItemStatusReadyToPlay) { g_view.hidden = NO; set_state(SHOWN); }
    });
}

// The player stays here; what its links lead to opens in the browser.
- (void)webView:(WKWebView *)web decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    (void)web;
    BOOL away = action.navigationType == WKNavigationTypeLinkActivated;
    if (away && [action.request.URL.scheme isEqualToString:@"https"]) [NSWorkspace.sharedWorkspace openURL:action.request.URL];
    decide(away ? WKNavigationActionPolicyCancel : WKNavigationActionPolicyAllow);
}

- (WKWebView *)webView:(WKWebView *)web createWebViewWithConfiguration:(WKWebViewConfiguration *)config forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
    (void)web; (void)config; (void)features;
    if ([action.request.URL.scheme isEqualToString:@"https"]) [NSWorkspace.sharedWorkspace openURL:action.request.URL];
    return nil;
}
@end

static AVPlayerItem *g_item;

void relay_player_stop(void) {
    @autoreleasepool {
        if (g_item) { [g_item removeObserver:g_player forKeyPath:@"status"]; g_item = nil; }
        if ([g_view isKindOfClass:AVPlayerView.class]) { [((AVPlayerView *)g_view).player pause]; ((AVPlayerView *)g_view).player = nil; }
        if ([g_view isKindOfClass:WKWebView.class]) [(WKWebView *)g_view stopLoading];
        if (g_keys) { [NSEvent removeMonitor:g_keys]; g_keys = nil; }
        NSWindow *window = g_view.window;
        [g_view removeFromSuperview];
        g_view = nil;
        g_state = NOTHING;
        [window makeFirstResponder:relay_mac_canvas()];
    }
}

// Points from the top left of the window.
void relay_player_place(double x, double y, double w, double h) {
    NSView *canvas = g_view.superview;
    if (canvas) g_view.frame = NSMakeRect(x, canvas.isFlipped ? y : canvas.bounds.size.height - y - h, w, h);
}

// `page` is 1 for a page to embed instead of a file.
void relay_player_open(const uint8_t *address, size_t len, int32_t page) {
    @autoreleasepool {
        relay_player_stop();
        NSString *target = [[NSString alloc] initWithBytes:address length:len encoding:NSUTF8StringEncoding];
        NSView *canvas = relay_mac_canvas();
        if (!canvas) return;
        if (!g_player) g_player = [RelayPlayer new];
        if (page) {
            NSURL *url = [NSURL URLWithString:target];
            if (![url.scheme isEqualToString:@"https"] || !url.host) { set_state(FAILED); return; }
            WKWebViewConfiguration *config = [WKWebViewConfiguration new];
            config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
            config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
            config.preferences.elementFullscreenEnabled = YES;
            WKWebView *web = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:config];
            web.navigationDelegate = g_player;
            web.UIDelegate = g_player;
            NSString *source = [[url.absoluteString stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"] stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
            // Players refuse to start without a page around them that has an address, and with their own.
            [web loadHTMLString:[NSString stringWithFormat:@"<body style='margin:0;background:#000'><iframe src=\"%@\" style='border:0;width:100vw;height:100vh' allow='autoplay; fullscreen; encrypted-media; picture-in-picture' allowfullscreen></iframe>", source]
                        baseURL:[NSURL URLWithString:@"https://relay.invalid/"]];
            g_view = web;
            g_state = SHOWN;
        } else {
            AVURLAsset *asset = relay_asset(target);
            if (!asset) { set_state(FAILED); return; }
            g_item = [AVPlayerItem playerItemWithAsset:asset];
            [g_item addObserver:g_player forKeyPath:@"status" options:0 context:nil];
            AVPlayerView *view = [AVPlayerView new];
            view.controlsStyle = AVPlayerViewControlsStyleFloating;
            view.showsFullScreenToggleButton = YES;
            view.allowsPictureInPicturePlayback = YES;
            view.player = [AVPlayer playerWithPlayerItem:g_item];
            view.hidden = YES;
            g_view = view;
            g_state = WAITING;
            [view.player play];
        }
        [canvas addSubview:g_view];
        // Once clicked, the video has the keyboard.
        g_keys = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
            if (e.keyCode != 53 || !g_view || e.window != g_view.window) return e;
            set_state(LEFT);
            return nil;
        }];
    }
}

int32_t relay_player_state(void) { return g_state; }
