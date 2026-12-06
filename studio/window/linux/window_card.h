// Quick save's window moves on Linux: see window_card.cc.
#ifndef DUH_STUDIO_WINDOW_CARD_H_
#define DUH_STUDIO_WINDOW_CARD_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Answers the "dev.duh.studio/window" channel for this window and view.
void window_card_register(GtkWindow* window, FlView* view);

#endif
