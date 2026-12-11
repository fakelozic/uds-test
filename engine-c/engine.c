// C engine: blocking POSIX sockets and one pthread per connection (the same
// model as the Zig and Rust std engines).
//
// Each message is a 4-byte little-endian length followed by that many bytes.
// The reply is framed the same way and holds
// "PROCESSED: [<UPPERCASED>] <16-hex work hash>".

#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define DEFAULT_SOCKET_PATH "/tmp/c_engine.sock"
// Largest request the engine accepts. Bigger frames close the connection.
#define MAX_PAYLOAD (64 * 1024)

static const char reply_prefix[] = "PROCESSED: [";
#define PREFIX_LEN (sizeof reply_prefix - 1)
// "] " and 16 hex digits of the work hash.
#define SUFFIX_LEN (2 + 16)

// How many times the hash runs over the payload: the "CPU work" knob.
#define WORK_ROUNDS 4

// 64-bit FNV-1a over the payload, WORK_ROUNDS times in a row (the hash keeps
// running from one round to the next, so no round can be skipped).
static uint64_t work_hash(const unsigned char *p, size_t n) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (int r = 0; r < WORK_ROUNDS; r++) {
        for (size_t i = 0; i < n; i++) {
            h ^= p[i];
            h *= 0x100000001b3ULL;
        }
    }
    return h;
}

static void hex16(uint64_t h, unsigned char out[16]) {
    static const char digits[] = "0123456789abcdef";
    for (int i = 15; i >= 0; i--) {
        out[i] = (unsigned char)digits[h & 0xf];
        h >>= 4;
    }
}

struct conn {
    int fd;
    size_t start, end;  // unread bytes are in[start..end)
    unsigned char in[4 + MAX_PAYLOAD];
    unsigned char out[4 + PREFIX_LEN + MAX_PAYLOAD + SUFFIX_LEN];
};

enum fill_result { FILL_OK, FILL_EOF, FILL_ERROR };

// Makes sure at least n unread bytes are buffered, reading from the socket as needed.
static enum fill_result fill(struct conn *c, size_t n) {
    while (c->end - c->start < n) {
        if (c->start + n > sizeof c->in) {  // not enough room left: move the rest to the front
            memmove(c->in, c->in + c->start, c->end - c->start);
            c->end -= c->start;
            c->start = 0;
        }
        ssize_t r = read(c->fd, c->in + c->end, sizeof c->in - c->end);
        if (r > 0) {
            c->end += (size_t)r;
        } else if (r == 0) {
            return FILL_EOF;
        } else if (errno != EINTR) {
            return FILL_ERROR;
        }
    }
    return FILL_OK;
}

static int send_all(int fd, const unsigned char *p, size_t n) {
    while (n > 0) {
        ssize_t w = send(fd, p, n, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static uint32_t load_le32(const unsigned char *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void store_le32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)v;
    p[1] = (unsigned char)(v >> 8);
    p[2] = (unsigned char)(v >> 16);
    p[3] = (unsigned char)(v >> 24);
}

static void *serve_connection(void *arg) {
    struct conn *c = arg;

    for (;;) {
        enum fill_result fr = fill(c, 4);
        if (fr == FILL_EOF && c->end == c->start) break;  // hung up between messages: normal end
        if (fr != FILL_OK) {
            fprintf(stderr, "connection closed: %s\n", fr == FILL_EOF ? "unexpected EOF" : strerror(errno));
            break;
        }
        uint32_t len = load_le32(c->in + c->start);
        if (len > MAX_PAYLOAD) {
            fprintf(stderr, "connection closed: payload of %u bytes is over the %d-byte limit\n", len, MAX_PAYLOAD);
            break;
        }
        if ((fr = fill(c, 4 + (size_t)len)) != FILL_OK) {
            fprintf(stderr, "connection closed: %s\n", fr == FILL_EOF ? "unexpected EOF" : strerror(errno));
            break;
        }
        const unsigned char *payload = c->in + c->start + 4;

        size_t reply_len = PREFIX_LEN + len + SUFFIX_LEN;
        store_le32(c->out, (uint32_t)reply_len);
        memcpy(c->out + 4, reply_prefix, PREFIX_LEN);
        unsigned char *dst = c->out + 4 + PREFIX_LEN;
        for (uint32_t i = 0; i < len; i++) {
            unsigned char ch = payload[i];
            dst[i] = (ch >= 'a' && ch <= 'z') ? (unsigned char)(ch - 32) : ch;
        }
        dst[len] = ']';
        dst[len + 1] = ' ';
        hex16(work_hash(payload, len), dst + len + 2);
        c->start += 4 + (size_t)len;

        if (send_all(c->fd, c->out, 4 + reply_len) < 0) {
            fprintf(stderr, "connection closed: %s\n", strerror(errno));
            break;
        }
    }

    close(c->fd);
    free(c);
    return NULL;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : DEFAULT_SOCKET_PATH;

    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    if (strlen(path) >= sizeof addr.sun_path) {
        fprintf(stderr, "socket path is too long: %s\n", path);
        return 1;
    }
    strcpy(addr.sun_path, path);

    // Remove a socket file left over from an earlier run.
    if (unlink(path) < 0 && errno != ENOENT) {
        perror("unlink");
        return 1;
    }

    int listener = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (listener < 0 || bind(listener, (struct sockaddr *)&addr, sizeof addr) < 0 ||
        listen(listener, SOMAXCONN) < 0) {
        perror("listen");
        return 1;
    }
    printf("C engine listening on UDS: %s\n", path);
    fflush(stdout);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);

    for (;;) {
        int fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
        if (fd < 0) {
            if (errno != EINTR) perror("accept");
            continue;
        }
        struct conn *c = malloc(sizeof *c);
        if (c == NULL) {
            close(fd);
            continue;
        }
        c->fd = fd;
        c->start = c->end = 0;
        pthread_t thread;
        int err = pthread_create(&thread, &attr, serve_connection, c);
        if (err != 0) {
            fprintf(stderr, "spawn failed: %s\n", strerror(err));
            close(fd);
            free(c);
        }
    }
}
