#import "WorkspaceBridge.h"
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

static Class showClass, hideClass, transformClass, selectClass;
static SEL performOperation;
static uint32_t (*mainConnection)(void);
static bool (*shortcutEnabled)(int);
static bool (*matchesShortcut)(uint32_t, CGEventRef, int);

static Class operationClass(const char *name, const char *initializer, unsigned arguments) {
    Class cls = objc_getClass(name);
    Method init = class_getInstanceMethod(cls, sel_registerName(initializer));
    Method perform = class_getInstanceMethod(cls, performOperation);
    if (!init || !perform || method_getNumberOfArguments(init) != arguments + 2 ||
        method_getNumberOfArguments(perform) != 2) return Nil;
    char initReturn[8] = {0}, performReturn[8] = {0};
    method_getReturnType(init, initReturn, sizeof(initReturn));
    method_getReturnType(perform, performReturn, sizeof(performReturn));
    return initReturn[0] == '@' && performReturn[0] == 'v' ? cls : Nil;
}

bool tempoLoadWorkspaceBridge(void) {
    // These operations are optional and can change with the WindowServer ABI.
    static bool attempted;
    if (!attempted) {
        attempted = true;
        void *skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW);
        if (!skyLight ||
            !dlopen("/System/Library/PrivateFrameworks/WindowManagement.framework/Versions/A/WindowManagement", RTLD_NOW)) {
            return false;
        }
        performOperation = sel_registerName("performWithWMBridgeDelegate");
        showClass = operationClass("SLSBridgedShowSpacesOperation", "initWithSpaces:", 1);
        hideClass = operationClass("SLSBridgedHideSpacesOperation", "initWithSpaces:", 1);
        transformClass = operationClass("SLSBridgedSpaceSetTransformOperation", "initWithSpaceID:transform:options:", 3);
        selectClass = operationClass("SLSBridgedManagedDisplaySetCurrentSpaceOperation", "initWithDisplayIdentifier:spaceID:", 2);
        mainConnection = dlsym(skyLight, "SLSMainConnectionID");
        shortcutEnabled = dlsym(skyLight, "SLSIsSymbolicHotKeyEnabled");
        matchesShortcut = dlsym(skyLight, "SLSIsEventMatchingSymbolicHotKey");
    }
    return showClass && hideClass && transformClass && selectClass;
}

bool tempoCanMatchSpaceShortcuts(void) {
    return mainConnection && shortcutEnabled && matchesShortcut;
}

int tempoSpaceShortcutDirection(CGEventRef event) {
    if (!tempoCanMatchSpaceShortcuts()) return 0;
    // macOS owns the bindings. Match the enabled actions even if the user remapped them.
    const int moveLeft = 79, moveRight = 81;
    uint32_t connection = mainConnection();
    if (shortcutEnabled(moveLeft) && matchesShortcut(connection, event, moveLeft)) return -1;
    if (shortcutEnabled(moveRight) && matchesShortcut(connection, event, moveRight)) return 1;
    return 0;
}

static bool submitOperation(id operation) {
    if (!operation) return false;
    ((void (*)(id, SEL))objc_msgSend)(operation, performOperation);
    return true;
}

bool tempoPositionSpace(uint64_t space, double offset) {
    id operation = ((id (*)(id, SEL, uint64_t, CGAffineTransform, unsigned))objc_msgSend)(
        [transformClass alloc], sel_registerName("initWithSpaceID:transform:options:"),
        space, CGAffineTransformMakeTranslation(-offset, 0), 0);
    return submitOperation(operation);
}

bool tempoShowSpace(uint64_t space, bool visible) {
    Class cls = visible ? showClass : hideClass;
    id operation = ((id (*)(id, SEL, NSArray *))objc_msgSend)(
        [cls alloc], sel_registerName("initWithSpaces:"), @[@(space)]);
    return submitOperation(operation);
}

bool tempoSelectSpace(const char *display, uint64_t space) {
    NSString *name = [NSString stringWithUTF8String:display];
    if (!name) return false;
    id operation = ((id (*)(id, SEL, NSString *, uint64_t))objc_msgSend)(
        [selectClass alloc], sel_registerName("initWithDisplayIdentifier:spaceID:"), name, space);
    return submitOperation(operation);
}
