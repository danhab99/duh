// Quick save's window moves on macOS: see window_card.m.
#import <Cocoa/Cocoa.h>
#import <FlutterMacOS/FlutterMacOS.h>

// Answers the "dev.duh.studio/window" channel for this window.
void WindowCardRegister(NSWindow* window, FlutterViewController* controller);
