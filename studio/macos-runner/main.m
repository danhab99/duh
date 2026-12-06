// DUH Studio's window on macOS.
//
// Flutter's own macOS template is Swift and a .xib, which only Xcode can
// build. This does the same job in one file that clang alone compiles: an
// application with a menu, and one window showing Flutter's view. Flutter
// finds the app's code in Frameworks/App.framework and passes the command
// line on to Dart by itself.

#import <Cocoa/Cocoa.h>
#import <FlutterMacOS/FlutterMacOS.h>

#import "window_card.h"

@interface AppDelegate : FlutterAppDelegate
@end

@implementation AppDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender {
  return YES;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication*)app {
  return YES;
}
@end

static NSMenu* AddMenu(NSMenu* bar, NSString* title) {
  NSMenuItem* item = [bar addItemWithTitle:title action:nil keyEquivalent:@""];
  NSMenu* menu = [[NSMenu alloc] initWithTitle:title];
  item.submenu = menu;
  return menu;
}

int main(int argc, const char* argv[]) {
  @autoreleasepool {
    NSApplication* app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];

    // The application holds its delegate, and the delegate its window,
    // weakly; these keep them alive. The engine looks for the delegate as it
    // starts, so it's set before there is a Flutter view.
    static AppDelegate* delegate;
    static NSWindow* window;
    delegate = [[AppDelegate alloc] init];
    app.delegate = delegate;

    NSMenu* bar = [[NSMenu alloc] initWithTitle:@""];
    NSMenu* appMenu = AddMenu(bar, @"DUH Studio");
    [appMenu addItemWithTitle:@"About DUH Studio"
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide DUH Studio" action:@selector(hide:) keyEquivalent:@"h"];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit DUH Studio" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenu* windowMenu = AddMenu(bar, @"Window");
    [windowMenu addItemWithTitle:@"Minimize"
                          action:@selector(performMiniaturize:)
                   keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    app.mainMenu = bar;
    app.windowsMenu = windowMenu;

    NSSize size = NSMakeSize(1280, 720);
    window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.releasedWhenClosed = NO;
    window.contentViewController = [[FlutterViewController alloc] initWithProject:nil];
    // Taking on a view controller shrinks the window to its empty view.
    [window setContentSize:size];
    [window center];
    delegate.mainFlutterWindow = window;
    // Quick save turns this window into its card and back (window_card.m).
    WindowCardRegister(window, (FlutterViewController*)window.contentViewController);

    [window makeKeyAndOrderFront:nil];
    [app activateIgnoringOtherApps:YES];
    [app run];
  }
  return 0;
}
