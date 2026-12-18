// Copyright (c) 2023 Nightwind. All rights reserved.
// Ported/extended for Swiggy 5.0.7 (iOS 14.3): also force the key false on writes/reads,
// and keep the jailbreak bypass alive across background/resume by neutralizing
// IOSSecuritySuite checks (Swift symbols + any ObjC wrappers).

@import UIKit;
#import "HelperFunctions.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <string.h>
#import <libkern/OSCacheControl.h>

NSString *const kFilePath = @"settings.json";

static NSString *const kJBKey = @"ios_enable_jailbreak_detection";
static _Thread_local BOOL gInHook = NO;
static BOOL gSecurityPatched = NO;
static BOOL gObjCSwizzled = NO;
static BOOL gObjCClassesReady = NO;

static inline BOOL isSettingsPath(NSString *path) {
	if (![path isKindOfClass:[NSString class]]) return NO;
	return [path hasSuffix:@"responses/settings.json"];
}

// Swiggy stores settings values as strings ("true"/"false"); preserve the type.
static id falseValueLike(id existing) {
	if ([existing isKindOfClass:[NSString class]]) return @"false";
	return @NO;
}

static NSString *const kUpdDataKey = @"ios_app_update_data";
static NSString *const kUpdFwKey = @"ios_app_update_framework";

// Neutralize force-update fields inside an already-parsed ios_app_update_data dict.
static void patchUpdateDataDict(NSMutableDictionary *inner) {
	@try {
		inner[@"force_update_version"] = @"0.0.0";
		inner[@"optional_update_version"] = @"0.0.0";
		[inner removeObjectForKey:@"force_update_specific_versions"];
		[inner removeObjectForKey:@"app_update_notes"];
	} @catch (NSException *e) {}
}

// Neutralize an already-parsed ios_app_update_framework dict.
static void patchUpdateFrameworkDict(NSMutableDictionary *inner) {
	@try {
		inner[@"isEnabled"] = @NO;
	} @catch (NSException *e) {}
}

// Patch an inner JSON value that may be a JSON-encoded string or a nested dict;
// re-encode back to the same representation. Invalid JSON is left untouched.
static void patchInnerJSONValue(NSMutableDictionary *dict, NSString *key, BOOL isData) {
	id val = dict[key];
	if (!val) return;
	BOOL wasString = [val isKindOfClass:[NSString class]];
	NSMutableDictionary *inner = nil;
	if (wasString) {
		NSData *raw = [(NSString *)val dataUsingEncoding:NSUTF8StringEncoding];
		id parsed = raw ? [NSJSONSerialization JSONObjectWithData:raw options:kNilOptions error:nil] : nil;
		if ([parsed isKindOfClass:[NSDictionary class]]) inner = [parsed mutableCopy];
	} else if ([val isKindOfClass:[NSDictionary class]]) {
		inner = [val mutableCopy];
	}
	if (!inner) return;
	if (isData) patchUpdateDataDict(inner); else patchUpdateFrameworkDict(inner);
	NSDictionary *finalInner = [inner copy];
	if (wasString) {
		NSData *out = [NSJSONSerialization dataWithJSONObject:finalInner options:0 error:nil];
		if (out) {
			NSString *s = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
			if (s) dict[key] = s;
		}
	} else {
		dict[key] = finalInner;
	}
}

// Patch all update-related keys present in a parsed settings dict.
static void patchSettingsDict(NSMutableDictionary *dict) {
	if (dict[kJBKey] != nil) dict[kJBKey] = falseValueLike(dict[kJBKey]);
	@try { patchInnerJSONValue(dict, kUpdDataKey, YES); } @catch (NSException *e) {}
	@try { patchInnerJSONValue(dict, kUpdFwKey, NO); } @catch (NSException *e) {}
}

// Returns a fixed JSON data blob, or nil if data is not a JSON dict.
static NSData *fixedSettingsData(NSData *data) {
	if (![data isKindOfClass:[NSData class]] || data.length == 0) return nil;
	id obj = [NSJSONSerialization JSONObjectWithData:data options:kNilOptions error:nil];
	if (![obj isKindOfClass:[NSDictionary class]]) return nil;
	NSMutableDictionary *dict = [obj mutableCopy];
	patchSettingsDict(dict);
	NSData *out = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
	return out;
}

static void rewriteSettingsFile(void) {
	if (gInHook) return;
	gInHook = YES;
	@try {
		NSDictionary *data = dataOfFileCalled(kFilePath);
		if ([data isKindOfClass:[NSDictionary class]]) {
			NSMutableDictionary *newData = [data mutableCopy];
			patchSettingsDict(newData);
			NSData *jsonData = [NSJSONSerialization dataWithJSONObject:[newData copy] options:0 error:nil];
			[jsonData writeToFile:pathForFile(kFilePath) atomically:YES];
		}
	} @catch (NSException *e) {}
	gInHook = NO;
}

#pragma mark - IOSSecuritySuite neutralization

static BOOL jb_returnNO(id self, SEL _cmd) { return NO; }

// Overwrite the first two AArch64 instructions of a function with "mov w0, #0; ret".
static void jb_patchFunctionRetFalse(void *addr) {
	if (!addr) return;
	vm_address_t page = (vm_address_t)((uintptr_t)addr & ~(uintptr_t)0x3FFF);
	kern_return_t kr = vm_protect(mach_task_self(), page, 0x4000, false,
		VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
	if (kr != KERN_SUCCESS) return;
	uint32_t insns[2] = { 0x52800000u /* mov w0, #0 */, 0xD65F03C0u /* ret */ };
	memcpy(addr, insns, sizeof(insns));
	sys_icache_invalidate(addr, sizeof(insns));
	vm_protect(mach_task_self(), page, 0x4000, false, VM_PROT_READ | VM_PROT_EXECUTE);
}

// Swizzle any ObjC class/instance method whose selector looks like a jailbreak
// check and whose return encoding is a scalar (bool/char/int). Best effort.
static void jb_swizzleObjCSelectors(void) {
	int count = objc_getClassList(NULL, 0);
	if (count <= 0) return;
	Class *classes = (Class *)malloc(sizeof(Class) * count);
	int n = objc_getClassList(classes, count);
	IMP noImp = (IMP)jb_returnNO;
	for (int i = 0; i < n; i++) {
		Class cls = classes[i];
		Class meta = object_getClass(cls);
		Class targets[2] = { cls, meta };
		for (int t = 0; t < 2; t++) {
			unsigned int mcount = 0;
			Method *methods = class_copyMethodList(targets[t], &mcount);
			if (!methods) continue;
			for (unsigned int j = 0; j < mcount; j++) {
				SEL sel = method_getName(methods[j]);
				const char *name = sel_getName(sel);
				if (!name) continue;
				if (strncmp(name, "amIJailbroken", 13) != 0 &&
				    strncmp(name, "isJailbroken", 12) != 0) continue;
				const char *types = method_getTypeEncoding(methods[j]);
				if (!types) continue;
				// Only replace scalar-returning methods; skip struct/indirect returns.
				char ret = types[0];
				if (ret == 'c' || ret == 'B' || ret == 'i' || ret == 'I' ||
				    ret == 's' || ret == 'S' || ret == 'l' || ret == 'L' || ret == 'q' || ret == 'Q') {
					method_setImplementation(methods[j], noImp);
				}
			}
			free(methods);
		}
	}
	free(classes);
}

static BOOL jb_patchSwiftSecuritySuite(void) {
	// IOSSecuritySuite is a pure-Swift framework (no ObjC methods exposed).
	// The app calls its exported Swift functions directly, so patch them.
	NSString *fw = [[[NSBundle mainBundle] privateFrameworksPath]
		stringByAppendingPathComponent:@"IOSSecuritySuite.framework/IOSSecuritySuite"];
	const char *fwPath = [fw fileSystemRepresentation];
	void *handle = dlopen(fwPath, RTLD_LAZY | RTLD_NOLOAD);
	if (!handle) handle = dlopen(fwPath, RTLD_LAZY);
	if (!handle) handle = dlopen(NULL, RTLD_LAZY);
	if (!handle) return NO;
	BOOL found = NO;
	const char *syms[] = {
		"$s16IOSSecuritySuiteAAC13amIJailbrokenSbyFZ",
		// arm64e / alternate thunk spellings kept for safety
		"$s16IOSSecuritySuiteAAC13amIJailbrokenSbyFZTD",
		NULL
	};
	for (int i = 0; syms[i]; i++) {
		void *addr = dlsym(handle, syms[i]);
		if (addr) {
			jb_patchFunctionRetFalse(addr);
			found = YES;
		}
	}
	return found;
}

static void ensureSecurityBypass(void) {
	if (gObjCClassesReady == NO) {
		gObjCClassesReady = (NSClassFromString(@"swiggy.AppDelegate") != nil);
	}
	if (!gObjCSwizzled && gObjCClassesReady) {
		gObjCSwizzled = YES;
		@try { jb_swizzleObjCSelectors(); } @catch (NSException *e) {}
	}
	if (!gSecurityPatched) {
		@try { gSecurityPatched = jb_patchSwiftSecuritySuite(); } @catch (NSException *e) {}
	}
}

%hook AppDelegate

// Source: https://www.reddit.com/r/TweakBounty/comments/17spyhf/comment/k8rdrgn
- (BOOL)application:(id)application didFinishLaunchingWithOptions:(id)options {
	/**
	 * Basic technique:
	 * The app detects the jailbreak and then writes that to the "ios_enable_jailbreak_detection" key in the "settings.json" file in the app container.
	 * Here, we override that key and make it false, so that the app continues functioning after the jailbreak getting detected.
	 */
	ensureSecurityBypass();
	rewriteSettingsFile();
	return %orig;
}

- (void)applicationDidBecomeActive:(id)application {
	ensureSecurityBypass();
	rewriteSettingsFile();
	%orig;
}

- (void)applicationWillEnterForeground:(id)application {
	ensureSecurityBypass();
	rewriteSettingsFile();
	%orig;
}

- (void)applicationWillResignActive:(id)application {
	ensureSecurityBypass();
	rewriteSettingsFile();
	%orig;
}

%end

%hook NSString

- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)useAuxiliaryFile encoding:(NSStringEncoding)enc error:(NSError **)error {
	if (!gInHook && isSettingsPath(path)) {
		gInHook = YES;
		@try {
			NSData *d = [self dataUsingEncoding:enc];
			NSData *fixed = fixedSettingsData(d);
			if (fixed) {
				BOOL r = [fixed writeToFile:path options:NSDataWritingAtomic error:error];
				gInHook = NO;
				return r;
			}
		} @catch (NSException *e) {}
		gInHook = NO;
	}
	return %orig;
}

%end

%hook NSData

- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
	if (!gInHook && isSettingsPath(path)) {
		gInHook = YES;
		@try {
			NSData *fixed = fixedSettingsData(self);
			if (fixed) {
				BOOL r = [fixed writeToFile:path atomically:atomically];
				gInHook = NO;
				return r;
			}
		} @catch (NSException *e) {}
		gInHook = NO;
	}
	return %orig;
}

- (BOOL)writeToFile:(NSString *)path options:(NSDataWritingOptions)mask error:(NSError **)errorPtr {
	if (!gInHook && isSettingsPath(path)) {
		gInHook = YES;
		@try {
			NSData *fixed = fixedSettingsData(self);
			if (fixed) {
				BOOL r = [fixed writeToFile:path options:mask error:errorPtr];
				gInHook = NO;
				return r;
			}
		} @catch (NSException *e) {}
		gInHook = NO;
	}
	return %orig;
}

+ (NSData *)dataWithContentsOfFile:(NSString *)path {
	NSData *d = %orig;
	if (!gInHook && isSettingsPath(path)) {
		gInHook = YES;
		@try {
			NSData *fixed = fixedSettingsData(d);
			if (fixed) d = fixed;
		} @catch (NSException *e) {}
		gInHook = NO;
	}
	return d;
}

+ (NSData *)dataWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
	NSData *d = %orig;
	if (!gInHook && isSettingsPath(path)) {
		gInHook = YES;
		@try {
			NSData *fixed = fixedSettingsData(d);
			if (fixed) d = fixed;
		} @catch (NSException *e) {}
		gInHook = NO;
	}
	return d;
}

%end

// Belt & braces: any JSON dict parsed anywhere with this key gets it forced false.
%hook NSJSONSerialization

+ (id)JSONObjectWithData:(NSData *)data options:(NSJSONReadingOptions)opt error:(NSError **)error {
	id obj = %orig;
	if (!gInHook && [obj isKindOfClass:[NSDictionary class]]) {
		NSDictionary *od = (NSDictionary *)obj;
		BOOL relevant = (od[kJBKey] != nil || od[kUpdDataKey] != nil || od[kUpdFwKey] != nil ||
			od[@"force_update_version"] != nil || od[@"optional_update_version"] != nil ||
			(od[@"isEnabled"] != nil && od[@"configureText"] != nil));
		if (relevant) {
			gInHook = YES;
			@try {
				NSMutableDictionary *dict = [od mutableCopy];
				if (od[@"force_update_version"] != nil || od[@"optional_update_version"] != nil) {
					patchUpdateDataDict(dict);
				} else if (od[@"isEnabled"] != nil && od[@"configureText"] != nil) {
					patchUpdateFrameworkDict(dict);
				} else {
					patchSettingsDict(dict);
				}
				obj = [dict copy];
			} @catch (NSException *e) {}
			gInHook = NO;
		}
	}
	return obj;
}

%end

%ctor {
	%init(AppDelegate = NSClassFromString(@"swiggy.AppDelegate"));
	ensureSecurityBypass();
}
