// Transport adapted from waydabber/m1ddc, MIT, copyright (c) 2021 waydabber.
// Pinned revision: 04d949794102eb8df01ad3681afff6464a3eede2.
// See THIRD_PARTY_NOTICES.md. TopDrop adds exact selection, ownership, bounded
// enumeration/retries, structured output, and validated volume-only readback.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>

typedef CFTypeRef IOAVServiceRef;
typedef CFDictionaryRef (*DisplayInfoFunction)(CGDirectDisplayID);
typedef IOAVServiceRef (*CreateServiceFunction)(CFAllocatorRef, io_service_t);
typedef IOReturn (*ReadFunction)(IOAVServiceRef, uint32_t, uint32_t, void *, uint32_t);
typedef IOReturn (*WriteFunction)(IOAVServiceRef, uint32_t, uint32_t, void *, uint32_t);

static DisplayInfoFunction displayInfo;
static CreateServiceFunction createService;
static ReadFunction readI2C;
static WriteFunction writeI2C;
static double deadline;

static double monotonicSeconds(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return value.tv_sec + value.tv_nsec / 1e9;
}
static BOOL hasTime(void) { return monotonicSeconds() < deadline; }
static BOOL pauseMicroseconds(useconds_t duration) {
    if (monotonicSeconds() + duration / 1e6 >= deadline) return NO;
    usleep(duration);
    return hasTime();
}
static int emit(NSDictionary *value, int status) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    if (!data || data.length > 262144) {
        fputs("{\"error\":\"responseTooLarge\"}\n", stdout);
        return 1;
    }
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
    return status;
}
static int fail(NSString *message) { return emit(@{@"error": message}, 1); }
static id registryProperty(io_registry_entry_t entry, NSString *key, BOOL recursive) {
    CFTypeRef result = recursive
        ? IORegistryEntrySearchCFProperty(entry, kIOServicePlane, (__bridge CFStringRef)key,
                                         kCFAllocatorDefault, kIORegistryIterateRecursively)
        : IORegistryEntryCreateCFProperty(entry, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
    return CFBridgingRelease(result);
}
static NSString *stringValue(id value) { return [value isKindOfClass:NSString.class] ? value : nil; }

@interface Monitor : NSObject
@property(nonatomic) CGDirectDisplayID displayID;
@property(nonatomic) io_service_t adapter;
@property(nonatomic, copy) NSString *uuid;
@property(nonatomic, copy) NSString *name;
@property(nonatomic) uint32_t vendor;
@property(nonatomic) uint32_t model;
@property(nonatomic) uint32_t serial;
@end
@implementation Monitor
- (void)dealloc { if (_adapter != MACH_PORT_NULL) IOObjectRelease(_adapter); }
@end

// The closest framebuffer ancestor must be the selected display's adapter.
// An unrelated proxy cannot inherit a match from registry enumeration order.
static BOOL proxyBelongsToAdapter(io_service_t proxy, uint64_t expectedID) {
    io_registry_entry_t cursor = proxy;
    IOObjectRetain(cursor);
    for (unsigned depth = 0; depth < 32 && hasTime(); depth++) {
        if (IOObjectConformsTo(cursor, "IOMobileFramebuffer")) {
            uint64_t foundID = 0;
            BOOL matches = IORegistryEntryGetRegistryEntryID(cursor, &foundID) == KERN_SUCCESS
                && foundID == expectedID;
            IOObjectRelease(cursor);
            return matches;
        }
        io_registry_entry_t parent = MACH_PORT_NULL;
        kern_return_t result = IORegistryEntryGetParentEntry(cursor, kIOServicePlane, &parent);
        IOObjectRelease(cursor);
        if (result != KERN_SUCCESS || parent == MACH_PORT_NULL) return NO;
        cursor = parent;
    }
    IOObjectRelease(cursor);
    return NO;
}
// Modern Apple Silicon puts the proxy in a separate DCP branch. Its provider
// publishes an explicit interface-name such as dispext1:dcpav-service-epic:0,
// matching the framebuffer's hardware subsystem dispext1@<address> exactly.
static NSString *adapterSubsystem(io_service_t adapter) {
    if (!IOObjectConformsTo(adapter, "IOMobileFramebuffer")) return nil;
    io_registry_entry_t parent = MACH_PORT_NULL;
    if (IORegistryEntryGetParentEntry(adapter, kIOServicePlane, &parent) != KERN_SUCCESS) return nil;
    io_name_t name = {0};
    kern_return_t result = IORegistryEntryGetName(parent, name);
    IOObjectRelease(parent);
    if (result != KERN_SUCCESS) return nil;
    NSString *token = [[NSString stringWithUTF8String:name] componentsSeparatedByString:@"@"].firstObject;
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"^disp(ext)?[0-9]+$" options:0 error:nil];
    return [pattern numberOfMatchesInString:token options:0 range:NSMakeRange(0, token.length)] == 1 ? token : nil;
}
static BOOL proxyMatchesSubsystem(io_service_t proxy, NSString *subsystem) {
    if (!subsystem) return NO;
    io_registry_entry_t parent = MACH_PORT_NULL;
    if (IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) != KERN_SUCCESS) return NO;
    NSString *epic = stringValue(registryProperty(parent, @"EPICName", NO));
    NSString *interface = stringValue(registryProperty(parent, @"interface-name", NO));
    IOObjectRelease(parent);
    NSArray<NSString *> *parts = [interface componentsSeparatedByString:@":"];
    return [epic isEqualToString:@"dcpav-service-epic"] && parts.count == 3
        && [parts[0] isEqualToString:subsystem] && [parts[1] isEqualToString:epic];
}
static uint32_t chipAddressForProxy(io_service_t proxy) {
    io_registry_entry_t parent = MACH_PORT_NULL;
    if (IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) != KERN_SUCCESS) return 0x37;
    NSString *provider = stringValue(registryProperty(parent, @"EPICProviderClass", NO));
    IOObjectRelease(parent);
    return [provider isEqualToString:@"AppleDCPMCDP29XX"] ? 0xB7 : 0x37;
}
// Returns a retained service only if exactly one external proxy matches.
static IOAVServiceRef copyTransport(Monitor *monitor, uint32_t *chipAddress) {
    if (!createService || !readI2C || !writeI2C || !monitor.adapter || !hasTime()) return NULL;
    uint64_t expectedID = 0;
    if (IORegistryEntryGetRegistryEntryID(monitor.adapter, &expectedID) != KERN_SUCCESS) return NULL;
    io_iterator_t iterator = MACH_PORT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"),
                                    &iterator) != KERN_SUCCESS) return NULL;
    NSString *subsystem = adapterSubsystem(monitor.adapter);
    IOAVServiceRef result = NULL;
    unsigned matches = 0, visited = 0;
    io_service_t entry;
    while (hasTime() && visited++ < 4096 && (entry = IOIteratorNext(iterator)) != MACH_PORT_NULL) {
        io_name_t name = {0};
        BOOL candidate = IORegistryEntryGetName(entry, name) == KERN_SUCCESS
            && strcmp(name, "DCPAVServiceProxy") == 0
            && (proxyBelongsToAdapter(entry, expectedID) || proxyMatchesSubsystem(entry, subsystem))
            && [stringValue(registryProperty(entry, @"Location", YES)) isEqualToString:@"External"];
        if (candidate) {
            matches++;
            if (matches == 1) {
                result = createService(kCFAllocatorDefault, entry);
                *chipAddress = chipAddressForProxy(entry);
            }
        }
        IOObjectRelease(entry);
    }
    BOOL complete = hasTime() && visited < 4096;
    IOObjectRelease(iterator);
    if (matches != 1 || !complete) {
        if (result) CFRelease(result);
        return NULL;
    }
    return result;
}

static NSArray<Monitor *> *enumerateMonitors(NSString **error) {
    // Ask for capacity each time; retry once if hotplug grows the inventory.
    for (unsigned attempt = 0; attempt < 2 && hasTime(); attempt++) {
        uint32_t count = 0;
        if (CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess || count > 1024) break;
        if (count == 0) return @[];
        CGDirectDisplayID *ids = calloc(count, sizeof(CGDirectDisplayID));
        if (!ids) break;
        uint32_t actual = 0;
        CGError result = CGGetOnlineDisplayList(count, ids, &actual);
        uint32_t after = 0;
        CGError afterResult = CGGetOnlineDisplayList(0, NULL, &after);
        if (result != kCGErrorSuccess || afterResult != kCGErrorSuccess || after > count) {
            free(ids);
            continue;
        }
        NSMutableArray<Monitor *> *monitors = [NSMutableArray array];
        for (uint32_t i = 0; i < actual && hasTime(); i++) {
            CGDirectDisplayID identifier = ids[i];
            if (CGDisplayIsBuiltin(identifier)) continue;
            NSDictionary *info = displayInfo ? CFBridgingRelease(displayInfo(identifier)) : nil;
            if ([info[@"kCGDisplayIsVirtualDevice"] boolValue] || [info[@"kCGDisplayIsAirPlay"] boolValue]) continue;
            NSString *uuid = stringValue(info[@"kCGDisplayUUID"]);
            NSUUID *canonicalUUID = uuid ? [[NSUUID alloc] initWithUUIDString:uuid] : nil;
            if (!canonicalUUID) continue;
            Monitor *monitor = [Monitor new];
            monitor.displayID = identifier;
            monitor.uuid = canonicalUUID.UUIDString;
            monitor.vendor = CGDisplayVendorNumber(identifier);
            monitor.model = CGDisplayModelNumber(identifier);
            monitor.serial = CGDisplaySerialNumber(identifier);
            NSString *location = stringValue(info[@"IODisplayLocation"]);
            if (location) monitor.adapter = IORegistryEntryCopyFromPath(kIOMainPortDefault, (__bridge CFStringRef)location);
            NSDictionary *attributes = monitor.adapter ? registryProperty(monitor.adapter, @"DisplayAttributes", YES) : nil;
            NSDictionary *product = [attributes isKindOfClass:NSDictionary.class] ? attributes[@"ProductAttributes"] : nil;
            monitor.name = [product isKindOfClass:NSDictionary.class] ? stringValue(product[@"ProductName"]) : nil;
            NSDictionary *names = info[@"DisplayProductName"];
            if (!monitor.name && [names isKindOfClass:NSDictionary.class]) {
                monitor.name = stringValue(names[@"en_US"]) ?: stringValue(names.allValues.firstObject);
            }
            if (!monitor.name.length) monitor.name = @"External monitor";
            if (monitor.name.length > 256) monitor.name = [monitor.name substringToIndex:256];
            [monitors addObject:monitor];
        }
        free(ids);
        if (!hasTime()) break;
        return monitors;
    }
    *error = hasTime() ? @"displayEnumerationFailed" : @"timeout";
    return nil;
}

typedef struct { uint16_t current; uint16_t maximum; } Volume;
static BOOL writePacket(IOAVServiceRef service, uint32_t chip, uint8_t *bytes, uint32_t length) {
    // m1ddc sends each request twice. Keep fixed packet lengths, including a
    // zero checksum byte when applicable, rather than trimming trailing zeros.
    for (unsigned cycle = 0; cycle < 2; cycle++) {
        if (!pauseMicroseconds(10000) || writeI2C(service, chip, 0x51, bytes, length) != KERN_SUCCESS) return NO;
    }
    return YES;
}
static BOOL readVolumeOnce(IOAVServiceRef service, uint32_t chip, Volume *value) {
    uint8_t request[] = {0x82, 0x01, 0x62, 0x6e ^ 0x82 ^ 0x01 ^ 0x62};
    if (!writePacket(service, chip, request, sizeof(request)) || !pauseMicroseconds(50000)) return NO;
    uint8_t reply[12] = {0};
    if (readI2C(service, chip, 0x51, reply, sizeof(reply)) != KERN_SUCCESS || !hasTime()) return NO;
    // Source, payload length, reply opcode, success, volume VCP, continuous
    // control type, max/current, and checksum all have to agree.
    if (reply[0] != 0x6e || reply[1] != 0x88 || reply[2] != 0x02 || reply[3] != 0
        || reply[4] != 0x62 || reply[5] != 0) return NO;
    uint8_t checksum = 0x50;
    for (unsigned i = 0; i < 10; i++) checksum ^= reply[i];
    if (checksum != reply[10]) return NO;
    uint16_t maximum = ((uint16_t)reply[6] << 8) | reply[7];
    uint16_t current = ((uint16_t)reply[8] << 8) | reply[9];
    if (maximum == 0 || current > maximum) return NO;
    *value = (Volume){.current = current, .maximum = maximum};
    return YES;
}
static BOOL readVolume(IOAVServiceRef service, uint32_t chip, Volume *value) {
    for (unsigned attempt = 0; attempt < 3 && hasTime(); attempt++) {
        if (readVolumeOnce(service, chip, value)) return YES;
        if (!pauseMicroseconds(50000)) break;
    }
    return NO;
}
// Power is an enumerated VCP feature, not a continuous volume range.
static BOOL readPowerOnce(IOAVServiceRef service, uint32_t chip, uint16_t *mode) {
    uint8_t request[] = {0x82, 0x01, 0xd6, 0x6e ^ 0x82 ^ 0x01 ^ 0xd6};
    if (!writePacket(service, chip, request, sizeof(request)) || !pauseMicroseconds(50000)) return NO;
    uint8_t reply[12] = {0};
    if (readI2C(service, chip, 0x51, reply, sizeof(reply)) != KERN_SUCCESS || !hasTime()) return NO;
    if (reply[0] != 0x6e || reply[1] != 0x88 || reply[2] != 2 || reply[3] != 0
        || reply[4] != 0xd6 || reply[5] > 1) return NO;
    uint8_t checksum = 0x50;
    for (unsigned i = 0; i < 10; i++) checksum ^= reply[i];
    uint16_t current = ((uint16_t)reply[8] << 8) | reply[9];
    if (checksum != reply[10] || current < 1 || current > 5) return NO;
    *mode = current;
    return YES;
}
static BOOL writePowerOffOnce(IOAVServiceRef service, uint32_t chip) {
    uint8_t bytes[] = {0x84, 0x03, 0xd6, 0, 5, 0};
    bytes[5] = 0x6e ^ 0x51 ^ bytes[0] ^ bytes[1] ^ bytes[2] ^ bytes[3] ^ bytes[4];
    // A disconnect may follow immediately. Never repeat a power write.
    return hasTime() && writeI2C(service, chip, 0x51, bytes, sizeof(bytes)) == KERN_SUCCESS;
}
static BOOL monitorStillPresent(Monitor *monitor) {
    if (!CGDisplayIsOnline(monitor.displayID) || CGDisplayIsBuiltin(monitor.displayID)) return NO;
    NSDictionary *info = displayInfo ? CFBridgingRelease(displayInfo(monitor.displayID)) : nil;
    NSString *value = stringValue(info[@"kCGDisplayUUID"]);
    return value != nil && [value caseInsensitiveCompare:monitor.uuid] == NSOrderedSame;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        deadline = monotonicSeconds() + 3.0; // Parent also has a four-second hard deadline.
        if (argc < 2) return fail(@"invalidArguments");
        NSString *command = [NSString stringWithUTF8String:argv[1]];
        BOOL listing = [command isEqualToString:@"list"];
        BOOL setting = [command isEqualToString:@"setVolume"];
        BOOL reading = [command isEqualToString:@"readVolume"];
        BOOL powerReading = [command isEqualToString:@"readPower"];
        BOOL powerOff = [command isEqualToString:@"powerOff"];
        if ((!listing && !setting && !reading && !powerReading && !powerOff) || argc != (listing ? 2 : setting ? 4 : 3)) return fail(@"invalidArguments");
        NSUUID *requested = listing ? nil : [[NSUUID alloc] initWithUUIDString:[NSString stringWithUTF8String:argv[2]]];
        if (!listing && !requested) return fail(@"invalidDisplayIdentity");
        long rawValue = 0;
        if (setting) {
            const char *text = argv[3];
            if (!*text) return fail(@"invalidVolume");
            for (const char *c = text; *c; c++) if (*c < '0' || *c > '9') return fail(@"invalidVolume");
            errno = 0;
            char *end = NULL;
            rawValue = strtol(text, &end, 10);
            if (errno || !end || *end || rawValue < 0 || rawValue > UINT16_MAX) return fail(@"invalidVolume");
        }
        // Missing private Apple APIs are an ordinary unavailable-transport state.
        displayInfo = (DisplayInfoFunction)dlsym(RTLD_DEFAULT, "CoreDisplay_DisplayCreateInfoDictionary");
        createService = (CreateServiceFunction)dlsym(RTLD_DEFAULT, "IOAVServiceCreateWithService");
        readI2C = (ReadFunction)dlsym(RTLD_DEFAULT, "IOAVServiceReadI2C");
        writeI2C = (WriteFunction)dlsym(RTLD_DEFAULT, "IOAVServiceWriteI2C");
        NSString *error = nil;
        NSArray<Monitor *> *monitors = enumerateMonitors(&error);
        if (!monitors) return fail(error);
        if (listing) {
            NSMutableArray *displays = [NSMutableArray array];
            for (Monitor *monitor in monitors) {
                NSUInteger duplicates = 0;
                for (Monitor *other in monitors) if ([other.uuid isEqualToString:monitor.uuid]) duplicates++;
                uint32_t chip = 0;
                IOAVServiceRef service = duplicates == 1 ? copyTransport(monitor, &chip) : NULL;
                [displays addObject:@{@"identity": @{@"uuid": monitor.uuid, @"name": monitor.name,
                    @"vendor": @(monitor.vendor), @"model": @(monitor.model), @"serial": @(monitor.serial)},
                    @"ddcSupported": service ? @YES : @NO}];
                if (service) CFRelease(service);
            }
            return hasTime() ? emit(@{@"displays": displays}, 0) : fail(@"timeout");
        }
        NSMutableArray<Monitor *> *matches = [NSMutableArray array];
        for (Monitor *monitor in monitors) if ([monitor.uuid isEqualToString:requested.UUIDString]) [matches addObject:monitor];
        if (matches.count == 0) return fail(@"displayUnavailable");
        if (matches.count != 1) return fail(@"ambiguousDisplayIdentity");
        Monitor *monitor = matches.firstObject;
        uint32_t chip = 0;
        IOAVServiceRef service = copyTransport(monitor, &chip);
        if (!service) return fail(hasTime() ? @"ddcUnavailable" : @"timeout");
        if (powerReading || powerOff) {
            uint16_t mode = 0;
            if (!monitorStillPresent(monitor) || !readPowerOnce(service, chip, &mode)
                || !monitorStillPresent(monitor)) {
                CFRelease(service);
                return fail(@"powerReadFailed");
            }
            if (powerReading) { CFRelease(service); return emit(@{@"mode": @(mode)}, 0); }
            if (mode != 1) { CFRelease(service); return fail(@"monitorAlreadyOff"); }
            if (!monitorStillPresent(monitor) || !hasTime()) {
                CFRelease(service); return fail(@"displayUnavailable");
            }
            BOOL delivered = writePowerOffOnce(service, chip);
            if (!delivered) { CFRelease(service); return fail(@"powerOutcomeUnknown"); }
            id observed = [NSNull null];
            if (pauseMicroseconds(150000) && monitorStillPresent(monitor)
                && readPowerOnce(service, chip, &mode)) observed = @(mode);
            CFRelease(service);
            return emit(@{@"requested": @YES, @"observedMode": observed}, 0);
        }
        Volume value = {0};
        BOOL success = monitorStillPresent(monitor) && readVolume(service, chip, &value) && monitorStillPresent(monitor);
        error = @"volumeReadFailed";
        if (success && setting) {
            if (rawValue > value.maximum) {
                CFRelease(service);
                return fail(@"volumeOutOfRange");
            }
            uint8_t bytes[] = {0x84, 0x03, 0x62, (uint8_t)(rawValue >> 8), (uint8_t)rawValue, 0};
            bytes[5] = 0x6e ^ 0x51 ^ bytes[0] ^ bytes[1] ^ bytes[2] ^ bytes[3] ^ bytes[4];
            success = monitorStillPresent(monitor) && writePacket(service, chip, bytes, sizeof(bytes));
            error = @"volumeWriteFailed";
            if (success) {
                // Read during settling without repeating the write. Return actual
                // hardware values; a differing valid readback is never fabricated.
                BOOL gotReadback = NO;
                for (unsigned attempt = 0; attempt < 3 && pauseMicroseconds(50000); attempt++) {
                    Volume actual;
                    if (monitorStillPresent(monitor) && readVolumeOnce(service, chip, &actual)) {
                        value = actual;
                        gotReadback = YES;
                        if (actual.current == rawValue) break;
                    }
                }
                success = gotReadback && monitorStillPresent(monitor);
                error = @"volumeReadbackFailed";
            }
        }
        CFRelease(service);
        if (!success) return fail(hasTime() ? error : @"timeout");
        return emit(@{@"current": @(value.current), @"maximum": @(value.maximum)}, 0);
    }
}
