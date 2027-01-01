#ifndef AGENTSWITCH_RESOLV_H
#define AGENTSWITCH_RESOLV_H

#include <stddef.h>

/// Copies newline-separated literal IPv4/IPv6 system DNS resolver addresses from public `<resolv.h>` (`res_ninit` /
/// `res_getservers`) into `out_buf` (always NUL-terminated when `out_buf_len > 0`). Returns the number of addresses
/// written, or 0 if unavailable. Zero private APIs, zero network traffic.
int as_copy_system_dns_servers(char *out_buf, size_t out_buf_len);

#endif
