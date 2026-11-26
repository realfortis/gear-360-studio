#include "GearUSB.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdlib.h>
#include <unistd.h>

struct GearUSB {
    IOUSBInterfaceInterface300 **interface;
    UInt8 inPipe;
    UInt8 outPipe;
    UInt16 packetSize;
};

static CFTypeRef property(io_service_t service, CFStringRef key) {
    return IORegistryEntrySearchCFProperty(service, kIOServicePlane, key, kCFAllocatorDefault,
                                           kIORegistryIterateParents | kIORegistryIterateRecursively);
}

static int numberProperty(io_service_t service, CFStringRef key) {
    CFTypeRef value = property(service, key);
    int number = -1;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberIntType, &number);
    }
    if (value) CFRelease(value);
    return number;
}

static int hasText(io_service_t service, CFStringRef key, CFStringRef text) {
    CFTypeRef value = property(service, key);
    int found = value && CFGetTypeID(value) == CFStringGetTypeID() &&
        CFStringFind(value, text, kCFCompareCaseInsensitive).location != kCFNotFound;
    if (value) CFRelease(value);
    return found;
}

static GearUSB *openInterface(io_service_t service, int *status) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn result = IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID,
                                                        kIOCFPlugInInterfaceID, &plugin, &score);
    if (result != kIOReturnSuccess || !plugin) {
        *status = GearUSBUnavailable;
        return NULL;
    }
    IOUSBInterfaceInterface300 **interface = NULL;
    HRESULT queried = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300),
                                                 (LPVOID *)&interface);
    IODestroyPlugInInterface(plugin);
    if (queried || !interface) {
        *status = GearUSBUnavailable;
        return NULL;
    }

    result = (*interface)->USBInterfaceOpen(interface);
    if (result != kIOReturnSuccess) {
        *status = result == kIOReturnExclusiveAccess ? GearUSBInUse : GearUSBUnavailable;
        (*interface)->Release(interface);
        return NULL;
    }

    UInt8 count = 0, inPipe = 0, outPipe = 0;
    UInt16 inPacket = 0;
    if ((*interface)->GetNumEndpoints(interface, &count) == kIOReturnSuccess) {
        for (unsigned int pipe = 1; pipe <= count; ++pipe) {
            UInt8 direction, number, transfer, interval;
            UInt16 packet;
            if ((*interface)->GetPipeProperties(interface, (UInt8)pipe, &direction, &number, &transfer,
                                                 &packet, &interval) != kIOReturnSuccess ||
                transfer != kUSBBulk) continue;
            if (direction == kUSBIn) {
                inPipe = (UInt8)pipe;
                inPacket = packet;
            }
            if (direction == kUSBOut) outPipe = (UInt8)pipe;
        }
    }
    GearUSB *connection = inPipe && outPipe && inPacket >= 16 ? calloc(1, sizeof(GearUSB)) : NULL;
    if (!connection) {
        (*interface)->USBInterfaceClose(interface);
        (*interface)->Release(interface);
        *status = GearUSBUnavailable;
        return NULL;
    }
    connection->interface = interface;
    connection->inPipe = inPipe;
    connection->outPipe = outPipe;
    connection->packetSize = inPacket;
    return connection;
}

static int isGearMTP(io_service_t service) {
    return numberProperty(service, CFSTR("idVendor")) == 0x04e8 &&
        numberProperty(service, CFSTR("idProduct")) == 0x6860 &&
        hasText(service, CFSTR("USB Product Name"), CFSTR("SAMSUNG_Tizen")) &&
        hasText(service, CFSTR("USB Interface Name"), CFSTR("Samsung MTP"));
}

static int reenumerate(io_service_t service) {
    io_registry_entry_t device = 0;
    if (IORegistryEntryGetParentEntry(service, kIOServicePlane, &device) != kIOReturnSuccess) return 0;
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn status = IOCreatePlugInInterfaceForService(device, kIOUSBDeviceUserClientTypeID,
                                                        kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(device);
    if (status != kIOReturnSuccess || !plugin) return 0;
    IOUSBDeviceInterface300 **usb = NULL;
    HRESULT queried = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID300),
                                                 (LPVOID *)&usb);
    IODestroyPlugInInterface(plugin);
    if (queried || !usb) return 0;
    status = (*usb)->USBDeviceOpen(usb);
    if (status == kIOReturnSuccess) {
        status = (*usb)->USBDeviceReEnumerate(usb, 0);
        (*usb)->USBDeviceClose(usb);
    }
    (*usb)->Release(usb);
    return status == kIOReturnSuccess;
}

static GearUSB *findCamera(int *status, int *namedCamera, int location, int *recoveryLocation) {
    int recordedFailure = 0;
    for (int pass = 0; pass < 2; ++pass) {
        io_iterator_t iterator = 0;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"),
                                         &iterator) != kIOReturnSuccess) continue;
        io_service_t service;
        while ((service = IOIteratorNext(iterator))) {
            int gear = isGearMTP(service);
            int named = hasText(service, CFSTR("USB Product Name"), CFSTR("Gear 360")) ||
                        hasText(service, CFSTR("USB Product Name"), CFSTR("SM-R210"));
            int stillImage = numberProperty(service, CFSTR("bInterfaceClass")) == 0x06;
            int mtp = hasText(service, CFSTR("USB Interface Name"), CFSTR("MTP"));
            int samsung = numberProperty(service, CFSTR("idVendor")) == 0x04e8;
            int port = numberProperty(service, CFSTR("locationID"));
            int candidate = (stillImage || mtp) && (location < 0 || (port == location && gear)) &&
                (pass == 0 ? named || gear : samsung && !named && !gear);
            int openStatus = GearUSBNotFound;
            GearUSB *connection = candidate ? openInterface(service, &openStatus) : NULL;
            if (!connection && candidate) {
                if (openStatus == GearUSBInUse && hasText(service, CFSTR("UsbExclusiveOwner"), CFSTR(", ptpcamerad"))) {
                    openStatus = GearUSBSystemInUse;
                }
                if (!recordedFailure) {
                    *status = openStatus;
                    recordedFailure = 1;
                }
                if (gear && openStatus == GearUSBSystemInUse && recoveryLocation && port >= 0 && reenumerate(service)) {
                    *recoveryLocation = port;
                    IOObjectRelease(service);
                    IOObjectRelease(iterator);
                    return NULL;
                }
            }
            IOObjectRelease(service);
            if (connection) {
                IOObjectRelease(iterator);
                *namedCamera = named;
                *status = 0;
                return connection;
            }
        }
        IOObjectRelease(iterator);
    }
    return NULL;
}

GearUSB *GearUSBOpen(int *status, int *namedCamera) {
    *status = GearUSBNotFound;
    *namedCamera = 0;
    int location = -1;
    GearUSB *connection = findCamera(status, namedCamera, -1, &location);
    // Reclaim only the Gear on the original port following a targeted reconnect.
    for (int attempt = 0; !connection && location >= 0 && attempt < 200; ++attempt) {
        usleep(10000);
        connection = findCamera(status, namedCamera, location, NULL);
    }
    return connection;
}

void GearUSBClose(GearUSB *connection) {
    IOUSBInterfaceInterface300 **interface = connection->interface;
    (*interface)->USBInterfaceClose(interface);
    (*interface)->Release(interface);
    free(connection);
}

uint16_t GearUSBPacketSize(GearUSB *connection) {
    return connection->packetSize;
}

int32_t GearUSBRead(GearUSB *connection, void *buffer, uint32_t *length) {
    IOUSBInterfaceInterface300 **interface = connection->interface;
    return (*interface)->ReadPipeTO(interface, connection->inPipe, buffer, length, 4000, 12000);
}

int32_t GearUSBWrite(GearUSB *connection, const void *buffer, uint32_t length) {
    IOUSBInterfaceInterface300 **interface = connection->interface;
    return (*interface)->WritePipeTO(interface, connection->outPipe, (void *)buffer, length, 4000, 12000);
}
