// Quick save's own card, for Wayland desktops that let an app put a surface
// over everything and give it the keyboard (wlr-layer-shell: KDE, Sway,
// Hyprland and most others, but not GNOME). Studio's window can't become
// one for a moment as it becomes a dialog on X11: a window is made a layer
// surface before it first appears, for good. So this is a small window of
// its own, with the card's words and Studio's colors, and the same keys:
// Enter saves, Escape closes, and for the first 300 ms other keys do
// nothing. The desktop places it in the middle of the screen in use.
//
// What the person does here goes to Dart (card_send_action), which saves
// or closes the card and then takes this one away.

#include "overlay_card.h"

#include <gtk-layer-shell/gtk-layer-shell.h>
#include <gtk/gtk.h>

#include <initializer_list>

namespace {

struct Overlay {
  GtkWidget* window = nullptr;
  GtkWidget* title = nullptr;
  GtkWidget* subtitle = nullptr;
  GtkWidget* entry = nullptr;
  GtkWidget* always = nullptr;
  GtkWidget* never = nullptr;
  GtkCssProvider* css = nullptr;
  gint64 shown_at = 0;
};

Overlay overlay;

const gint64 kGraceMicroseconds = 300 * 1000;

void act(const char* action) {
  if (overlay.window == nullptr) return;
  const char* message = g_strcmp0(action, "save") == 0 ? gtk_entry_get_text(GTK_ENTRY(overlay.entry)) : "";
  g_autofree gchar* copy = g_strdup(message);
  // Done here; Dart takes it away once it has acted.
  gtk_widget_set_sensitive(gtk_bin_get_child(GTK_BIN(overlay.window)), FALSE);
  card_send_action(action, copy);
}

gboolean on_key(GtkWidget*, GdkEventKey* event, gpointer) {
  if (event->keyval == GDK_KEY_Escape) {
    act("close");
    return TRUE;
  }
  // Just after it appears: the person may still be typing in their editor.
  if (g_get_monotonic_time() - overlay.shown_at < kGraceMicroseconds) return TRUE;
  switch (event->keyval) {
    case GDK_KEY_Return:
    case GDK_KEY_KP_Enter:
    case GDK_KEY_ISO_Enter:
      act("save");
      return TRUE;
    default:
      return FALSE;
  }
}

void on_button(GtkButton*, gpointer action) { act(static_cast<const char*>(action)); }

void set_colors(const CardText* t) {
  g_autofree gchar* css = g_strdup_printf(
      "window.duh-card { background: %s; border: 1px solid %s; }"
      "window.duh-card * { font-family: Inter, sans-serif; color: %s; }"
      ".duh-title { font-size: 16px; font-weight: 700; }"
      ".duh-subtitle { font-size: 13px; color: %s; }"
      "entry.duh-message { background: %s; border: 1px solid %s; border-radius: 10px; padding: 8px 12px;"
      "  caret-color: %s; box-shadow: none; }"
      "entry.duh-message:focus { border-color: %s; }"
      "button.duh-save { background: %s; border: none; border-radius: 18px; padding: 6px 16px; box-shadow: none; }"
      "button.duh-save label { color: %s; font-weight: 600; }"
      "button.duh-flat { background: none; border: none; box-shadow: none; }"
      "button.duh-flat label { color: %s; }"
      "button.duh-choice label { font-size: 12px; color: %s; }",
      t->panel, t->line, t->text, t->muted, t->field, t->line, t->accent, t->accent, t->accent, t->on_accent, t->muted,
      t->faint);
  gtk_css_provider_load_from_data(overlay.css, css, -1, nullptr);
}

GtkWidget* button(const char* label, const char* style, const char* action) {
  GtkWidget* b = gtk_button_new_with_label(label);
  gtk_style_context_add_class(gtk_widget_get_style_context(b), style);
  g_signal_connect(b, "clicked", G_CALLBACK(on_button), const_cast<char*>(action));
  return b;
}

void build(int width) {
  GtkWidget* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  GtkWindow* w = GTK_WINDOW(window);
  gtk_layer_init_for_window(w);
  gtk_layer_set_namespace(w, "duh-studio-quick-save");
  gtk_layer_set_layer(w, GTK_LAYER_SHELL_LAYER_OVERLAY);
  gtk_layer_set_keyboard_mode(w, GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE);
  // No edge anchored, no monitor named: the desktop centres it on the
  // screen in use.
  gtk_window_set_default_size(w, width, -1);
  gtk_style_context_add_class(gtk_widget_get_style_context(window), "duh-card");
  if (overlay.css == nullptr) {
    overlay.css = gtk_css_provider_new();
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(), GTK_STYLE_PROVIDER(overlay.css),
                                              GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  }

  GtkWidget* box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
  g_object_set(box, "margin-start", 22, "margin-end", 22, "margin-top", 20, "margin-bottom", 16, nullptr);
  overlay.title = gtk_label_new("");
  overlay.subtitle = gtk_label_new("");
  for (GtkWidget* l : {overlay.title, overlay.subtitle}) {
    gtk_label_set_xalign(GTK_LABEL(l), 0);
    gtk_label_set_line_wrap(GTK_LABEL(l), TRUE);
    gtk_label_set_max_width_chars(GTK_LABEL(l), 1);  // wrap to the card, not the text
  }
  gtk_label_set_ellipsize(GTK_LABEL(overlay.title), PANGO_ELLIPSIZE_END);
  gtk_label_set_line_wrap(GTK_LABEL(overlay.title), FALSE);
  gtk_style_context_add_class(gtk_widget_get_style_context(overlay.title), "duh-title");
  gtk_style_context_add_class(gtk_widget_get_style_context(overlay.subtitle), "duh-subtitle");
  overlay.entry = gtk_entry_new();
  gtk_style_context_add_class(gtk_widget_get_style_context(overlay.entry), "duh-message");
  g_object_set(overlay.entry, "margin-top", 8, "margin-bottom", 8, nullptr);

  GtkWidget* actions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
  gtk_box_pack_start(GTK_BOX(actions), button("Not now   Esc", "duh-flat", "close"), FALSE, FALSE, 0);
  gtk_box_pack_end(GTK_BOX(actions), button("Save   Enter", "duh-save", "save"), FALSE, FALSE, 0);
  GtkWidget* choices = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
  overlay.always = button("", "duh-flat", "always");
  overlay.never = button("", "duh-flat", "never");
  for (GtkWidget* b : {overlay.always, overlay.never}) {
    gtk_style_context_add_class(gtk_widget_get_style_context(b), "duh-choice");
    gtk_box_pack_start(GTK_BOX(choices), b, FALSE, FALSE, 0);
  }

  gtk_box_pack_start(GTK_BOX(box), overlay.title, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(box), overlay.subtitle, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(box), overlay.entry, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(box), actions, FALSE, FALSE, 0);
  gtk_box_pack_start(GTK_BOX(box), choices, FALSE, FALSE, 0);
  gtk_container_add(GTK_CONTAINER(window), box);
  g_signal_connect(window, "key-press-event", G_CALLBACK(on_key), nullptr);
  overlay.window = window;
}

}  // namespace

bool overlay_supported() { return gtk_layer_is_supported(); }

void overlay_show(const CardText* text, int width) {
  bool fresh = overlay.window == nullptr;
  if (fresh) build(width);
  set_colors(text);
  gtk_label_set_text(GTK_LABEL(overlay.title), text->title);
  gtk_label_set_text(GTK_LABEL(overlay.subtitle), text->subtitle);
  gtk_entry_set_placeholder_text(GTK_ENTRY(overlay.entry), text->hint);
  gtk_button_set_label(GTK_BUTTON(overlay.always), text->always);
  gtk_button_set_label(GTK_BUTTON(overlay.never), text->never);
  if (fresh) {
    gtk_widget_show_all(overlay.window);
    gtk_widget_grab_focus(overlay.entry);
    overlay.shown_at = g_get_monotonic_time();
  }
}

void overlay_update(const CardText* text) {
  if (overlay.window != nullptr) overlay_show(text, 0);
}

void overlay_withdraw() {
  if (overlay.window == nullptr) return;
  gtk_widget_destroy(overlay.window);
  overlay = Overlay{nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, overlay.css, 0};
}
