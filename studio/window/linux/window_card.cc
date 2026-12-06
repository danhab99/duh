// Quick save's window moves on Linux (studio/lib/window.dart says what they
// are for). Studio's one window becomes a small card in the middle of the
// screen the person is working on, in front, asking for the keyboard; then
// goes back to where it was and hands the keyboard back.
//
// On X11 all of that is allowed, as far as the window manager agrees. A
// tiling one (i3, bspwm…) ignores a tiled window's size and place, so the
// card says what it is the standard way: it's a dialog, which they float.
// They read that only when a window appears, so the window hides, becomes a
// dialog and shows again (on the workspace in use, where the card belongs),
// and the other way round afterwards, back on its own workspace: by name
// through i3's own socket when it's i3 (which deletes a workspace once it's
// empty, so its number can mean another by then), else by number.
//
// If the window manager doesn't give it the keyboard, a notification with
// a Save button follows (notify.cc).
//
// On Wayland no app may place itself or know where other windows are, and
// none takes the keyboard unasked. Where the desktop lets an app put a card
// over everything (KDE, Sway, Hyprland: wlr-layer-shell), Studio shows a
// card of its own there (overlay_card.cc); elsewhere (GNOME) a
// notification, which, clicked, is what lets Studio come forward. Either
// way the card also waits inside Studio.
//
// In Do Not Disturb no card comes forward anywhere: only the notification,
// which the desktop keeps for later.

#include "window_card.h"

#include "card_text.h"
#include "notify.h"
#include "overlay_card.h"

#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <cstdint>
#include <cstring>
#endif

namespace {

struct Card {
  GtkWindow* window = nullptr;
  FlMethodChannel* channel = nullptr;
  // Where the window was before it became the card.
  bool is_card = false;
  gint x = 0, y = 0, width = 0, height = 0;
  bool maximized = false, iconified = false;
  // Its workspace (_NET_WM_DESKTOP) and that workspace's name, to go back to.
  guint32 desktop = 0;
  bool has_desktop = false;
  gchar* desktop_name = nullptr;
  // Shown again after being the card; the rest happens once it's mapped.
  bool going_home = false;
  // The window that had the keyboard, to give it back.
  GdkWindow* before = nullptr;
  // What the card says, and whether a notification is showing it.
  CardText text;
  bool notified = false;
};

Card card;

#ifdef GDK_WINDOWING_X11
bool on_x11() { return GDK_IS_X11_DISPLAY(gtk_widget_get_display(GTK_WIDGET(card.window))); }

guint32 now() { return gdk_x11_get_server_time(gtk_widget_get_window(GTK_WIDGET(card.window))); }

// The monitor the person is working on: the one with the window that has
// the keyboard, else the one with the pointer.
GdkMonitor* working_monitor(GdkDisplay* display, GdkWindow* active) {
  if (active != nullptr) return gdk_display_get_monitor_at_window(display, active);
  GdkDevice* pointer = gdk_seat_get_pointer(gdk_display_get_default_seat(display));
  gint px = 0, py = 0;
  gdk_device_get_position(pointer, nullptr, &px, &py);
  return gdk_display_get_monitor_at_point(display, px, py);
}

// A property of the root window, as bytes; null if it isn't set.
GBytes* root_property(const char* name) {
  GdkAtom type;
  gint format = 0, length = 0;
  guchar* data = nullptr;
  if (!gdk_property_get(gdk_get_default_root_window(), gdk_atom_intern(name, FALSE), GDK_NONE, 0, 1 << 16, FALSE,
                        &type, &format, &length, &data) ||
      data == nullptr) {
    return nullptr;
  }
  return g_bytes_new_take(data, length);
}

// The name of workspace number `index` (_NET_DESKTOP_NAMES: names one after
// another, each ending in a zero byte).
gchar* desktop_name(guint32 index) {
  g_autoptr(GBytes) names = root_property("_NET_DESKTOP_NAMES");
  if (names == nullptr) return nullptr;
  gsize size = 0;
  const char* at = static_cast<const char*>(g_bytes_get_data(names, &size));
  const char* end = at + size;
  for (guint32 i = 0; at < end; i++) {
    gsize n = strnlen(at, end - at);
    if (i == index) return g_strndup(at, n);
    at += n + 1;
  }
  return nullptr;
}

// Run an i3 command, if i3 is the window manager (it says where its socket
// is on the root window). The reply isn't needed.
bool i3_command(const gchar* command) {
  g_autoptr(GBytes) path = root_property("I3_SOCKET_PATH");
  if (path == nullptr) return false;
  gsize path_size = 0;
  const char* path_data = static_cast<const char*>(g_bytes_get_data(path, &path_size));
  sockaddr_un address = {};
  address.sun_family = AF_UNIX;
  if (path_size == 0 || path_size >= sizeof(address.sun_path)) return false;
  memcpy(address.sun_path, path_data, path_size);
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return false;
  bool sent = false;
  if (connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0) {
    // "i3-ipc", the payload's length, 0 (RUN_COMMAND), then the payload.
    uint32_t header[2] = {static_cast<uint32_t>(strlen(command)), 0};
    g_autoptr(GByteArray) message = g_byte_array_new();
    g_byte_array_append(message, reinterpret_cast<const guint8*>("i3-ipc"), 6);
    g_byte_array_append(message, reinterpret_cast<const guint8*>(header), sizeof(header));
    g_byte_array_append(message, reinterpret_cast<const guint8*>(command), strlen(command));
    sent = write(fd, message->data, message->len) == static_cast<ssize_t>(message->len);
  }
  close(fd);
  return sent;
}

// Shown again after being the card, and now managed by the window manager:
// back to its own workspace, and the keyboard back to where it was.
gboolean on_map(GtkWidget* widget, GdkEvent*, gpointer) {
  if (!card.going_home) return FALSE;
  card.going_home = false;
  GdkWindow* own = gtk_widget_get_window(widget);
  bool moved = false;
  if (own != nullptr && card.desktop_name != nullptr) {
    g_autofree gchar* name = g_strescape(card.desktop_name, nullptr);
    g_autofree gchar* command = g_strdup_printf("[id=%lu] move container to workspace \"%s\"",
                                                static_cast<gulong>(gdk_x11_window_get_xid(own)), name);
    moved = i3_command(command);
  }
  if (!moved && own != nullptr && card.has_desktop) gdk_x11_window_move_to_desktop(own, card.desktop);
  if (card.iconified) {
    gtk_window_iconify(card.window);
  } else if (card.before != nullptr) {
    gdk_window_focus(card.before, now());
  }
  g_clear_object(&card.before);
  g_clear_pointer(&card.desktop_name, g_free);
  return FALSE;
}

bool become_card(gint width, gint height) {
  GtkWindow* window = card.window;
  if (card.is_card) return true;
  // Studio is the window in use: the card opens inside it.
  if (gtk_window_is_active(window)) return false;

  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  // _NET_ACTIVE_WINDOW. Deprecated only because Wayland has no such thing.
  card.before = gdk_screen_get_active_window(gtk_window_get_screen(window));
  G_GNUC_END_IGNORE_DEPRECATIONS

  GdkWindow* own = gtk_widget_get_window(GTK_WIDGET(window));
  GdkWindowState state = own != nullptr ? gdk_window_get_state(own) : GdkWindowState(0);
  card.maximized = gtk_window_is_maximized(window);
  card.iconified = (state & GDK_WINDOW_STATE_ICONIFIED) != 0;
  gtk_window_get_position(window, &card.x, &card.y);
  gtk_window_get_size(window, &card.width, &card.height);
  card.has_desktop = own != nullptr && gdk_x11_screen_supports_net_wm_hint(
      gtk_window_get_screen(window), gdk_atom_intern_static_string("_NET_WM_DESKTOP"));
  if (card.has_desktop) {
    card.desktop = gdk_x11_window_get_desktop(own);
    g_free(card.desktop_name);
    card.desktop_name = desktop_name(card.desktop);
  }
  if (card.maximized) gtk_window_unmaximize(window);

  GdkRectangle area;
  gdk_monitor_get_workarea(working_monitor(display, card.before), &area);
  gtk_widget_hide(GTK_WIDGET(window));
  gtk_window_set_type_hint(window, GDK_WINDOW_TYPE_HINT_DIALOG);
  gtk_window_resize(window, width, height);
  gtk_window_move(window, area.x + (area.width - width) / 2, area.y + (area.height - height) / 2);
  gtk_window_set_keep_above(window, TRUE);
  gtk_widget_show(GTK_WIDGET(window));
  // Now, by the X server's clock: window managers that hold back windows
  // asking for the keyboard compare this with the person's last input.
  gtk_window_present_with_time(window, now());
  card.is_card = true;
  return true;
}

void back() {
  GtkWindow* window = card.window;
  if (!card.is_card) return;
  card.is_card = false;
  gtk_widget_hide(GTK_WIDGET(window));
  gtk_window_set_type_hint(window, GDK_WINDOW_TYPE_HINT_NORMAL);
  gtk_window_set_keep_above(window, FALSE);
  gtk_window_resize(window, card.width, card.height);
  gtk_window_move(window, card.x, card.y);
  card.going_home = true;  // on_map does the rest
  gtk_widget_show(GTK_WIDGET(window));
  if (card.maximized) gtk_window_maximize(window);
}
#endif

gint number(FlValue* args, const char* key, gint otherwise) {
  FlValue* v = fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, key) : nullptr;
  return v != nullptr && fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT ? gint(fl_value_get_float(v)) : otherwise;
}

void notify() {
  notify_show(card.window, &card.text);
  card.notified = true;
}

#ifdef GDK_WINDOWING_X11
// A moment after asking for the keyboard: if the window manager said no,
// the card stays on top, and a notification says it's there.
gboolean check_focus(gpointer) {
  if (card.is_card && !card.notified && !gtk_window_is_active(card.window)) notify();
  return G_SOURCE_REMOVE;
}
#endif

// Show the card the best way this desktop allows. Returns where it went:
// "window", "inside" or "elsewhere" (studio/lib/window.dart, CardPlace).
const char* show_card(gint width, gint height) {
  // Studio is the window in use: the card opens inside it.
  if (gtk_window_is_active(card.window)) return "inside";
  if (notify_do_not_disturb()) {
    notify();
    return "elsewhere";
  }
#ifdef GDK_WINDOWING_X11
  if (on_x11()) {
    if (!become_card(width, height)) return "inside";
    g_timeout_add(400, check_focus, nullptr);
    return "window";
  }
#endif
  if (overlay_supported()) {
    overlay_show(&card.text, width);
  } else {
    notify();
  }
  return "elsewhere";
}

void on_call(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* name = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  g_autoptr(FlValue) result = nullptr;
  if (g_strcmp0(name, "becomeCard") == 0) {
    card_text_set(&card.text, args);
    result = fl_value_new_string(show_card(number(args, "width", 460), number(args, "height", 250)));
  } else if (g_strcmp0(name, "updateCard") == 0) {
    card_text_set(&card.text, args);
    if (card.notified) notify_show(card.window, &card.text);
    overlay_update(&card.text);
    result = fl_value_new_null();
  } else if (g_strcmp0(name, "back") == 0) {
#ifdef GDK_WINDOWING_X11
    back();
#endif
    overlay_withdraw();
    notify_withdraw();
    card.notified = false;
    result = fl_value_new_null();
  } else if (g_strcmp0(name, "prepare") == 0) {
    // Nothing to ask for on Linux.
    result = fl_value_new_null();
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, result, nullptr);
}

}  // namespace

void card_text_set(CardText* text, FlValue* args) {
  auto get = [](FlValue* map, const char* key) -> gchar* {
    FlValue* v = map != nullptr && fl_value_get_type(map) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(map, key)
                                                                              : nullptr;
    return g_strdup(v != nullptr && fl_value_get_type(v) == FL_VALUE_TYPE_STRING ? fl_value_get_string(v) : "");
  };
  FlValue* colors = fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, "colors") : nullptr;
  struct Field {
    gchar** field;
    FlValue* from;
    const char* key;
  };
  Field all[] = {
      {&text->title, args, "title"},     {&text->subtitle, args, "subtitle"}, {&text->hint, args, "hint"},
      {&text->always, args, "always"},   {&text->never, args, "never"},       {&text->panel, colors, "panel"},
      {&text->text, colors, "text"},     {&text->muted, colors, "muted"},     {&text->faint, colors, "faint"},
      {&text->accent, colors, "accent"}, {&text->on_accent, colors, "onAccent"},
      {&text->line, colors, "line"},     {&text->field, colors, "field"},
  };
  for (Field& a : all) {
    g_free(*a.field);
    *a.field = get(a.from, a.key);
  }
}

void card_send_action(const char* action, const char* message) {
  if (card.channel == nullptr) return;
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "action", fl_value_new_string(action));
  fl_value_set_string_take(args, "message", fl_value_new_string(message));
  fl_method_channel_invoke_method(card.channel, "action", args, nullptr, nullptr, nullptr);
}

void window_card_register(GtkWindow* window, FlView* view) {
  card.window = window;
#ifdef GDK_WINDOWING_X11
  g_signal_connect(window, "map-event", G_CALLBACK(on_map), nullptr);
#endif
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  card.channel = fl_method_channel_new(messenger, "dev.duh.studio/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(card.channel, on_call, nullptr, nullptr);
}
