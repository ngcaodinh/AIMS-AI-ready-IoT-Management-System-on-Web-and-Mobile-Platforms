/* Relay TCP cho đúng một producer fixture. Giữ TLS end-to-end, không log bytes. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

/* Param: fd, bytes, size — chuyển toàn bộ đoạn TLS qua socket của fixture. */
static int forward(int fd, const char *bytes, size_t size)
{
    while (size) {
        ssize_t count = write(fd, bytes, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        bytes += count;
        size -= (size_t)count;
    }
    return 1;
}

/* Chỉ loopback container và đúng PostgreSQL trong network fixture; mỗi process nhận một client. */
int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    struct sockaddr_in address = {
        .sin_family = AF_INET, .sin_port = htons(15432), .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address))
        || listen(listener, 1) || close(creat("/run/ingress/relay-ready", 0600))) return 2;
    struct pollfd incoming = {.fd = listener, .events = POLLIN};
    if (poll(&incoming, 1, 5000) != 1) return 2;
    int broker = accept(listener, NULL, NULL);
    close(listener);
    struct addrinfo settings = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM};
    struct addrinfo *addresses;
    if (broker < 0 || getaddrinfo("journal-pg", "5432", &settings, &addresses)) return 2;
    int postgres = socket(AF_INET, SOCK_STREAM, 0);
    int connected = postgres >= 0 && !connect(postgres, addresses->ai_addr, addresses->ai_addrlen);
    freeaddrinfo(addresses);
    if (!connected) return 2;
    struct pollfd pair[] = {{.fd = broker, .events = POLLIN}, {.fd = postgres, .events = POLLIN}};
    while (poll(pair, 2, 20000) > 0) {
        for (size_t i = 0; i < 2; ++i) {
            if (!pair[i].revents) continue;
            char bytes[8192];
            ssize_t count = read(pair[i].fd, bytes, sizeof(bytes));
            if (count <= 0) goto done;
            if (i == 1 && access("/run/ingress/relay-arm", F_OK) == 0) {
                /* Receipt chỉ cho biết đã giữ bytes TLS, không ghi nội dung. */
                if (close(creat("/run/ingress/relay-withheld", 0600))) goto done;
            } else if (!forward(pair[1-i].fd, bytes, (size_t)count)) {
                goto done;
            }
        }
    }
done:
    close(broker);
    close(postgres);
    return 0;
}
