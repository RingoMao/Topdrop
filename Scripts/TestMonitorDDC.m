// Compile the actual helper implementation with fake I/O. No test issues a
// monitor transaction, including command-line validation through --helper.
#define main helper_main
#include "../Sources/TopDropMonitorDDC/main.m"
#undef main
#include <assert.h>

static uint8_t fixture[12];
static unsigned writeCount;
static BOOL powerFixture;
static BOOL powerWriteFailure;
static IOReturn fakeWrite(IOAVServiceRef service, uint32_t chip, uint32_t address, void *bytes, uint32_t length) {
    if (powerFixture) {
        assert(chip == 0x37 && address == 0x51);
        const uint8_t get[] = {0x82, 0x01, 0xd6, 0x3b};
        const uint8_t off[] = {0x84, 0x03, 0xd6, 0, 5, 0x6b};
        assert((length == 4 && memcmp(bytes, get, 4) == 0)
            || (length == 6 && memcmp(bytes, off, 6) == 0));
        writeCount++;
        return powerWriteFailure ? kIOReturnError : KERN_SUCCESS;
    }
    assert(chip == 0x37 && address == 0x51 && length == 4);
    const uint8_t expected[] = {0x82, 0x01, 0x62, 0x8f};
    assert(memcmp(bytes, expected, 4) == 0);
    writeCount++;
    return KERN_SUCCESS;
}
static IOReturn fakeRead(IOAVServiceRef service, uint32_t chip, uint32_t address, void *bytes, uint32_t length) {
    assert(length == sizeof(fixture));
    memcpy(bytes, fixture, length);
    return KERN_SUCCESS;
}
static void checksum(void) {
    fixture[10] = 0x50;
    for (unsigned i = 0; i < 10; i++) fixture[10] ^= fixture[i];
}
static void resetFixture(void) {
    const uint8_t valid[] = {0x6e, 0x88, 0x02, 0, 0x62, 0, 0, 100, 0, 27, 0, 0};
    memcpy(fixture, valid, sizeof(fixture));
    checksum();
    deadline = monotonicSeconds() + 3;
    writeCount = 0;
}

int main(int argc, const char *argv[]) {
    if (argc > 1 && strcmp(argv[1], "--helper") == 0) return helper_main(argc - 1, argv + 1);
    @autoreleasepool {
        readI2C = fakeRead;
        writeI2C = fakeWrite;
        Volume value = {0};
        resetFixture();
        assert(readVolumeOnce(NULL, 0x37, &value));
        assert(value.current == 27 && value.maximum == 100 && writeCount == 2);
        // Invalid header fields must fail even when their checksum is valid.
        for (unsigned index = 0; index < 6; index++) {
            resetFixture();
            fixture[index] ^= 1;
            checksum();
            assert(!readVolumeOnce(NULL, 0x37, &value));
        }
        resetFixture(); fixture[10] ^= 1;
        assert(!readVolumeOnce(NULL, 0x37, &value));
        resetFixture(); fixture[7] = 0; checksum();
        assert(!readVolumeOnce(NULL, 0x37, &value));
        resetFixture(); fixture[9] = 101; checksum();
        assert(!readVolumeOnce(NULL, 0x37, &value));
        // MCCS values are 16-bit, not restricted to a presumed 0...100 scale.
        resetFixture(); fixture[6] = 1; fixture[7] = 244; fixture[8] = 1; fixture[9] = 44; checksum();
        assert(readVolumeOnce(NULL, 0x37, &value) && value.current == 300 && value.maximum == 500);
        resetFixture(); deadline = monotonicSeconds() - 1;
        assert(!readVolumeOnce(NULL, 0x37, &value) && writeCount == 0);
        resetFixture(); fixture[10] ^= 1;
        assert(!readVolume(NULL, 0x37, &value) && writeCount == 6);
        powerFixture = YES;
        uint16_t mode = 0;
        for (uint8_t type = 0; type <= 1; type++) {
            for (uint8_t current = 1; current <= 5; current++) {
                resetFixture(); fixture[4] = 0xd6; fixture[5] = type;
                fixture[7] = 0; fixture[9] = current; checksum();
                assert(readPowerOnce(NULL, 0x37, &mode) && mode == current);
            }
        }
        for (unsigned index = 0; index < 6; index++) {
            resetFixture(); fixture[4] = 0xd6;
            fixture[index] = index == 5 ? 2 : fixture[index] ^ 1; checksum();
            assert(!readPowerOnce(NULL, 0x37, &mode));
        }
        resetFixture(); fixture[4] = 0xd6; fixture[9] = 6; checksum();
        assert(!readPowerOnce(NULL, 0x37, &mode));
        resetFixture(); fixture[4] = 0xd6; checksum(); fixture[10] ^= 1;
        assert(!readPowerOnce(NULL, 0x37, &mode));
        resetFixture(); assert(writePowerOffOnce(NULL, 0x37) && writeCount == 1);
        resetFixture(); powerWriteFailure = YES;
        assert(!writePowerOffOnce(NULL, 0x37) && writeCount == 1);
        resetFixture(); deadline = monotonicSeconds() - 1;
        assert(!writePowerOffOnce(NULL, 0x37) && writeCount == 0);
        puts("21 power parsing, exact packet, single-write, failure, and deadline checks passed.");
        puts("13 DDC packet, retry, and deadline checks passed with fake I/O.");
    }
    return 0;
}
