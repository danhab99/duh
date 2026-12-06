// Quick save's window moves on Linux (studio/lib/window.dart says what they
// are for). Studio's one window becomes a small card in the middle of the
// screen the person is working on, in front, asking for the keyboard; then
// goes back to where it was and hands the keyboard back.
//
// On X11 all of that is allowed, as far as the window manager agrees; a
// tiling one may keep it tiled, which its own rules can change.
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
#endif

namespace {

struct Card {
  GtkWindow* window = nullptr;
  FlMethodChannel* channel = nullptr;
  // Where the window was before it became the card.
  bool is_card = false;
  gint x = 0, y = 0, width = 0, height = 0;
  bool maximized = false, iconified = false;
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
  if (card.maximized) gtk_window_unmaximize(window);
  if (card.iconified) gtk_window_deiconify(window);

  GdkRectangle area;
  gdk_monitor_get_workarea(working_monitor(display, card.before), &area);
  gtk_window_resize(window, width, height);
  gtk_window_move(window, area.x + (area.width - width) / 2, area.y + (area.height - height) / 2);
  gtk_window_set_keep_above(window, TRUE);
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
  gtk_window_set_keep_above(window, FALSE);
  gtk_window_resize(window, card.width, card.height);
  gtk_window_move(window, card.x, card.y);
  if (card.maximized) gtk_window_maximize(window);
  if (card.iconified) {
    gtk_window_iconify(window);
  } else if (card.before != nullptr) {
    gdk_window_focus(card.before, now());
  }
  g_clear_object(&card.before);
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
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  card.channel = fl_method_channel_new(messenger, "dev.duh.studio/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(card.channel, on_call, nullptr, nullptr);
}
