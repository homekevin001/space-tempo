#import "WorkspaceBridge.h"
#import <dlfcn.h>

static uint32_t (*mainConnection)(void);
static bool (*shortcutEnabled)(int);
static bool (*matchesShortcut)(uint32_t, CGEventRef, int);

bool tempoCanMatchSpaceShortcuts(void) {
    static bool attempted;
    if (!attempted) {
        attempted = true;
        void *skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL);
        if (!skyLight) return false;
        mainConnection = dlsym(skyLight, "SLSMainConnectionID");
        shortcutEnabled = dlsym(skyLight, "SLSIsSymbolicHotKeyEnabled");
        matchesShortcut = dlsym(skyLight, "SLSIsEventMatchingSymbolicHotKey");
    }
    return mainConnection && shortcutEnabled && matchesShortcut;
}

int tempoSpaceShortcutDirection(CGEventRef event) {
    if (!tempoCanMatchSpaceShortcuts()) return 0;
    const int moveLeft = 79, moveRight = 81;
    uint32_t connection = mainConnection();
    if (shortcutEnabled(moveLeft) && matchesShortcut(connection, event, moveLeft)) return -1;
    if (shortcutEnabled(moveRight) && matchesShortcut(connection, event, moveRight)) return 1;
    return 0;
}
