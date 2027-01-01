#include "USBPipe.h"

#include <stdlib.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

#define EPSON_VENDOR 0x04B8

typedef IOUSBInterfaceInterface190 **USBInterface;

struct OPCUSBPipe {
    USBInterface interface;
    UInt8 in;
    UInt8 out;
};

static USBInterface create_interface(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID,
                                          &plugin, &score) != kIOReturnSuccess || plugin == NULL) {
        return NULL;
    }
    USBInterface interface = NULL;
    HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID190),
                                               (LPVOID *)&interface);
    IODestroyPlugInInterface(plugin);
    return result == S_OK ? interface : NULL;
}

/* Reads a string property of the interface or of the device that owns it. */
static void copy_string(io_service_t service, const char *const *keys, int count, char *out, size_t size) {
    out[0] = 0;
    for (int i = 0; i < count && out[0] == 0; i++) {
        CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, keys[i], kCFStringEncodingUTF8);
        if (key == NULL) { continue; }
        CFTypeRef value = IORegistryEntrySearchCFProperty(service, kIOServicePlane, key, kCFAllocatorDefault,
                                                          kIORegistryIterateRecursively | kIORegistryIterateParents);
        CFRelease(key);
        if (value == NULL) { continue; }
        if (CFGetTypeID(value) != CFStringGetTypeID()
            || !CFStringGetCString((CFStringRef)value, out, (CFIndex)size, kCFStringEncodingUTF8)) {
            out[0] = 0;
        }
        CFRelease(value);
    }
}

/* Printer class request GET_DEVICE_ID. The interface must be open. */
static void read_device_id(USBInterface interface, UInt8 number, char *out, size_t size) {
    UInt8 buffer[1024];
    UInt8 alternate = 0;
    memset(buffer, 0, sizeof buffer);
    (*interface)->GetAlternateSetting(interface, &alternate);
    IOUSBDevRequestTO request;
    memset(&request, 0, sizeof request);
    request.bmRequestType = USBmakebmRequestType(kUSBIn, kUSBClass, kUSBInterface);
    request.bRequest = 0;
    request.wValue = 0;
    request.wIndex = (UInt16)((number << 8) | alternate);
    request.wLength = sizeof buffer;
    request.pData = buffer;
    request.noDataTimeout = 1000;
    request.completionTimeout = 1000;
    if ((*interface)->ControlRequestTO(interface, 0, &request) != kIOReturnSuccess || request.wLenDone <= 2) { return; }
    /* The first two bytes hold the total length, big endian. */
    size_t length = ((size_t)buffer[0] << 8) | buffer[1];
    if (length > request.wLenDone || length < 2) { length = request.wLenDone; }
    length -= 2;
    if (length > size - 1) { length = size - 1; }
    memcpy(out, buffer + 2, length);
    out[length] = 0;
}

static io_iterator_t all_interfaces(void) {
    const char *const classes[] = { "IOUSBInterface", "IOUSBHostInterface" };
    for (int i = 0; i < 2; i++) {
        io_iterator_t iterator = 0;
        CFMutableDictionaryRef match = IOServiceMatching(classes[i]);
        /* Port 0 is the default main port. The dictionary is consumed by the call. */
        if (match == NULL || IOServiceGetMatchingServices(0, match, &iterator) != kIOReturnSuccess) { continue; }
        io_service_t first = IOIteratorNext(iterator);
        if (first != 0) {
            IOObjectRelease(first);
            IOIteratorReset(iterator);
            return iterator;
        }
        IOObjectRelease(iterator);
    }
    return 0;
}

int opc_usb_list(OPCUSBInterface *out, int max) {
    static const char *const nameKeys[] = { "USB Product Name", "kUSBProductString" };
    static const char *const serialKeys[] = { "USB Serial Number", "kUSBSerialNumberString" };
    io_iterator_t iterator = all_interfaces();
    if (iterator == 0) { return 0; }
    int count = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != 0) {
        USBInterface interface = count < max ? create_interface(service) : NULL;
        if (interface != NULL) {
            UInt16 vendor = 0, product = 0;
            UInt32 location = 0;
            UInt8 kind = 0, number = 0;
            (*interface)->GetDeviceVendor(interface, &vendor);
            (*interface)->GetDeviceProduct(interface, &product);
            (*interface)->GetLocationID(interface, &location);
            (*interface)->GetInterfaceClass(interface, &kind);
            (*interface)->GetInterfaceNumber(interface, &number);
            if (vendor == EPSON_VENDOR && (kind == 7 || kind == 255)) {
                OPCUSBInterface *entry = &out[count++];
                memset(entry, 0, sizeof *entry);
                entry->location = location;
                entry->vendor = vendor;
                entry->product = product;
                entry->number = number;
                entry->interfaceClass = kind;
                copy_string(service, nameKeys, 2, entry->name, sizeof entry->name);
                copy_string(service, serialKeys, 2, entry->serial, sizeof entry->serial);
                if (kind == 7) {
                    IOReturn result = (*interface)->USBInterfaceOpen(interface);
                    if (result == kIOReturnSuccess) {
                        read_device_id(interface, number, entry->deviceID, sizeof entry->deviceID);
                        (*interface)->USBInterfaceClose(interface);
                    } else if (result == kIOReturnExclusiveAccess) {
                        entry->busy = 1;
                    }
                }
            }
            (*interface)->Release(interface);
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    return count;
}

/* Finds the bulk endpoints of the current alternate setting. */
static int find_pipes(OPCUSBPipe *pipe) {
    UInt8 count = 0;
    pipe->in = 0;
    pipe->out = 0;
    if ((*pipe->interface)->GetNumEndpoints(pipe->interface, &count) != kIOReturnSuccess) { return 0; }
    for (UInt8 i = 1; i <= count; i++) {
        UInt8 direction = 0, number = 0, type = 0, interval = 0;
        UInt16 packet = 0;
        if ((*pipe->interface)->GetPipeProperties(pipe->interface, i, &direction, &number, &type, &packet, &interval)
            != kIOReturnSuccess || type != kUSBBulk) { continue; }
        if (direction == kUSBIn && pipe->in == 0) { pipe->in = i; }
        if (direction == kUSBOut && pipe->out == 0) { pipe->out = i; }
    }
    return pipe->in != 0 && pipe->out != 0;
}

int32_t opc_usb_open(uint32_t location, uint8_t number, OPCUSBPipe **out) {
    *out = NULL;
    io_iterator_t iterator = all_interfaces();
    if (iterator == 0) { return kIOReturnNoDevice; }
    USBInterface interface = NULL;
    io_service_t service;
    while (interface == NULL && (service = IOIteratorNext(iterator)) != 0) {
        USBInterface candidate = create_interface(service);
        IOObjectRelease(service);
        if (candidate == NULL) { continue; }
        UInt16 vendor = 0;
        UInt32 where = 0;
        UInt8 found = 0;
        (*candidate)->GetDeviceVendor(candidate, &vendor);
        (*candidate)->GetLocationID(candidate, &where);
        (*candidate)->GetInterfaceNumber(candidate, &found);
        if (vendor == EPSON_VENDOR && where == location && found == number) {
            interface = candidate;
        } else {
            (*candidate)->Release(candidate);
        }
    }
    IOObjectRelease(iterator);
    if (interface == NULL) { return kIOReturnNoDevice; }

    IOReturn result = (*interface)->USBInterfaceOpen(interface);
    if (result != kIOReturnSuccess) {
        (*interface)->Release(interface);
        return result;
    }
    OPCUSBPipe *pipe = calloc(1, sizeof *pipe);
    if (pipe == NULL) {
        (*interface)->USBInterfaceClose(interface);
        (*interface)->Release(interface);
        return kIOReturnNoMemory;
    }
    pipe->interface = interface;
    int usable = find_pipes(pipe);
    /* Some printers offer the bidirectional mode only as an alternate setting. */
    for (UInt8 alternate = 1; !usable && alternate < 4; alternate++) {
        if ((*interface)->SetAlternateInterface(interface, alternate) != kIOReturnSuccess) { break; }
        usable = find_pipes(pipe);
    }
    if (!usable) {
        opc_usb_close(pipe);
        return kIOReturnUnsupported;
    }
    *out = pipe;
    return kIOReturnSuccess;
}

int32_t opc_usb_write(OPCUSBPipe *pipe, const uint8_t *data, uint32_t length, uint32_t timeoutMs) {
    IOReturn result = (*pipe->interface)->WritePipeTO(pipe->interface, pipe->out, (void *)data, length, timeoutMs, timeoutMs);
    if (result == kIOUSBPipeStalled || result == kIOUSBTransactionTimeout) {
        (*pipe->interface)->ClearPipeStallBothEnds(pipe->interface, pipe->out);
    }
    return result;
}

int32_t opc_usb_read(OPCUSBPipe *pipe, uint8_t *buffer, uint32_t *length, uint32_t timeoutMs) {
    UInt32 size = *length;
    *length = 0;
    IOReturn result = (*pipe->interface)->ReadPipeTO(pipe->interface, pipe->in, buffer, &size, timeoutMs, timeoutMs);
    if (result == kIOReturnSuccess) {
        *length = size;
        return 0;
    }
    if (result == kIOUSBTransactionTimeout || result == kIOReturnTimeout || result == kIOUSBPipeStalled) {
        /* IOUSBLib requires the data toggle to be synchronised again after a timeout. */
        (*pipe->interface)->ClearPipeStallBothEnds(pipe->interface, pipe->in);
        return result == kIOUSBPipeStalled ? result : 0;
    }
    return result;
}

void opc_usb_close(OPCUSBPipe *pipe) {
    if (pipe == NULL) { return; }
    (*pipe->interface)->USBInterfaceClose(pipe->interface);
    (*pipe->interface)->Release(pipe->interface);
    free(pipe);
}

int opc_usb_is_busy(int32_t code) { return code == kIOReturnExclusiveAccess || code == kIOReturnBusy; }
