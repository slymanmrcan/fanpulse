#ifndef CHARDWARE_PRIVATE_H
#define CHARDWARE_PRIVATE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - AppleSMC 80-byte Kernel Struct

enum {
    HW_SMC_KERNEL_INDEX = 2,
    HW_SMC_CMD_READ_BYTES = 5,
    HW_SMC_CMD_WRITE_BYTES = 6,
    HW_SMC_CMD_READ_INDEX = 8,
    HW_SMC_CMD_READ_KEYINFO = 9,
    HW_SMC_RESULT_SUCCESS = 0,
    HW_SMC_RESULT_KEY_NOT_FOUND = 0x84,
    HW_SMC_RESULT_NOT_WRITABLE = 0x86
};

typedef struct {
    uint8_t major;
    uint8_t minor;
    uint8_t build;
    uint8_t reserved;
    uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t dataAttributes;
} SMCKeyData_keyInfo_t;

typedef struct {
    uint32_t key;
    SMCKeyData_vers_t vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t keyInfo;
    uint8_t result;
    uint8_t status;
    uint8_t data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCParamStruct;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(SMCParamStruct) == 80, "SMCParamStruct must be exactly 80 bytes");
_Static_assert(offsetof(SMCParamStruct, key) == 0, "key offset must be 0");
_Static_assert(offsetof(SMCParamStruct, vers) == 4, "vers offset must be 4");
_Static_assert(offsetof(SMCParamStruct, pLimitData) == 12, "pLimitData offset must be 12");
_Static_assert(offsetof(SMCParamStruct, keyInfo) == 28, "keyInfo offset must be 28");
_Static_assert(offsetof(SMCParamStruct, result) == 40, "result offset must be 40");
_Static_assert(offsetof(SMCParamStruct, status) == 41, "status offset must be 41");
_Static_assert(offsetof(SMCParamStruct, data8) == 42, "data8 offset must be 42");
_Static_assert(offsetof(SMCParamStruct, data32) == 44, "data32 offset must be 44");
_Static_assert(offsetof(SMCParamStruct, bytes) == 48, "bytes offset must be 48");
#endif

// MARK: - Dynamic (dlopen) IOHID Temperature Bridge

typedef struct {
    char product[128];
    double celsius;
    bool hasValidTemperature;
} HWHIDTemperatureReading;

/// Returns true if private IOHIDEventSystemClient symbols resolved cleanly via dlopen/dlsym.
bool hw_iohid_is_available(void);

/// Reads AppleVendor temperature sensors (UsagePage 0xFF00, Usage 5) via dlopen'd IOHID APIs.
/// Returns the number of entries written into `buffer` (up to `maxCount`).
/// Never crashes if private symbols are absent; returns 0 gracefully.
size_t hw_iohid_read_temperature_sensors(HWHIDTemperatureReading *buffer, size_t maxCount);

#ifdef __cplusplus
}
#endif

#endif /* CHARDWARE_PRIVATE_H */
