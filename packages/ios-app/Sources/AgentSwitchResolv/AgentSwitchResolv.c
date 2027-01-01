#include "AgentSwitchResolv.h"

#include <arpa/inet.h>
#include <resolv.h>
#include <string.h>

int as_copy_system_dns_servers(char *out_buf, size_t out_buf_len) {
    if (out_buf == NULL || out_buf_len == 0) {
        return 0;
    }
    out_buf[0] = '\0';

    struct __res_state st;
    memset(&st, 0, sizeof(st));
    if (res_ninit(&st) != 0) {
        return 0;
    }

    union res_sockaddr_union servers[16];
    memset(servers, 0, sizeof(servers));
    int count = res_getservers(&st, servers, 16);
    res_ndestroy(&st);
    if (count <= 0) {
        return 0;
    }
    if (count > 16) {
        count = 16;
    }

    size_t offset = 0;
    int written = 0;
    for (int i = 0; i < count; i++) {
        char addr_buf[INET6_ADDRSTRLEN];
        memset(addr_buf, 0, sizeof(addr_buf));
        const char *rendered = NULL;
        if (servers[i].sin.sin_family == AF_INET) {
            rendered = inet_ntop(AF_INET, &servers[i].sin.sin_addr, addr_buf, (socklen_t)sizeof(addr_buf));
        } else if (servers[i].sin6.sin6_family == AF_INET6) {
            rendered = inet_ntop(AF_INET6, &servers[i].sin6.sin6_addr, addr_buf, (socklen_t)sizeof(addr_buf));
        }
        if (rendered == NULL || rendered[0] == '\0') {
            continue;
        }
        size_t len = strlen(rendered);
        size_t need = len + (written > 0 ? 1 : 0) + 1;
        if (offset + need > out_buf_len) {
            break;
        }
        if (written > 0) {
            out_buf[offset++] = '\n';
        }
        memcpy(out_buf + offset, rendered, len);
        offset += len;
        out_buf[offset] = '\0';
        written++;
    }
    return written;
}
