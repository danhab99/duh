// Quick save's notification on Linux, and Do Not Disturb: see notify.cc.
#ifndef DUH_STUDIO_NOTIFY_H_
#define DUH_STUDIO_NOTIFY_H_

#include <gtk/gtk.h>

#include "card_text.h"

// Whether the desktop is in Do Not Disturb, as far as it says.
bool notify_do_not_disturb();

// Show (or update) the notification for the card. Clicking it brings
// `window` forward, with the permission the click gives.
void notify_show(GtkWindow* window, const CardText* text);

// Withdraw it, if it's there.
void notify_withdraw();

#endif
