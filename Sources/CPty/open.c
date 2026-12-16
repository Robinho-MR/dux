#include "CPty.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif

int duckdb_pty_open(unsigned short columns, unsigned short rows, unsigned short pixel_width, unsigned short pixel_height,
                    int *primary, int *replica) {
    struct winsize size = { .ws_row = rows, .ws_col = columns, .ws_xpixel = pixel_width, .ws_ypixel = pixel_height };
    if (openpty(primary, replica, NULL, NULL, &size) != 0) return errno;
    fcntl(*primary, F_SETFD, FD_CLOEXEC);
    fcntl(*replica, F_SETFD, FD_CLOEXEC);
    return 0;
}
