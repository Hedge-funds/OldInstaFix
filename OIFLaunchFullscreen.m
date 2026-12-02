#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <errno.h>

static NSString *const InstagramBundleID = @"com.burbn.instagram";
static NSString *const InstagramPreferences = @"/var/mobile/Library/Preferences/com.burbn.instagram.plist";
static NSString *const FullscreenKey = @"OIFIPadFullscreenEnabled";

static NSInteger (*originalClassicMode)(id, SEL);
static NSInteger (*originalDefaultClassicMode)(id, SEL);
static BOOL (*originalSupportsClassicMode)(id, SEL, NSInteger);
static SEL bundleIdentifierSelector;
static id (*originalLaunchImage)(id, SEL, id, id, id, NSInteger, CGSize);

static BOOL InstagramFullscreenPreference(void) {
    static struct timespec modified;
    static ino_t inode;
    static BOOL cached;
    static BOOL enabled = YES;

    @synchronized (InstagramPreferences) {
        struct stat info;
        if (stat(InstagramPreferences.fileSystemRepresentation, &info) != 0) {
            cached = NO;
            return errno == ENOENT;
        }
        if (!cached || info.st_ino != inode || info.st_mtimespec.tv_sec != modified.tv_sec ||
            info.st_mtimespec.tv_nsec != modified.tv_nsec) {
            NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:InstagramPreferences];
            if (!preferences) return NO;
            id value = preferences[FullscreenKey];
            enabled = !value || ([value isKindOfClass:[NSNumber class]] && [value boolValue]);
            inode = info.st_ino;
            modified = info.st_mtimespec;
            cached = YES;
        }
        return enabled;
    }
}

static BOOL UseFullscreenForApplication(id application) {
    NSString *identifier = ((id (*)(id, SEL))objc_msgSend)(application, bundleIdentifierSelector);
    return [identifier isEqualToString:InstagramBundleID] && InstagramFullscreenPreference();
}

static NSInteger ApplicationClassicMode(id application, SEL cmd) {
    return UseFullscreenForApplication(application) ? 0 : originalClassicMode(application, cmd);
}

static NSInteger ApplicationDefaultClassicMode(id application, SEL cmd) {
    return UseFullscreenForApplication(application) ? 0 : originalDefaultClassicMode(application, cmd);
}

static BOOL ApplicationSupportsClassicMode(id application, SEL cmd, NSInteger mode) {
    return (mode == 0 && UseFullscreenForApplication(application)) ||
        originalSupportsClassicMode(application, cmd, mode);
}

static id InstagramLaunchImage(id self, SEL cmd, id application, id scene, id display,
                               NSInteger orientation, CGSize size) {
    id image = originalLaunchImage(self, cmd, application, scene, display, orientation, size);
    if (image || ![application respondsToSelector:bundleIdentifierSelector] ||
        !UseFullscreenForApplication(application) || MIN(size.width, size.height) < 600.0) return image;

    BOOL landscape = UIInterfaceOrientationIsLandscape(orientation);
    CGSize phoneSize = landscape ? CGSizeMake(568.0, 320.0) : CGSizeMake(320.0, 568.0);
    return originalLaunchImage(self, cmd, application, scene, display, orientation, phoneSize);
}

__attribute__((constructor))
static void InstallInstagramLaunchFullscreen(void) {
    @autoreleasepool {
        if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"com.apple.springboard"] ||
            UI_USER_INTERFACE_IDIOM() != UIUserInterfaceIdiomPad) return;
        NSOperatingSystemVersion version = [NSProcessInfo processInfo].operatingSystemVersion;
        if (version.majorVersion != 9 || version.minorVersion != 3 || version.patchVersion != 5) return;

        Class application = objc_getClass("SBApplication");
        if (!application) return;
        bundleIdentifierSelector = sel_registerName("bundleIdentifier");
        Method identifier = class_getInstanceMethod(application, bundleIdentifierSelector);
        Method mode = class_getInstanceMethod(application, sel_registerName("_classicMode"));
        Method defaultMode = class_getInstanceMethod(application, sel_registerName("_defaultClassicMode"));
        Method supports = class_getInstanceMethod(application, sel_registerName("_supportsClassicMode:"));
        if (!identifier || !mode || !defaultMode || !supports) return;

        originalClassicMode = (NSInteger (*)(id, SEL))method_getImplementation(mode);
        originalDefaultClassicMode = (NSInteger (*)(id, SEL))method_getImplementation(defaultMode);
        originalSupportsClassicMode = (BOOL (*)(id, SEL, NSInteger))method_getImplementation(supports);
        method_setImplementation(mode, (IMP)ApplicationClassicMode);
        method_setImplementation(defaultMode, (IMP)ApplicationDefaultClassicMode);
        method_setImplementation(supports, (IMP)ApplicationSupportsClassicMode);
        Class uiController = objc_getClass("SBUIController");
        SEL selector = sel_registerName("_splashboardLaunchImageForApplication:sceneID:display:interfaceOrientation:referenceSize:");
        Method launch = uiController ? class_getInstanceMethod(uiController, selector) : NULL;
        if (launch) {
            originalLaunchImage = (id (*)(id, SEL, id, id, id, NSInteger, CGSize))method_getImplementation(launch);
            method_setImplementation(launch, (IMP)InstagramLaunchImage);
        }
    }
}
