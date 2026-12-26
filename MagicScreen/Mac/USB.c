#include "USB.h"
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef IOUSBDeviceInterface500 **Dev;
typedef IOUSBInterfaceInterface500 **Face;
struct ms_usb_link { Dev dev; Face face; UInt8 in, out; };

static int number(io_service_t s, CFStringRef k) {
    int v = -1; CFTypeRef r = IORegistryEntryCreateCFProperty(s, k, NULL, 0);
    if (r) { if (CFGetTypeID(r) == CFNumberGetTypeID()) CFNumberGetValue(r, kCFNumberIntType, &v); CFRelease(r); }
    return v;
}
static void words(io_service_t s, CFStringRef k, char *to, int n) {
    to[0] = 0; CFTypeRef r = IORegistryEntryCreateCFProperty(s, k, NULL, 0);
    if (r) { if (CFGetTypeID(r) == CFStringGetTypeID()) CFStringGetCString(r, to, n, kCFStringEncodingUTF8); CFRelease(r); }
}

// Makers of Android phones and tablets. Other USB devices are never spoken to.
static bool maker(int v) {
    static const int all[] = { 0x18d1, 0x04e8, 0x17ef, 0x2717, 0x12d1, 0x339b, 0x22d9, 0x2a70, 0x2d95, 0x22b8, 0x0fce, 0x1004, 0x0b05, 0x0502, 0x1bbb, 0x2e04, 0x19d2, 0x1949, 0x0955, 0x0e8d, 0x1782, 0x2207, 0x1f3a, 0x05c6, 0x2ae5, 0x0bb4, 0x0489, 0x2b4c, 0x1ebf, 0x2a45 };
    for (unsigned i = 0; i < sizeof all / sizeof *all; i++) if (all[i] == v) return true;
    return false;
}
// It offers file or photo transfer, or debugging, as every plugged-in Android device does. Keyboards, mice and discs from the same makers don't.
static bool offersFiles(io_service_t dev) {
    io_iterator_t it; bool yes = false;
    if (IORegistryEntryGetChildIterator(dev, kIOServicePlane, &it)) return false;
    for (io_service_t c; (c = IOIteratorNext(it)); IOObjectRelease(c)) {
        int a = number(c, CFSTR("bInterfaceClass")), b = number(c, CFSTR("bInterfaceSubClass")), p = number(c, CFSTR("bInterfaceProtocol"));
        char n[64]; words(c, CFSTR("USB Interface Name"), n, sizeof n); if (!n[0]) words(c, CFSTR("kUSBString"), n, sizeof n);
        if ((a == 6 && b == 1) || (a == 255 && b == 66 && p == 1) || (a == 255 && strstr(n, "MTP"))) yes = true;
    }
    IOObjectRelease(it); return yes;
}

int ms_usb_list(ms_usb_device *out, int most) {
    io_iterator_t it; int n = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it)) return 0;
    for (io_service_t s; (s = IOIteratorNext(it)); IOObjectRelease(s)) {
        if (n >= most) continue;
        ms_usb_device d; memset(&d, 0, sizeof d);
        d.vendor = number(s, CFSTR("idVendor")); d.product = number(s, CFSTR("idProduct"));
        d.accessory = d.vendor == 0x18d1 && (d.product == 0x2d00 || d.product == 0x2d01);
        d.android = d.accessory || (maker(d.vendor) && offersFiles(s));
        if (!d.android) continue;
        IORegistryEntryGetRegistryEntryID(s, &d.id);
        words(s, CFSTR("USB Serial Number"), d.serial, sizeof d.serial); if (!d.serial[0]) words(s, CFSTR("kUSBSerialNumberString"), d.serial, sizeof d.serial);
        words(s, CFSTR("USB Product Name"), d.name, sizeof d.name); if (!d.name[0]) words(s, CFSTR("kUSBProductString"), d.name, sizeof d.name);
        out[n++] = d;
    }
    IOObjectRelease(it); return n;
}

static void *plug(io_service_t s, CFUUIDRef type, CFUUIDRef want) {
    IOCFPlugInInterface **p = NULL; SInt32 score; void *out = NULL;
    if (IOCreatePlugInInterfaceForService(s, type, kIOCFPlugInInterfaceID, &p, &score) || !p) return NULL;
    (*p)->QueryInterface(p, CFUUIDGetUUIDBytes(want), (LPVOID *)&out);
    IODestroyPlugInInterface(p); return out;
}
static Dev device(uint64_t id) {
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id));
    if (!s) return NULL;
    Dev d = plug(s, kIOUSBDeviceUserClientTypeID, kIOUSBDeviceInterfaceID500);
    IOObjectRelease(s); return d;
}
static int ask(Dev d, UInt8 type, UInt8 what, UInt16 index, void *b, UInt16 n) {
    IOUSBDevRequestTO r = { type, what, 0, index, n, b, 0, 1000, 1000 };
    return (*d)->DeviceRequestTO(d, &r);
}

int ms_usb_ask(uint64_t id) {
    Dev d = device(id); if (!d) return -1;
    // Another app may hold the device for photos. These requests work all the same.
    int held = (*d)->USBDeviceOpen(d), r;
    UInt8 v[2] = { 0, 0 };
    r = ask(d, 0xC0, 51, 0, v, 2);
    if (!r && v[0] + v[1] * 256 < 1) r = -2;
    // Must match res/xml/cable.xml in the Android app, which is how Android knows what to open.
    const char *say[] = { "NhaJuly", "Magic Screen", "Extra screen for your Mac", "1", "", "0" };
    for (int i = 0; i < 6 && !r; i++) if (say[i][0]) r = ask(d, 0x40, 52, i, (void *)say[i], strlen(say[i]) + 1);
    if (!r) { r = ask(d, 0x40, 53, 0, NULL, 0); if (r) r = 0; }          // it may leave before it answers
    if (!held) (*d)->USBDeviceClose(d);
    (*d)->Release(d); return r;
}

void ms_usb_reset(uint64_t id) {
    Dev d = device(id); if (!d) return;
    if (!(*d)->USBDeviceOpen(d)) { (*d)->USBDeviceReEnumerate(d, 0); (*d)->USBDeviceClose(d); }
    (*d)->Release(d);
}

ms_usb_link *ms_usb_open(uint64_t id) {
    Dev d = device(id); if (!d) return NULL;
    IOUSBFindInterfaceRequest q = { 255, 255, 0, kIOUSBFindInterfaceDontCare }; io_iterator_t it = 0; Face f = NULL;
    if (!(*d)->CreateInterfaceIterator(d, &q, &it)) {
        io_service_t s = IOIteratorNext(it);
        if (s) { f = plug(s, kIOUSBInterfaceUserClientTypeID, kIOUSBInterfaceInterfaceID500); IOObjectRelease(s); }
        IOObjectRelease(it);
    }
    if (!f) { (*d)->Release(d); return NULL; }
    if ((*f)->USBInterfaceOpen(f)) { (*f)->Release(f); (*d)->Release(d); return NULL; }
    ms_usb_link *l = calloc(1, sizeof *l); l->dev = d; l->face = f;
    UInt8 n = 0; (*f)->GetNumEndpoints(f, &n);
    for (UInt8 i = 1; i <= n; i++) {
        UInt8 way, num, type, gap; UInt16 size;
        if ((*f)->GetPipeProperties(f, i, &way, &num, &type, &size, &gap) || type != kUSBBulk) continue;
        if (way == kUSBIn) l->in = i; else if (way == kUSBOut) l->out = i;
    }
    if (!l->in || !l->out) { ms_usb_close(l); return NULL; }
    return l;
}
int ms_usb_read(ms_usb_link *l, void *to, uint32_t most) { UInt32 n = most; IOReturn r = (*l->face)->ReadPipe(l->face, l->in, to, &n); return r ? -1 : (int)n; }
int ms_usb_write(ms_usb_link *l, const void *from, uint32_t n, uint32_t ms) {
    IOReturn r = (*l->face)->WritePipeTO(l->face, l->out, (void *)from, n, ms, ms);
    if (r == kIOUSBTransactionTimeout) (*l->face)->ClearPipeStallBothEnds(l->face, l->out);
    return r ? -1 : (int)n;
}
void ms_usb_abort(ms_usb_link *l) { (*l->face)->AbortPipe(l->face, l->in); (*l->face)->AbortPipe(l->face, l->out); }
void ms_usb_close(ms_usb_link *l) {
    (*l->face)->USBInterfaceClose(l->face); (*l->face)->Release(l->face); (*l->dev)->Release(l->dev); free(l);
}
