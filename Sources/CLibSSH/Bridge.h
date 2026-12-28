#include <libssh/server.h>
#include <libssh/libssh.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

#include <openssl/pem.h>

// libssh's PEM export converts traditional RSA/EC keys to PKCS#8.
static inline BIO *muty_rewrap_pem(const char *text, const char *current, const char *next, int traditional) {
    BIO *input = BIO_new_mem_buf(text, -1);
    if (!input) return NULL;
    EVP_PKEY *key = PEM_read_bio_PrivateKey(input, NULL, NULL, (void *)current);
    BIO_free(input);
    if (!key) return NULL;

    BIO *output = BIO_new(BIO_s_mem());
    const EVP_CIPHER *cipher = next ? EVP_aes_256_cbc() : NULL;
    int length = next ? (int)strlen(next) : 0;
    int ok = output && (!next || cipher) &&
        (traditional ? PEM_write_bio_PrivateKey_traditional : PEM_write_bio_PrivateKey)
            (output, key, cipher, (const unsigned char *)next, length, NULL, NULL);
    EVP_PKEY_free(key);
    if (!ok) {
        BIO_free(output);
        return NULL;
    }
    return output;
}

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
#include <libproc.h>
#include <stdio.h>

// Best effort only. Inaccessible processes and truncated lists leave the owner unknown.
static inline pid_t muty_listener_owner(const struct sockaddr *address, int port) {
    pid_t pids[4096];
    struct proc_fdinfo fds[2048];
    int bytes = proc_listpids(PROC_UID_ONLY, getuid(), pids, sizeof(pids));
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        int n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, sizeof(fds));
        for (int j = 0; j < n / (int)sizeof(*fds); j++) {
            if (fds[j].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
            struct socket_fdinfo info;
            if (proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDSOCKETINFO, &info, sizeof(info)) != sizeof(info)) continue;
            const struct socket_info *s = &info.psi;
            const struct tcp_sockinfo *tcp = &s->soi_proto.pri_tcp;
            if (s->soi_kind != SOCKINFO_TCP || s->soi_family != address->sa_family ||
                tcp->tcpsi_state != TSI_S_LISTEN || ntohs(tcp->tcpsi_ini.insi_lport) != port) continue;
            if (address->sa_family == AF_INET) {
                in_addr_t a = ((const struct sockaddr_in *)address)->sin_addr.s_addr;
                in_addr_t b = tcp->tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr;
                if (!a || !b || a == b) return pid;
            } else if (address->sa_family == AF_INET6) {
                const struct in6_addr *a = &((const struct sockaddr_in6 *)address)->sin6_addr;
                const struct in6_addr *b = &tcp->tcpsi_ini.insi_laddr.ina_6;
                if (IN6_IS_ADDR_UNSPECIFIED(a) || IN6_IS_ADDR_UNSPECIFIED(b) || IN6_ARE_ADDR_EQUAL(a, b)) return pid;
            }
        }
    }
    return 0;
}

static inline int muty_endpoint_checked(const char *host, int port, int listener, pid_t *owner) {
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
        if (getaddrinfo(host, service, &hints, &list)) { errno = EADDRNOTAVAIL; return -1; }
    }
    int fd = -1, failure = 0;
    const struct sockaddr *busy = NULL;
    for (struct addrinfo *a = list; a; a = a->ai_next) {
        fd = muty_nonblocking(socket(a->ai_family, SOCK_STREAM, 0));
        if (fd < 0) continue;
        if (listener) {
            int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
            if (a->ai_family == AF_INET6)
                setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
            if (!bind(fd, a->ai_addr, a->ai_addrlen) && !listen(fd, 32)) break;
            failure = errno;
            if (failure == EADDRINUSE) busy = a->ai_addr;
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
    if (fd < 0 && busy && owner) *owner = muty_listener_owner(busy, port);
    if (list != &local) freeaddrinfo(list);
    if (fd < 0 && failure) errno = busy ? EADDRINUSE : failure;
    return fd;
}

static inline int muty_endpoint(const char *host, int port, int listener) {
    return muty_endpoint_checked(host, port, listener, NULL);
}
