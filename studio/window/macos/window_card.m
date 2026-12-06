// Quick save's window moves on macOS (studio/lib/window.dart says what they
// are for). Studio's one window becomes a small card in the middle of the
// screen the person is working on, floating above other apps, asking for
// the keyboard; then goes back to where it was and hands the keyboard back
// to the app that had it.
//
// Since macOS 14, asking for the keyboard is a request the system may turn
// down. The deprecated way to ask is used, as other apps found the new one
// says no more often; if it's refused, the card floats above and waits.

#import "window_card.h"

static NSWindow* cardWindow;
static FlutterMethodChannel* channel;
static BOOL isCard;
// Where the window was, and the app that had the keyboard.
static NSRect savedFrame;
static NSWindowLevel savedLevel;
static BOOL wasZoomed, wasMiniaturized;
static NSRunningApplication* before;

static BOOL BecomeCard(CGFloat width, CGFloat height) {
  if (isCard) return YES;
  // Studio is the window in use: the card opens inside it.
  if (NSApp.isActive && cardWindow.isKeyWindow) return NO;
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
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
  [cardWindow makeKeyAndOrderFront:nil];
  isCard = YES;
  return YES;
}

static void Back(void) {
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

static CGFloat Number(id args, NSString* key, CGFloat otherwise) {
  if (![args isKindOfClass:[NSDictionary class]]) return otherwise;
  id value = ((NSDictionary*)args)[key];
  return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : otherwise;
}

void WindowCardRegister(NSWindow* window, FlutterViewController* controller) {
  cardWindow = window;
  channel = [FlutterMethodChannel methodChannelWithName:@"dev.duh.studio/window"
                                        binaryMessenger:controller.engine.binaryMessenger];
  [channel setMethodCallHandler:^(FlutterMethodCall* call, FlutterResult result) {
    if ([call.method isEqualToString:@"becomeCard"]) {
      result(@(BecomeCard(Number(call.arguments, @"width", 460), Number(call.arguments, @"height", 250))));
    } else if ([call.method isEqualToString:@"back"]) {
      Back();
      result(nil);
    } else {
      result(FlutterMethodNotImplemented);
    }
  }];
}
