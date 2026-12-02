#include <sys/ioctl.h>

/* Unread TCP bytes in the local kernel, sampled only for verbose reporting. */
int sca_socket_queued_bytes(int fd) {
    int bytes;
    return ioctl(fd, FIONREAD, &bytes) == 0 ? bytes : -1;
}
