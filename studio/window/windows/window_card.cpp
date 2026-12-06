// Quick save's window moves on Windows (studio/lib/window.dart says what
// they are for). Studio's one window becomes a small card in the middle of
// the monitor with the window in use, on top, asking for the keyboard; then
// goes back to where it was and gives the keyboard back.
//
// Windows only lets the app the person last typed in take the keyboard,
// unless Alt is pressed, so Studio presses Alt around asking (as many apps
// do; Alt goes up after Studio has the keyboard, so the editor doesn't open
// its menu). If Windows still says no, the card stays on top and its
// taskbar button flashes.

#include "window_card.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>

#include <memory>

namespace {

using Channel = flutter::MethodChannel<flutter::EncodableValue>;

struct Card {
  HWND window = nullptr;
  std::unique_ptr<Channel> channel;
  bool is_card = false;
  // Where the window was, and the window that had the keyboard.
  WINDOWPLACEMENT placement = {};
  HWND before = nullptr;
};

Card card;

void PressAlt(bool down) {
  INPUT alt = {};
  alt.type = INPUT_KEYBOARD;
  alt.ki.wVk = VK_MENU;
  alt.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
  SendInput(1, &alt, sizeof(INPUT));
}

bool BecomeCard(double width, double height) {
  if (card.is_card) return true;
  HWND active = GetForegroundWindow();
  // Studio is the window in use: the card opens inside it.
  if (active == card.window) return false;
  card.before = active;
  card.placement = {};
  card.placement.length = sizeof(WINDOWPLACEMENT);
  GetWindowPlacement(card.window, &card.placement);
  if (IsIconic(card.window) || IsZoomed(card.window)) ShowWindow(card.window, SW_RESTORE);

  HMONITOR monitor = MonitorFromWindow(active != nullptr ? active : card.window, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info = {};
  info.cbSize = sizeof(MONITORINFO);
  GetMonitorInfoW(monitor, &info);
  const double scale = FlutterDesktopGetDpiForMonitor(monitor) / 96.0;
  // The card's size is for Flutter's view, inside the window's frame.
  RECT outer, inner;
  GetWindowRect(card.window, &outer);
  GetClientRect(card.window, &inner);
  const int w = static_cast<int>(width * scale) + (outer.right - outer.left) - (inner.right - inner.left);
  const int h = static_cast<int>(height * scale) + (outer.bottom - outer.top) - (inner.bottom - inner.top);
  const RECT& area = info.rcWork;
  const int x = area.left + (area.right - area.left - w) / 2;
  const int y = area.top + (area.bottom - area.top - h) / 2;
  SetWindowPos(card.window, HWND_TOPMOST, x, y, w, h, SWP_SHOWWINDOW);

  PressAlt(true);
  const bool focused = SetForegroundWindow(card.window);
  PressAlt(false);
  if (!focused) {
    FLASHWINFO flash = {};
    flash.cbSize = sizeof(FLASHWINFO);
    flash.hwnd = card.window;
    flash.dwFlags = FLASHW_ALL | FLASHW_TIMERNOFG;
    FlashWindowEx(&flash);
  }
  card.is_card = true;
  return true;
}

void Back() {
  if (!card.is_card) return;
  card.is_card = false;
  SetWindowPos(card.window, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
  SetWindowPlacement(card.window, &card.placement);
  // Studio has the keyboard now, so Windows lets it hand it on.
  if (card.placement.showCmd != SW_SHOWMINIMIZED && card.before != nullptr && IsWindow(card.before)) {
    SetForegroundWindow(card.before);
  }
  card.before = nullptr;
}

double Number(const flutter::EncodableValue* args, const char* key, double otherwise) {
  const auto* map = std::get_if<flutter::EncodableMap>(args);
  if (map == nullptr) return otherwise;
  auto it = map->find(flutter::EncodableValue(key));
  if (it == map->end()) return otherwise;
  const auto* value = std::get_if<double>(&it->second);
  return value != nullptr ? *value : otherwise;
}

}  // namespace

void WindowCardRegister(flutter::BinaryMessenger* messenger, HWND window) {
  card.window = window;
  card.channel = std::make_unique<Channel>(messenger, "dev.duh.studio/window", &flutter::StandardMethodCodec::GetInstance());
  card.channel->SetMethodCallHandler([](const flutter::MethodCall<flutter::EncodableValue>& call,
                                        std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    if (call.method_name() == "becomeCard") {
      result->Success(flutter::EncodableValue(BecomeCard(Number(call.arguments(), "width", 460), Number(call.arguments(), "height", 250))));
    } else if (call.method_name() == "back") {
      Back();
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}
