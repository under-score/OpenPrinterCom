#ifndef OPC_USB_PIPE_H
#define OPC_USB_PIPE_H

#include <stdint.h>

/* Small C layer over IOKit's USB interface API (IOUSBLib). */

typedef struct {
    uint32_t location;          /* identifies the port the device is attached to */
    uint16_t vendor;
    uint16_t product;
    uint8_t number;             /* bInterfaceNumber */
    uint8_t interfaceClass;     /* 7 = printer, 255 = vendor specific */
    uint8_t busy;               /* 1 = another program has opened the interface */
    char name[256];             /* USB product string */
    char serial[256];           /* USB serial string */
    char deviceID[1024];        /* IEEE 1284 device ID, printer class only */
} OPCUSBInterface;

typedef struct OPCUSBPipe OPCUSBPipe;

/* Lists printer class and vendor specific interfaces of Epson devices. Returns the count. */
int opc_usb_list(OPCUSBInterface *out, int max);

/* All functions below return 0 on success or an IOReturn code. */
int32_t opc_usb_open(uint32_t location, uint8_t number, OPCUSBPipe **out);
int32_t opc_usb_write(OPCUSBPipe *pipe, const uint8_t *data, uint32_t length, uint32_t timeoutMs);
/* On timeout the result is 0 and *length is 0. */
int32_t opc_usb_read(OPCUSBPipe *pipe, uint8_t *buffer, uint32_t *length, uint32_t timeoutMs);
void opc_usb_close(OPCUSBPipe *pipe);

/* 1 if the code means that another program uses the interface. */
int opc_usb_is_busy(int32_t code);

#endif
