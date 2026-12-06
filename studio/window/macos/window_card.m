// Quick save's window moves on macOS (studio/lib/window.dart says what they
// are for). Studio's one window becomes a small card in the middle of the
// screen the person is working on, floating above other apps, asking for
// the keyboard; then goes back to where it was and hands the keyboard back
// to the app that had it.
//
// Since macOS 14, asking for the keyboard is a request the system may turn
// down. The deprecated way to ask is used, as other apps found the new one
// says no more often. If it's refused, the card floats above and waits,
// and a notification with Save and Open DUH Studio buttons says it's
// there. Permission to notify is asked when quick save is turned on, not
// in the middle of someone's work. Notifications follow the person's Focus
// modes by themselves; nothing tells an app like Studio whether one is on.

#import "window_card.h"

#import <UserNotifications/UserNotifications.h>

static NSWindow* cardWindow;
static FlutterMethodChannel* channel;
static BOOL isCard;
// Where the window was, and the app that had the keyboard.
static NSRect savedFrame;
static NSWindowLevel savedLevel;
static BOOL wasZoomed, wasMiniaturized;
static NSRunningApplication* before;
// The notification, and what it says.
static NSString* const kNotification = @"dev.duh.studio.quick-save";
static NSString* title = @"";
static NSString* subtitle = @"";
static BOOL notified;

static void SendAction(NSString* action) {
  dispatch_async(dispatch_get_main_queue(), ^{
    [channel invokeMethod:@"action" arguments:@{@"action" : action, @"message" : @""}];
  });
}

static void Activate(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
  [cardWindow makeKeyAndOrderFront:nil];
}

@interface CardNotifications : NSObject <UNUserNotificationCenterDelegate>
@end

@implementation CardNotifications
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
    didReceiveNotificationResponse:(UNNotificationResponse*)response
             withCompletionHandler:(void (^)(void))completionHandler {
  NSString* action = response.actionIdentifier;
  if ([action isEqualToString:@"SAVE"]) {
    SendAction(@"save");
  } else if (![action isEqualToString:UNNotificationDismissActionIdentifier]) {
    // Clicked, or Open DUH Studio: macOS lets Studio forward for that.
    dispatch_async(dispatch_get_main_queue(), ^{
      Activate();
    });
    SendAction(@"open");
  }
  completionHandler();
}

- (void)userNotificationCenter:(UNUserNotificationCenter*)center
       willPresentNotification:(UNNotification*)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
  completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}
@end

// The notification center, set up once. Nil when Studio isn't running as
// an app bundle, where asking for it would throw.
static UNUserNotificationCenter* Center(void) {
  if (NSBundle.mainBundle.bundleIdentifier == nil) return nil;
  static CardNotifications* delegate;
  UNUserNotificationCenter* center = UNUserNotificationCenter.currentNotificationCenter;
  if (delegate == nil) {
    delegate = [[CardNotifications alloc] init];
    center.delegate = delegate;
    UNNotificationAction* save = [UNNotificationAction actionWithIdentifier:@"SAVE"
                                                                      title:@"Save"
                                                                    options:UNNotificationActionOptionNone];
    UNNotificationAction* open = [UNNotificationAction actionWithIdentifier:@"OPEN"
                                                                      title:@"Open DUH Studio"
                                                                    options:UNNotificationActionOptionForeground];
    UNNotificationCategory* category = [UNNotificationCategory categoryWithIdentifier:@"QUICK_SAVE"
                                                                              actions:@[ save, open ]
                                                                    intentIdentifiers:@[]
                                                                              options:0];
    [center setNotificationCategories:[NSSet setWithObject:category]];
  }
  return center;
}

static void Prepare(void) {
  [Center() requestAuthorizationWithOptions:UNAuthorizationOptionAlert
                          completionHandler:^(BOOL granted, NSError* error){
                          }];
}

static void Notify(void) {
  UNUserNotificationCenter* center = Center();
  if (center == nil) return;
  UNMutableNotificationContent* content = [[UNMutableNotificationContent alloc] init];
  content.title = title;
  content.body = subtitle;
  content.categoryIdentifier = @"QUICK_SAVE";
  [center addNotificationRequest:[UNNotificationRequest requestWithIdentifier:kNotification
                                                                      content:content
                                                                      trigger:nil]
           withCompletionHandler:nil];
  notified = YES;
}

static void Withdraw(void) {
  if (!notified) return;
  notified = NO;
  [Center() removeDeliveredNotificationsWithIdentifiers:@[ kNotification ]];
  [Center() removePendingNotificationRequestsWithIdentifiers:@[ kNotification ]];
}

static void BecomeCard(CGFloat width, CGFloat height) {
  before = NSWorkspace.sharedWorkspace.frontmostApplication;
  savedFrame = cardWindow.frame;
  savedLevel = cardWindow.level;
  wasZoomed = cardWindow.isZoomed;
  wasMiniaturized = cardWindow.isMiniaturized;
  if (wasMiniaturized) [cardWindow deminiaturize:nil];

  // The screen with the window that has the keyboard.
  NSScreen* screen = NSScreen.mainScreen ?: cardWindow.screen;
  NSRect area = screen.visibleFrame;
  NSRect frame = [cardWindow frameRectForContentRect:NSMakeRect(0, 0, width, height)];
  frame.origin.x = NSMidX(area) - frame.size.width / 2;
  frame.origin.y = NSMidY(area) - frame.size.height / 2;
  cardWindow.level = NSFloatingWindowLevel;
  [cardWindow setFrame:frame display:YES animate:NO];
  [cardWindow orderFrontRegardless];
  Activate();
  isCard = YES;
  // A moment later: if macOS said no, the card floats and waits, and the
  // notification says it's there.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    if (isCard && !NSApp.isActive && !notified) Notify();
  });
}

// Show the card the best way macOS allows. Returns where it went:
// "window" or "inside" (studio/lib/window.dart, CardPlace).
static NSString* ShowCard(CGFloat width, CGFloat height) {
  if (isCard) return @"window";
  // Studio is the window in use: the card opens inside it.
  if (NSApp.isActive && cardWindow.isKeyWindow) return @"inside";
  BecomeCard(width, height);
  return @"window";
}

static void Back(void) {
  Withdraw();
  if (!isCard) return;
  isCard = NO;
  cardWindow.level = savedLevel;
  [cardWindow setFrame:savedFrame display:YES animate:NO];
  if (wasZoomed && !cardWindow.isZoomed) [cardWindow zoom:nil];
  if (wasMiniaturized) {
    [cardWindow miniaturize:nil];
  } else if (before != nil && ![before isEqual:NSRunningApplication.currentApplication]) {
    // macOS 14 and later want the active app to hand over first. Asked by
    // name, so this builds with any SDK.
    SEL yield = NSSelectorFromString(@"yieldActivationToApplication:");
    if ([NSApp respondsToSelector:yield]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
      [NSApp performSelector:yield withObject:before];
#pragma clang diagnostic pop
    }
    [before activateWithOptions:0];
  }
  before = nil;
}

static id Field(id args, NSString* key) {
  return [args isKindOfClass:[NSDictionary class]] ? ((NSDictionary*)args)[key] : nil;
}

static CGFloat Number(id args, NSString* key, CGFloat otherwise) {
  id value = Field(args, key);
  return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : otherwise;
}

static NSString* Text(id args, NSString* key) {
  id value = Field(args, key);
  return [value isKindOfClass:[NSString class]] ? value : @"";
}

void WindowCardRegister(NSWindow* window, FlutterViewController* controller) {
  cardWindow = window;
  channel = [FlutterMethodChannel methodChannelWithName:@"dev.duh.studio/window"
                                        binaryMessenger:controller.engine.binaryMessenger];
  [channel setMethodCallHandler:^(FlutterMethodCall* call, FlutterResult result) {
    if ([call.method isEqualToString:@"becomeCard"]) {
      title = Text(call.arguments, @"title");
      subtitle = Text(call.arguments, @"subtitle");
      result(ShowCard(Number(call.arguments, @"width", 460), Number(call.arguments, @"height", 250)));
    } else if ([call.method isEqualToString:@"updateCard"]) {
      title = Text(call.arguments, @"title");
      subtitle = Text(call.arguments, @"subtitle");
      if (notified) Notify();
      result(nil);
    } else if ([call.method isEqualToString:@"back"]) {
      Back();
      result(nil);
    } else if ([call.method isEqualToString:@"prepare"]) {
      Prepare();
      result(nil);
    } else {
      result(FlutterMethodNotImplemented);
    }
  }];
  // Set up now, so a click on a notification from before is heard.
  Center();
}
