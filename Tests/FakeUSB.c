#include "../USB/GearUSB.h"
#include <stdlib.h>
#include <string.h>

struct GearUSB {
    uint8_t bytes[1024];
    uint32_t length;
    uint32_t offset;
    uint32_t transaction;
    int sendTerminator;
    int sendResponse;
};

static void put16(uint8_t *bytes, uint16_t value) {
    bytes[0] = value & 255;
    bytes[1] = value >> 8;
}

static void put32(uint8_t *bytes, uint32_t value) {
    put16(bytes, value & 65535);
    put16(bytes + 2, value >> 16);
}

static uint32_t get32(const uint8_t *bytes) {
    return (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8 | (uint32_t)bytes[2] << 16 | (uint32_t)bytes[3] << 24;
}

static unsigned string(uint8_t *bytes, const char *text) {
    unsigned length = (unsigned)strlen(text);
    bytes[0] = (uint8_t)(length + 1);
    for (unsigned i = 0; i <= length; ++i) put16(bytes + 1 + i * 2, (uint8_t)text[i]);
    return 1 + 2 * (length + 1);
}

static void packet(GearUSB *usb, uint32_t payload, uint16_t type, uint16_t code) {
    usb->offset = 0;
    usb->length = 12 + payload;
    put32(usb->bytes, usb->length);
    put16(usb->bytes + 4, type);
    put16(usb->bytes + 6, code);
    put32(usb->bytes + 8, usb->transaction);
}

GearUSB *GearUSBOpen(int *status, int *namedCamera) {
    const char *failure = getenv("GEAR360_FAKE_USB_STATUS");
    if (failure) {
        *status = atoi(failure);
        return NULL;
    }
    *status = 0;
    *namedCamera = 0; // Exercise device identity checking through PTP.
    return calloc(1, sizeof(GearUSB));
}

void GearUSBClose(GearUSB *usb) { free(usb); }
uint16_t GearUSBPacketSize(GearUSB *usb) { (void)usb; return 64; }

int32_t GearUSBWrite(GearUSB *usb, const void *buffer, uint32_t length) {
    const uint8_t *command = buffer;
    if (length < 12 || get32(command) != length || command[4] != 1 || command[5]) return -1;
    uint16_t op = (uint16_t)(command[6] | command[7] << 8);
    usb->transaction = get32(command + 8);
    uint8_t *payload = usb->bytes + 12;
    memset(payload, 0, sizeof(usb->bytes) - 12);
    uint32_t count = 0;
    switch (op) {
        case 0x1001:
            if (usb->transaction) return -1;
            count = 31; // Empty extension string, functional mode and five empty arrays.
            count += string(payload + count, "Samsung");
            count += string(payload + count, "SM-R210");
            break;
        case 0x1002: case 0x1003:
            packet(usb, 0, 3, 0x2001);
            return 0;
        case 0x1004:
            put32(payload, 1);
            put32(payload + 4, 0x00010001);
            count = 8;
            break;
        case 0x1007:
            if (length != 24 || get32(command + 12) != 0x00010001) return -1;
            put32(payload, 3);
            put32(payload + 4, 11);
            put32(payload + 8, 12);
            put32(payload + 12, 13);
            count = 16;
            break;
        case 0x1008: {
            if (length != 16) return -1;
            const uint32_t id = get32(command + 12);
            put16(payload + 4, id == 11 ? 0x3001 : 0x3801);
            put32(payload + 8, 777);
            count = 52 + string(payload + 52, id == 13 ? "360_fixture.JPG" : "skip.txt");
            break;
        }
        case 0x1009:
            if (length != 16 || get32(command + 12) != 13) return -1;
            count = 777;
            for (uint32_t i = 0; i < count; ++i) payload[i] = (uint8_t)(i % 251);
            usb->sendTerminator = 1;
            break;
        default:
            return -1;
    }
    packet(usb, count, 2, op);
    usb->sendResponse = 1;
    return 0;
}

int32_t GearUSBRead(GearUSB *usb, void *buffer, uint32_t *length) {
    if (usb->offset == usb->length) {
        if (usb->sendTerminator) {
            usb->sendTerminator = 0;
            *length = 0;
            return 0;
        }
        if (!usb->sendResponse) return -1;
        usb->sendResponse = 0;
        packet(usb, 0, 3, 0x2001);
    }
    uint32_t count = usb->length - usb->offset;
    if (count > *length) count = *length;
    memcpy(buffer, usb->bytes + usb->offset, count);
    usb->offset += count;
    *length = count;
    return 0;
}
