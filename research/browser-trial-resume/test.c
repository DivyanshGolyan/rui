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
    int id = strstr(req, "visitor-amber")  ? 1
             : strstr(req, "visitor-blue") ? 2
                                           : 0;
    char *proof[] = {"proof-901", "proof-902", "proof-903"};
    int done = strstr(req, proof[id]) != NULL;
    if (!strncmp(req, "POST", 4)) {
      char *body = strstr(req, "\r\n\r\n");
      if (!body) return 2;
      char file[80];
      sprintf(file, "/tmp/request-%d-%d", id, done);
      FILE *fp = fopen(file, "w");
      if (!fp) return 3;
      fputs(body + 4, fp);
      fclose(fp);
      printf("post %d done=%d size=%d\n", id, done, n);
      fflush(stdout);
    }
    if (!strncmp(req, "GET", 3))
      dprintf(
          c, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: "
             "close\r\n\r\n{\"data\":[{\"id\":\"model-a\"}]}");
    else {
      char *items[] = {
          "{\"type\":\"function_call\",\"id\":\"tool0\",\"status\":"
          "\"completed\",\"call_id\":\"call0\",\"name\":\"bash\",\"arguments\":"
          "\"{\\\"cmd\\\": \\\"head -n 6 README.md && head -n 5 docs/host.md "
          "&& echo proof-$((900+1))\\\", \\\"description\\\": \\\"Explore Rui "
          "source\\\"}\"}",
          "{\"type\":\"message\",\"id\":\"msg0\",\"role\":\"assistant\","
          "\"content\":[{\"type\":\"output_text\",\"text\":\"Rui runs your "
          "work in a Host and saves it in a Store. What would you like to "
          "explore?\",\"annotations\":[]}]}",
          "{\"type\":\"function_call\",\"id\":\"tool1\",\"status\":"
          "\"completed\",\"call_id\":\"call1\",\"name\":\"bash\",\"arguments\":"
          "\"{\\\"cmd\\\": \\\"echo amber >> README.md && tail -1 README.md && "
          "echo proof-$((900+2))\\\", \\\"description\\\": \\\"Edit "
          "README\\\"}\"}",
          "{\"type\":\"message\",\"id\":\"msg1\",\"role\":\"assistant\","
          "\"content\":[{\"type\":\"output_text\",\"text\":\"Saved amber in "
          "README.\",\"annotations\":[]}]}",
          "{\"type\":\"function_call\",\"id\":\"tool2\",\"status\":"
          "\"completed\",\"call_id\":\"call2\",\"name\":\"bash\",\"arguments\":"
          "\"{\\\"cmd\\\": \\\"echo blue >> README.md && tail -1 README.md && "
          "echo proof-$((900+3))\\\", \\\"description\\\": \\\"Edit "
          "README\\\"}\"}",
          "{\"type\":\"message\",\"id\":\"msg2\",\"role\":\"assistant\","
          "\"content\":[{\"type\":\"output_text\",\"text\":\"Saved blue in "
          "README.\",\"annotations\":[]}]}"};
      char *item = items[id * 2 + done];
      char ids[16];
      sprintf(ids, "%s%d", done ? "msg" : "tool", id);
      dprintf(c,
              "HTTP/1.1 200 OK\r\nContent-Type: "
              "text/event-stream\r\nConnection: close\r\n\r\ndata: "
              "{\"type\":\"response.output_item.added\",\"output_index\":0,"
              "\"item\":{\"type\":\"%s\",\"id\":\"%s\"}}\n\ndata: "
              "{\"type\":\"response.output_item.done\",\"output_index\":0,"
              "\"item\":%s}\n\ndata: "
              "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp%"
              "d\",\"status\":\"completed\",\"model\":\"model-a\",\"output\":[%"
              "s],\"usage\":{\"input_tokens\":7,\"output_tokens\":11,\"total_"
              "tokens\":18}}}\n\n",
              done ? "message" : "function_call", ids, item, id * 2 + done,
              item);
    }
    close(c);
  }
}
