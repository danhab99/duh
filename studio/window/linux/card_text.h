// What quick save's card says and how it looks, as Dart sent it
// (studio/lib/window.dart, CardText), for the cards and notifications the
// Linux runner shows itself.
#ifndef DUH_STUDIO_CARD_TEXT_H_
#define DUH_STUDIO_CARD_TEXT_H_

#include <flutter_linux/flutter_linux.h>
#include <glib.h>

struct CardText {
  gchar* title = nullptr;
  gchar* subtitle = nullptr;
  gchar* hint = nullptr;
  gchar* always = nullptr;
  gchar* never = nullptr;
  // '#rrggbb'.
  gchar* panel = nullptr;
  gchar* text = nullptr;
  gchar* muted = nullptr;
  gchar* faint = nullptr;
  gchar* accent = nullptr;
  gchar* on_accent = nullptr;
  gchar* line = nullptr;
  gchar* field = nullptr;
};

// Replace `text` with what `args` (a map) says; anything missing becomes "".
void card_text_set(CardText* text, FlValue* args);

// Tell Dart what the person did: "save" (with `message`), "close",
// "always", "never" or "open".
void card_send_action(const char* action, const char* message);

#endif
