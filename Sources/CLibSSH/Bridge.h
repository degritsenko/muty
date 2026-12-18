#include <libssh/server.h>
#include <libssh/libssh.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

static inline int muty_tcp_info(ssh_session session, struct tcp_connection_info *info) {
    socklen_t length = sizeof(*info);
    return getsockopt(ssh_get_fd(session), IPPROTO_TCP, TCP_CONNECTION_INFO, info, &length);
}

static inline void muty_tcp_keepalive(ssh_session session) {
    int fd = ssh_get_fd(session), enabled = 1, interval = 30, count = 3;
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &enabled, sizeof(enabled));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &interval, sizeof(interval));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, sizeof(interval));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &count, sizeof(count));
}

#include <libssh/callbacks.h>
#include <sys/un.h>
#include <netdb.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

// libssh's ssh_send_keepalive discards SSH_AGAIN. Remote forwards use
// the same global request slot, so we must finish the probe before reusing it.
#if LIBSSH_VERSION_INT != SSH_VERSION_INT(0, 12, 2)
#error "Review ssh_global_request ABI and nonblocking keepalive semantics before upgrading libssh"
#endif
extern int ssh_global_request(ssh_session, const char *, ssh_buffer, int);
static inline int muty_probe(ssh_session session) {
    return ssh_global_request(session, "keepalive@openssh.com", NULL, 1);
}

static inline int muty_nonblocking(int fd) {
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETNOSIGPIPE, 1) ||
        fcntl(fd, F_SETFL, O_NONBLOCK)) {
        close(fd);
        return -1;
    }
    return fd;
}

// DNS and outbound connect run on a worker, never on the SSH owner.
static inline int muty_endpoint(const char *host, int port, int listener) {
    struct addrinfo hints = {0}, *list = NULL, local = {0};
    struct sockaddr_un path = {0};
    char service[16];
    hints.ai_socktype = SOCK_STREAM;
    if (!port && !listener) {
        path.sun_family = AF_UNIX;
        path.sun_len = sizeof(path);
        if (strlcpy(path.sun_path, host, sizeof(path.sun_path)) >= sizeof(path.sun_path)) return -1;
        local.ai_addr = (struct sockaddr *)&path;
        local.ai_addrlen = sizeof(path);
        local.ai_family = AF_UNIX;
        list = &local;
    } else {
        snprintf(service, sizeof(service), "%d", port);
        if (getaddrinfo(host, service, &hints, &list)) return -1;
    }
    int fd = -1;
    for (struct addrinfo *a = list; a; a = a->ai_next) {
        fd = muty_nonblocking(socket(a->ai_family, SOCK_STREAM, 0));
        if (fd < 0) continue;
        if (listener) {
            int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
            if (a->ai_family == AF_INET6)
                setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
            if (!bind(fd, a->ai_addr, a->ai_addrlen) && !listen(fd, 32)) break;
        } else {
            if (!connect(fd, a->ai_addr, a->ai_addrlen)) break;
            if (errno == EINPROGRESS) {
                struct pollfd p = {fd, POLLOUT, 0};
                int error = 0;
                socklen_t len = sizeof(error);
                if (poll(&p, 1, 5000) > 0 && !getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) && !error) break;
            }
        }
        close(fd);
        fd = -1;
    }
    if (list != &local) freeaddrinfo(list);
    return fd;
}
