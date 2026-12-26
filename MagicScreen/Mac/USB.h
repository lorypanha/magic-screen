#include <stdint.h>
#include <stdbool.h>
// The few USB calls needed to reach an Android device over the cable. Nothing here needs a driver.
typedef struct { uint64_t id; int vendor, product; bool accessory, android; char serial[128], name[128]; } ms_usb_device;
typedef struct ms_usb_link ms_usb_link;
int ms_usb_list(ms_usb_device *out, int most);
/// Asks the device to see this Mac as an accessory. It unplugs and returns in that role. 0 when it agreed.
int ms_usb_ask(uint64_t id);
/// Puts a device back to normal, so that file transfer works again.
void ms_usb_reset(uint64_t id);
ms_usb_link *ms_usb_open(uint64_t id);
/// One transfer. The number of bytes, or below zero when the cable is gone.
int ms_usb_read(ms_usb_link *l, void *to, uint32_t most);
int ms_usb_write(ms_usb_link *l, const void *from, uint32_t n, uint32_t ms);
/// Wakes a waiting read. Call before ms_usb_close, which must wait until nothing uses the link.
void ms_usb_abort(ms_usb_link *l);
void ms_usb_close(ms_usb_link *l);
