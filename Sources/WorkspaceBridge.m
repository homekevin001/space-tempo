#import "WorkspaceBridge.h"
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <math.h>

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

@protocol TempoTransformQuery
- (instancetype)initWithSpaceID:(uint64_t)space;
- (id)performWithWMBridgeDelegate;
- (CGAffineTransform)affineTransform;
@end

// An optional, read-only position sample. Older systems can lack this operation.
double tempoSpaceTranslation(uint64_t space) {
    @autoreleasepool {
        Class queryClass = NSClassFromString(@"SLSBridgedSpaceGetTransformOperation");
        if (![queryClass instancesRespondToSelector:@selector(initWithSpaceID:)] ||
            ![queryClass instancesRespondToSelector:@selector(performWithWMBridgeDelegate)]) return NAN;
        id<TempoTransformQuery> query = [(id<TempoTransformQuery>)[queryClass alloc] initWithSpaceID:space];
        id result = [query performWithWMBridgeDelegate];
        NSMethodSignature *signature = [result methodSignatureForSelector:@selector(affineTransform)];
        if (!signature || strcmp(signature.methodReturnType, @encode(CGAffineTransform)) != 0) return NAN;
        CGAffineTransform t = [(id<TempoTransformQuery>)result affineTransform];
        return t.a == 1 && t.d == 1 && t.b == 0 && t.c == 0 && t.ty == 0 ? t.tx : NAN;
    }
}
