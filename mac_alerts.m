// Notification Center for a signed app bundle. Clicks wait here until the app asks for them.
#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>

@interface PlatformAlerts : NSObject <UNUserNotificationCenterDelegate>
@property(readonly) NSMutableArray<NSString *> *clicks;
@end

@implementation PlatformAlerts
- (instancetype)init {
    if ((self = [super init])) _clicks = [NSMutableArray new];
    return self;
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)notification withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    (void)center; (void)notification;
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList | UNNotificationPresentationOptionSound);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:(void (^)(void))done {
    (void)center;
    NSString *key = response.notification.request.content.userInfo[@"key"];
    if (key.length && [response.actionIdentifier isEqual:UNNotificationDefaultActionIdentifier]) {
        @synchronized(self) { [self.clicks addObject:key]; }
    }
    done();
}
@end

// The center doesn't keep its delegate. It throws outside a bundle.
static PlatformAlerts *alerts(void) {
    static PlatformAlerts *one;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!NSBundle.mainBundle.bundleIdentifier) return;
        one = [PlatformAlerts new];
        UNUserNotificationCenter.currentNotificationCenter.delegate = one;
    });
    return one;
}

static NSString *text(const uint8_t *bytes, size_t n) {
    return [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// 0 when macOS refuses. The first alert asks the owner, and shows once they agree.
int32_t platform_alert_show(const uint8_t *key, size_t key_n, const uint8_t *title, size_t title_n, const uint8_t *body, size_t body_n) {
    @autoreleasepool {
        if (!alerts()) return 0;
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = text(title, title_n);
        content.body = text(body, body_n);
        content.sound = UNNotificationSound.defaultSound;
        content.userInfo = @{@"key": text(key, key_n)};
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:nil];
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        dispatch_semaphore_t answered = dispatch_semaphore_create(0);
        __block BOOL refused = NO;
        [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound completionHandler:^(BOOL granted, NSError *error) {
            (void)error;
            if (!granted) { refused = YES; dispatch_semaphore_signal(answered); return; }
            [center addNotificationRequest:request withCompletionHandler:^(NSError *failed) { refused = failed != nil; dispatch_semaphore_signal(answered); }];
        }];
        // The question can stay open for as long as the owner likes.
        return dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) || !refused;
    }
}

// The next clicked alert's key, or 0.
uint64_t platform_alert_take_click(uint8_t *out, size_t room) {
    @autoreleasepool {
        PlatformAlerts *all = alerts();
        if (!all) return 0;
        NSData *key;
        @synchronized(all) {
            key = [all.clicks.firstObject dataUsingEncoding:NSUTF8StringEncoding];
            if (key) [all.clicks removeObjectAtIndex:0];
        }
        if (!key || key.length > room) return 0;
        memcpy(out, key.bytes, key.length);
        return key.length;
    }
}
