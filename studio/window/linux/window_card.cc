// Quick save's window moves on Linux (studio/lib/window.dart says what they
// are for). Studio's one window becomes a small card in the middle of the
// screen the person is working on, in front, asking for the keyboard; then
// goes back to where it was and hands the keyboard back.
//
// On X11 all of that is allowed, as far as the window manager agrees. On
// Wayland no app may place itself or know where other windows are, and none
// takes the keyboard unasked: the window only asks to be shown (GNOME then
// says "DUH Studio is ready", KDE highlights it), and the card opens inside
// it, wherever it is.

#include "window_card.h"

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

void on_call(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* name = fl_method_call_get_name(call);
  g_autoptr(FlValue) result = nullptr;
  if (g_strcmp0(name, "becomeCard") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    FlValue* w = fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, "width") : nullptr;
    FlValue* h = fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, "height") : nullptr;
    gint width = w != nullptr && fl_value_get_type(w) == FL_VALUE_TYPE_FLOAT ? gint(fl_value_get_float(w)) : 460;
    gint height = h != nullptr && fl_value_get_type(h) == FL_VALUE_TYPE_FLOAT ? gint(fl_value_get_float(h)) : 300;
    bool moved = false;
#ifdef GDK_WINDOWING_X11
    if (on_x11()) moved = become_card(width, height);
#endif
    // Wayland: be shown, if the desktop agrees; the card opens inside.
    if (!moved && !gtk_window_is_active(card.window)) gtk_window_present(card.window);
    result = fl_value_new_bool(moved);
  } else if (g_strcmp0(name, "back") == 0) {
#ifdef GDK_WINDOWING_X11
    back();
#endif
    result = fl_value_new_null();
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, result, nullptr);
}

}  // namespace

void window_card_register(GtkWindow* window, FlView* view) {
  card.window = window;
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  card.channel = fl_method_channel_new(messenger, "dev.duh.studio/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(card.channel, on_call, nullptr, nullptr);
}
