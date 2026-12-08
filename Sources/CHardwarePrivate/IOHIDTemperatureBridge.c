#include "CHardwarePrivate.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <string.h>

typedef CFTypeRef (*IOHIDEventSystemClientCreateFn)(CFAllocatorRef);
typedef void (*IOHIDEventSystemClientSetMatchingFn)(CFTypeRef, CFDictionaryRef);
typedef CFArrayRef (*IOHIDEventSystemClientCopyServicesFn)(CFTypeRef);
typedef CFTypeRef (*IOHIDServiceClientCopyPropertyFn)(CFTypeRef, CFStringRef);
typedef CFTypeRef (*IOHIDServiceClientCopyEventFn)(CFTypeRef, int64_t, int32_t, int64_t);
typedef double (*IOHIDEventGetFloatValueFn)(CFTypeRef, int32_t);

typedef struct {
    bool initialized;
    bool available;
    IOHIDEventSystemClientCreateFn createClient;
    IOHIDEventSystemClientSetMatchingFn setMatching;
    IOHIDEventSystemClientCopyServicesFn copyServices;
    IOHIDServiceClientCopyPropertyFn copyProperty;
    IOHIDServiceClientCopyEventFn copyEvent;
    IOHIDEventGetFloatValueFn getFloatValue;
} HWHIDSymbols;

static HWHIDSymbols g_hidSymbols = {0};
static pthread_once_t g_hidOnce = PTHREAD_ONCE_INIT;

static void hw_iohid_load_symbols(void) {
    g_hidSymbols.initialized = true;
    g_hidSymbols.available = false;

    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        return;
    }

    g_hidSymbols.createClient = (IOHIDEventSystemClientCreateFn)dlsym(handle, "IOHIDEventSystemClientCreate");
    g_hidSymbols.setMatching = (IOHIDEventSystemClientSetMatchingFn)dlsym(handle, "IOHIDEventSystemClientSetMatching");
    g_hidSymbols.copyServices = (IOHIDEventSystemClientCopyServicesFn)dlsym(handle, "IOHIDEventSystemClientCopyServices");
    g_hidSymbols.copyProperty = (IOHIDServiceClientCopyPropertyFn)dlsym(handle, "IOHIDServiceClientCopyProperty");
    g_hidSymbols.copyEvent = (IOHIDServiceClientCopyEventFn)dlsym(handle, "IOHIDServiceClientCopyEvent");
    g_hidSymbols.getFloatValue = (IOHIDEventGetFloatValueFn)dlsym(handle, "IOHIDEventGetFloatValue");

    if (g_hidSymbols.createClient &&
        g_hidSymbols.setMatching &&
        g_hidSymbols.copyServices &&
        g_hidSymbols.copyProperty &&
        g_hidSymbols.copyEvent &&
        g_hidSymbols.getFloatValue) {
        g_hidSymbols.available = true;
    }
}

bool hw_iohid_is_available(void) {
    pthread_once(&g_hidOnce, hw_iohid_load_symbols);
    return g_hidSymbols.available;
}

size_t hw_iohid_read_temperature_sensors(HWHIDTemperatureReading *buffer, size_t maxCount) {
    if (!buffer || maxCount == 0) {
        return 0;
    }

    pthread_once(&g_hidOnce, hw_iohid_load_symbols);
    if (!g_hidSymbols.available) {
        return 0;
    }

    CFTypeRef client = g_hidSymbols.createClient(kCFAllocatorDefault);
    if (!client) {
        return 0;
    }

    const int32_t usagePageVal = 0xFF00; // kHIDPage_AppleVendor
    const int32_t usageVal = 5;          // kHIDUsage_AppleVendor_TemperatureSensor
    CFNumberRef usagePage = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &usagePageVal);
    CFNumberRef usage = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &usageVal);

    CFStringRef keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    CFTypeRef values[2] = { usagePage, usage };
    CFDictionaryRef matching = CFDictionaryCreate(
        kCFAllocatorDefault,
        (const void **)keys,
        (const void **)values,
        2,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );

    if (usagePage) CFRelease(usagePage);
    if (usage) CFRelease(usage);

    if (!matching) {
        CFRelease(client);
        return 0;
    }

    g_hidSymbols.setMatching(client, matching);
    CFRelease(matching);

    CFArrayRef services = g_hidSymbols.copyServices(client);
    if (!services) {
        CFRelease(client);
        return 0;
    }

    const int64_t kIOHIDEventTypeTemperature = 15;
    const int32_t kIOHIDEventFieldTemperatureLevel = (15 << 16);

    CFIndex count = CFArrayGetCount(services);
    size_t written = 0;

    for (CFIndex i = 0; i < count && written < maxCount; i++) {
        CFTypeRef service = CFArrayGetValueAtIndex(services, i);
        if (!service) {
            continue;
        }

        HWHIDTemperatureReading entry;
        memset(&entry, 0, sizeof(entry));

        CFTypeRef prodRef = g_hidSymbols.copyProperty(service, CFSTR("Product"));
        if (prodRef) {
            if (CFGetTypeID(prodRef) == CFStringGetTypeID()) {
                CFStringGetCString(
                    (CFStringRef)prodRef,
                    entry.product,
                    sizeof(entry.product),
                    kCFStringEncodingUTF8
                );
            }
            CFRelease(prodRef);
        }

        if (entry.product[0] == '\0') {
            continue;
        }

        CFTypeRef event = g_hidSymbols.copyEvent(service, kIOHIDEventTypeTemperature, 0, 0);
        if (event) {
            double temp = g_hidSymbols.getFloatValue(event, kIOHIDEventFieldTemperatureLevel);
            CFRelease(event);
            if (isfinite(temp)) {
                entry.celsius = temp;
                entry.hasValidTemperature = true;
            }
        }

        buffer[written++] = entry;
    }

    CFRelease(services);
    CFRelease(client);
    return written;
}
