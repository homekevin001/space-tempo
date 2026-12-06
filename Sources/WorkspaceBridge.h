#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

bool tempoLoadWorkspaceBridge(void);
bool tempoCanMatchSpaceShortcuts(void);
int tempoSpaceShortcutDirection(CGEventRef event);
bool tempoPositionSpace(uint64_t space, double offset);
bool tempoShowSpace(uint64_t space, bool visible);
bool tempoSelectSpace(const char *display, uint64_t space);
