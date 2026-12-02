#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>

#define KC_DOMAIN "com.minis.keycat"

@interface KeyCatRootListController : PSListController
@end

@implementation KeyCatRootListController

- (id)specifiers {
    if (!_specifiers) {
        _specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
    }
    return _specifiers;
}

// 任何一项改动：立刻通知插件刷新（不用 respring）
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    CFPreferencesSetAppValue((__bridge CFStringRef)[specifier propertyForKey:@"key"],
                             (__bridge CFPropertyListRef)value,
                             CFSTR(KC_DOMAIN));
    CFPreferencesAppSynchronize(CFSTR(KC_DOMAIN));
    notify_post("com.minis.keycat.changed");
}

@end
