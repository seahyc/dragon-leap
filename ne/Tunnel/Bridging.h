#include <stdint.h>

// In libwg-go.a (ne/Go/via.go): what the next tunnel goes through. Empty settings mean nothing.
int32_t wgSetVia(const char *settings, const char *addresses, int32_t mtu);
