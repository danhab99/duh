// Quick save's own card on Wayland desktops with overlays: see
// overlay_card.cc.
#ifndef DUH_STUDIO_OVERLAY_CARD_H_
#define DUH_STUDIO_OVERLAY_CARD_H_

#include "card_text.h"

// Whether this desktop lets an app put a card over everything and give it
// the keyboard (wlr-layer-shell: KDE, Sway, Hyprland, most but GNOME).
bool overlay_supported();

// Show the card, `width` wide, or update the one showing.
void overlay_show(const CardText* text, int width);

// Update the one showing, if one is.
void overlay_update(const CardText* text);

// Take it away, if it's there.
void overlay_withdraw();

#endif
