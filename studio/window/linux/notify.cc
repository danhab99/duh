// Quick save's notification on Linux: for when the card can't come forward
// (GNOME on Wayland, where no app may; the window manager said no; or Do
// Not Disturb, when it shouldn't). It goes through the desktop's
// notification service (org.freedesktop.Notifications, which every
// desktop has), with two buttons: Save, and Open DUH Studio (also what
// clicking it does).
//
// Clicking a notification is what lets an app come forward on Wayland:
// the desktop hands over a token for it (ActivationToken), which the window
// presents itself with.

#include "notify.h"

#include <gio/gio.h>

#include <initializer_list>

namespace {

const char* kService = "org.freedesktop.Notifications";
const char* kPath = "/org/freedesktop/Notifications";

struct Notification {
  GDBusConnection* bus = nullptr;
  guint subscription = 0;
  guint32 id = 0;
  GtkWindow* window = nullptr;
  gchar* token = nullptr;
};

Notification note;

GDBusConnection* bus() {
  if (note.bus == nullptr) note.bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  return note.bus;
}

void on_signal(GDBusConnection*, const gchar*, const gchar*, const gchar*, const gchar* member, GVariant* parameters,
               gpointer) {
  if (note.id == 0) return;
  if (g_strcmp0(member, "ActivationToken") == 0 && g_variant_is_of_type(parameters, G_VARIANT_TYPE("(us)"))) {
    guint32 id = 0;
    const gchar* token = nullptr;
    g_variant_get(parameters, "(u&s)", &id, &token);
    if (id == note.id) {
      g_free(note.token);
      note.token = g_strdup(token);
    }
  } else if (g_strcmp0(member, "ActionInvoked") == 0 && g_variant_is_of_type(parameters, G_VARIANT_TYPE("(us)"))) {
    guint32 id = 0;
    const gchar* key = nullptr;
    g_variant_get(parameters, "(u&s)", &id, &key);
    if (id != note.id) return;
    if (g_strcmp0(key, "save") == 0) {
      card_send_action("save", "");
    } else if (note.window != nullptr) {
      // The token, if the desktop gave one, is what allows this on Wayland.
      if (note.token != nullptr) gtk_window_set_startup_id(note.window, note.token);
      gtk_window_present(note.window);
      card_send_action("open", "");
    }
  } else if (g_strcmp0(member, "NotificationClosed") == 0 && g_variant_is_of_type(parameters, G_VARIANT_TYPE("(uu)"))) {
    guint32 id = 0, reason = 0;
    g_variant_get(parameters, "(uu)", &id, &reason);
    // Gone from the screen; the card still waits inside Studio.
    if (id == note.id) note.id = 0;
  }
}

void on_notified(GObject* source, GAsyncResult* result, gpointer) {
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, nullptr);
  if (reply != nullptr) g_variant_get(reply, "(u)", &note.id);
}

}  // namespace

namespace {

// A call that answers quickly or not at all: a desktop without that
// notification service shouldn't hold the card up.
GVariant* ask(const char* service, const char* path, const char* interface, const char* method, GVariant* args,
              const char* reply_type) {
  GDBusConnection* b = bus();
  if (b == nullptr) {
    if (args != nullptr) g_variant_unref(g_variant_ref_sink(args));
    return nullptr;
  }
  return g_dbus_connection_call_sync(b, service, path, interface, method, args, G_VARIANT_TYPE(reply_type),
                                     G_DBUS_CALL_FLAGS_NO_AUTO_START, 250, nullptr, nullptr);
}

// A boolean property, false if it isn't there.
bool flag(const char* service, const char* path, const char* interface, const char* property) {
  g_autoptr(GVariant) reply = ask(service, path, "org.freedesktop.DBus.Properties", "Get",
                                  g_variant_new("(ss)", interface, property), "(v)");
  if (reply == nullptr) return false;
  g_autoptr(GVariant) value = nullptr;
  g_variant_get(reply, "(v)", &value);
  return g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(value);
}

}  // namespace

bool notify_do_not_disturb() {
  // The standard way, which KDE uses.
  if (flag(kService, kPath, kService, "Inhibited")) return true;
  // dunst, paused (`dunstctl set-paused true`).
  if (flag(kService, kPath, "org.dunstproject.cmd0", "paused")) return true;
  // SwayNotificationCenter.
  {
    g_autoptr(GVariant) reply =
        ask("org.erikreider.swaync.cc", "/org/erikreider/swaync/cc", "org.erikreider.swaync.cc", "GetDnd", nullptr, "(b)");
    gboolean dnd = FALSE;
    if (reply != nullptr) g_variant_get(reply, "(b)", &dnd);
    if (dnd) return true;
  }
  // mako, in its do-not-disturb mode (`makoctl mode -a do-not-disturb`).
  {
    g_autoptr(GVariant) reply = ask(kService, "/fr/emersion/Mako", "fr.emersion.Mako", "ListModes", nullptr, "(as)");
    if (reply != nullptr) {
      g_autoptr(GVariantIter) modes = nullptr;
      const gchar* mode = nullptr;
      g_variant_get(reply, "(as)", &modes);
      while (g_variant_iter_next(modes, "&s", &mode)) {
        if (g_strcmp0(mode, "do-not-disturb") == 0) return true;
      }
    }
  }
  // GNOME keeps it in its settings, if they're installed here.
  if (GSettingsSchemaSource* source = g_settings_schema_source_get_default()) {
    g_autoptr(GSettingsSchema) schema = g_settings_schema_source_lookup(source, "org.gnome.desktop.notifications", TRUE);
    if (schema != nullptr && g_settings_schema_has_key(schema, "show-banners")) {
      g_autoptr(GSettings) settings = g_settings_new_full(schema, nullptr, nullptr);
      if (!g_settings_get_boolean(settings, "show-banners")) return true;
    }
  }
  return false;
}

void notify_show(GtkWindow* window, const CardText* text) {
  GDBusConnection* b = bus();
  if (b == nullptr) return;
  note.window = window;
  if (note.subscription == 0) {
    note.subscription = g_dbus_connection_signal_subscribe(b, kService, kService, nullptr, kPath, nullptr,
                                                           G_DBUS_SIGNAL_FLAGS_NONE, on_signal, nullptr, nullptr);
  }
  GVariantBuilder actions;
  g_variant_builder_init(&actions, G_VARIANT_TYPE("as"));
  for (const char* a : {"default", "Open DUH Studio", "save", "Save"}) g_variant_builder_add(&actions, "s", a);
  GVariantBuilder hints;
  g_variant_builder_init(&hints, G_VARIANT_TYPE("a{sv}"));
  // The launcher entry, so the desktop shows DUH Studio's name and icon.
  g_variant_builder_add(&hints, "{sv}", "desktop-entry", g_variant_new_string("duh-studio"));
  g_variant_builder_add(&hints, "{sv}", "urgency", g_variant_new_byte(1));
  g_dbus_connection_call(b, kService, kPath, kService, "Notify",
                         g_variant_new("(susssasa{sv}i)", "DUH Studio", note.id, "duh-studio", text->title,
                                       text->subtitle, &actions, &hints, -1),
                         G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr, on_notified, nullptr);
}

void notify_withdraw() {
  g_clear_pointer(&note.token, g_free);
  if (note.id == 0 || note.bus == nullptr) return;
  g_dbus_connection_call(note.bus, kService, kPath, kService, "CloseNotification", g_variant_new("(u)", note.id),
                         nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr, nullptr);
  note.id = 0;
}
