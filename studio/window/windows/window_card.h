// Quick save's window moves on Windows: see window_card.cpp.
#ifndef DUH_STUDIO_WINDOW_CARD_H_
#define DUH_STUDIO_WINDOW_CARD_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

// Answers the "dev.duh.studio/window" channel for this top-level window.
void WindowCardRegister(flutter::BinaryMessenger* messenger, HWND window);

#endif
