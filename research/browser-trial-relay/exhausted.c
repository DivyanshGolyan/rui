#define _GNU_SOURCE
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static char req[1048576];
int main() {
  signal(SIGPIPE, SIG_IGN);
  int s = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in a = {.sin_family = AF_INET,
                          .sin_port = htons(42069),
                          .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  int yes = 1;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
  if (bind(s, (void *)&a, sizeof a) || listen(s, 10))
    return 1;
  for (;;) {
    int c = accept(s, 0, 0);
    if (c < 0)
      continue;
    int n = 0, l;
    req[0] = 0;
    while (n < sizeof(req) - 1 &&
           (l = read(c, req + n, sizeof(req) - 1 - n)) > 0) {
      n += l;
      req[n] = 0;
      char *p = strstr(req, "\r\n\r\n"),
           *q = strcasestr(req, "content-length:");
      if (p && (!q || n >= p + 4 - req + atoi(q + 15)))
        break;
    }
    if (!strncmp(req, "POST", 4)) {
      puts("quota");
      fflush(stdout);
      dprintf(c, "HTTP/1.1 429 Too Many Requests\r\nContent-Type: "
                 "application/json\r\nConnection: "
                 "close\r\n\r\n{\"error\":{\"code\":\"insufficient_quota\","
                 "\"message\":\"Trial exhausted\"}}");
    } else if (!strncmp(req, "GET", 3)) {
      dprintf(
          c, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: "
             "close\r\n\r\n{\"data\":[{\"id\":\"model-a\"}]}");
    } else {
      dprintf(c, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    }
    close(c);
  }
}
