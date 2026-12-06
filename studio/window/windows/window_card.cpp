// Quick save's window moves on Windows (studio/lib/window.dart says what
// they are for). Studio's one window becomes a small card in the middle of
// the monitor with the window in use, on top, asking for the keyboard; then
// goes back to where it was and gives the keyboard back.
//
// Windows only lets the app the person last typed in take the keyboard,
// unless Alt is pressed, so Studio presses Alt around asking (as many apps
// do; Alt goes up after Studio has the keyboard, so the editor doesn't open
// its menu). If Windows still says no, the card stays on top, its taskbar
// button flashes, and a notification says it's there: clicking that is
// what lets Studio come forward.
//
// When the person shouldn't be interrupted (Focus Assist, a presentation,
// a full-screen app or game), no card comes forward: only the notification,
// which Windows holds back as it does every app's. Windows' notifications
// from an app that isn't registered with it have no buttons, so the card
// itself stays inside Studio, which the notification opens.

#include "window_card.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>
#include <shellapi.h>

#include <memory>
#include <string>

namespace {

using Channel = flutter::MethodChannel<flutter::EncodableValue>;

// What the tray icon sends the notification window.
const UINT kTrayMessage = WM_APP + 1;
// The app's icon, in Runner.rc (resource.h: IDI_APP_ICON).
const int kAppIcon = 101;

struct Card {
  HWND window = nullptr;
  std::unique_ptr<Channel> channel;
  bool is_card = false;
  // Where the window was, and the window that had the keyboard.
  WINDOWPLACEMENT placement = {};
  HWND before = nullptr;
  // What the card says.
  std::wstring title, subtitle;
  // The notification: a tray icon, and a window to hear about clicks.
  HWND tray_window = nullptr;
  bool notified = false;
};

Card card;

std::wstring Wide(const std::string& s) {
  if (s.empty()) return std::wstring();
  int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring out(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), n);
  return out;
}

const flutter::EncodableValue* Field(const flutter::EncodableValue* args, const char* key) {
  const auto* map = std::get_if<flutter::EncodableMap>(args);
  if (map == nullptr) return nullptr;
  auto it = map->find(flutter::EncodableValue(key));
  return it == map->end() ? nullptr : &it->second;
}

double Number(const flutter::EncodableValue* args, const char* key, double otherwise) {
  const auto* value = Field(args, key) != nullptr ? std::get_if<double>(Field(args, key)) : nullptr;
  return value != nullptr ? *value : otherwise;
}

std::wstring Text(const flutter::EncodableValue* args, const char* key) {
  const auto* value = Field(args, key) != nullptr ? std::get_if<std::string>(Field(args, key)) : nullptr;
  return value != nullptr ? Wide(*value) : std::wstring();
}

void SendAction(const char* action) {
  if (!card.channel) return;
  card.channel->InvokeMethod("action", std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                                           {flutter::EncodableValue("action"), flutter::EncodableValue(action)},
                                           {flutter::EncodableValue("message"), flutter::EncodableValue("")},
                                       }));
}

// The person shouldn't be interrupted: Focus Assist's quiet hours, a
// presentation, or a full-screen app or game.
bool Quiet() {
  QUERY_USER_NOTIFICATION_STATE state;
  if (FAILED(SHQueryUserNotificationState(&state))) return false;
  return state != QUNS_ACCEPTS_NOTIFICATIONS && state != QUNS_APP;
}

void Open() {
  if (IsIconic(card.window)) ShowWindow(card.window, SW_RESTORE);
  // The person just clicked Studio's notification, which allows this.
  SetForegroundWindow(card.window);
  SendAction("open");
}

LRESULT CALLBACK TrayProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kTrayMessage) {
    switch (LOWORD(lparam)) {
      case NIN_BALLOONUSERCLICK:
      case NIN_SELECT:
      case NIN_KEYSELECT:
      case WM_LBUTTONUP:
        Open();
        return 0;
    }
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

NOTIFYICONDATAW TrayIcon() {
  NOTIFYICONDATAW icon = {};
  icon.cbSize = sizeof(NOTIFYICONDATAW);
  icon.hWnd = card.tray_window;
  icon.uID = 1;
  return icon;
}

void Notify() {
  if (card.tray_window == nullptr) {
    WNDCLASSW cls = {};
    cls.lpfnWndProc = TrayProc;
    cls.hInstance = GetModuleHandleW(nullptr);
    cls.lpszClassName = L"DUH Studio quick save";
    RegisterClassW(&cls);
    card.tray_window = CreateWindowExW(0, cls.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
                                       cls.hInstance, nullptr);
    if (card.tray_window == nullptr) return;
  }
  NOTIFYICONDATAW icon = TrayIcon();
  if (!card.notified) {
    icon.uFlags = NIF_ICON | NIF_TIP | NIF_MESSAGE;
    icon.uCallbackMessage = kTrayMessage;
    icon.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(kAppIcon));
    wcsncpy_s(icon.szTip, L"DUH Studio", _TRUNCATE);
    if (!Shell_NotifyIconW(NIM_ADD, &icon)) return;
    icon.uVersion = NOTIFYICON_VERSION_4;
    Shell_NotifyIconW(NIM_SETVERSION, &icon);
    card.notified = true;
    icon = TrayIcon();
  }
  icon.uFlags = NIF_INFO;
  icon.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON;
  wcsncpy_s(icon.szInfoTitle, card.title.c_str(), _TRUNCATE);
  std::wstring body = card.subtitle + L" Click to save it in DUH Studio.";
  wcsncpy_s(icon.szInfo, body.c_str(), _TRUNCATE);
  Shell_NotifyIconW(NIM_MODIFY, &icon);
}

void Withdraw() {
  if (!card.notified) return;
  NOTIFYICONDATAW icon = TrayIcon();
  Shell_NotifyIconW(NIM_DELETE, &icon);
  card.notified = false;
}

void PressAlt(bool down) {
  INPUT alt = {};
  alt.type = INPUT_KEYBOARD;
  alt.ki.wVk = VK_MENU;
  alt.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
  SendInput(1, &alt, sizeof(INPUT));
}

// Returns whether Studio got the keyboard.
bool BecomeCard(double width, double height) {
  HWND active = GetForegroundWindow();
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
  card.is_card = true;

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
  return focused;
}

// Show the card the best way Windows allows. Returns where it went:
// "window", "inside" or "elsewhere" (studio/lib/window.dart, CardPlace).
const char* ShowCard(double width, double height) {
  if (card.is_card) return "window";
  // Studio is the window in use: the card opens inside it.
  if (GetForegroundWindow() == card.window) return "inside";
  if (Quiet()) {
    Notify();
    return "elsewhere";
  }
  if (!BecomeCard(width, height)) Notify();
  return "window";
}

void Back() {
  Withdraw();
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

}  // namespace

void WindowCardRegister(flutter::BinaryMessenger* messenger, HWND window) {
  card.window = window;
  card.channel = std::make_unique<Channel>(messenger, "dev.duh.studio/window", &flutter::StandardMethodCodec::GetInstance());
  card.channel->SetMethodCallHandler([](const flutter::MethodCall<flutter::EncodableValue>& call,
                                        std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    const flutter::EncodableValue* args = call.arguments();
    if (call.method_name() == "becomeCard") {
      card.title = Text(args, "title");
      card.subtitle = Text(args, "subtitle");
      result->Success(flutter::EncodableValue(ShowCard(Number(args, "width", 460), Number(args, "height", 250))));
    } else if (call.method_name() == "updateCard") {
      card.title = Text(args, "title");
      card.subtitle = Text(args, "subtitle");
      if (card.notified) Notify();
      result->Success();
    } else if (call.method_name() == "back") {
      Back();
      result->Success();
    } else if (call.method_name() == "prepare") {
      // Nothing to ask for on Windows.
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}
