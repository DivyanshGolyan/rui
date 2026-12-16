// Rui's guest connection uses loopback HTTP. Only the Responses body crosses
// the VM pipe. Each direction uses little-endian lengths; zero ends a stream.
#define _GNU_SOURCE
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/time.h>

static unsigned char body[1024 * 1024];
static unsigned char chunk[32768];

static int transfer(int fd, void *buf, size_t len, int writing) {
    unsigned char *p = buf;
    while (len) {
        ssize_t n = writing ? write(fd, p, len) : read(fd, p, len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        len -= n;
    }
    return 0;
}

static void serve(int client) {
    char header[16385] = {0};
    size_t used = 0;
    char *start;
    while (!(start = strstr(header, "\r\n\r\n"))) {
        ssize_t n = read(client, header + used, sizeof header - used - 1);
        if (n <= 0) return;
        used += n;
    }
    *start = 0;
    start += 4;
    if (!strncmp(header, "GET /v1/models ", 15)) {
        dprintf(client, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"
                        "{\"data\":[{\"id\":\"muse-ember-1.1\"}]}");
        return;
    }
    char *length = strcasestr(header, "\r\nContent-Length:");
    if (!length || strncmp(header, "POST /v1/responses ", 19) || strcasestr(header, "\r\nTransfer-Encoding:")) {
        dprintf(client, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n");
        return;
    }
    char *end;
    unsigned long n = strtoul(length + 17, &end, 10);
    size_t have = used - (size_t)(start - header);
    if ((*end && *end != '\r') || !n || n > sizeof body || have > n) {
        dprintf(client, "HTTP/1.1 413 Content Too Large\r\nConnection: close\r\n\r\n");
        return;
    }
    memcpy(body, start, have);
    if (transfer(client, body + have, n - have, 0)) return;
    uint32_t size = n;
    if (transfer(1, &size, sizeof size, 1) || transfer(1, body, size, 1)) exit(2);
    int disconnected = 0;
    for (;;) {
        if (transfer(0, &size, sizeof size, 0) || size > sizeof chunk) exit(3);
        if (!size) return;
        if (transfer(0, chunk, size, 0)) exit(4);
        if (!disconnected) disconnected = transfer(client, chunk, size, 1);
    }
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    int s = socket(AF_INET, SOCK_STREAM, 0), yes = 1;
    struct sockaddr_in addr = {.sin_family=AF_INET,.sin_port=htons(42069),.sin_addr.s_addr=htonl(INADDR_LOOPBACK)};
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    if (bind(s, (void *)&addr, sizeof addr) || listen(s, 8)) return 1;
    for (;;) {
        int client = accept(s, NULL, NULL);
        if (client < 0) { if (errno == EINTR) continue; return 1; }
        struct timeval timeout = {.tv_sec=20};
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
        serve(client);
        close(client);
    }
}
