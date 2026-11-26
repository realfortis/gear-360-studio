#ifndef GEAR_USB_H
#define GEAR_USB_H

#include <stdint.h>

typedef struct GearUSB GearUSB;

enum {
    GearUSBNotFound = 1,
    GearUSBInUse = 2,
    GearUSBUnavailable = 3,
    GearUSBSystemInUse = 4
};

GearUSB *GearUSBOpen(int *status, int *namedCamera);
void GearUSBClose(GearUSB *connection);
uint16_t GearUSBPacketSize(GearUSB *connection);
int32_t GearUSBRead(GearUSB *connection, void *buffer, uint32_t *length);
int32_t GearUSBWrite(GearUSB *connection, const void *buffer, uint32_t length);

#endif
