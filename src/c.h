/* C headers for @import("c"), translated by build.zig. The toolkit
 * uses the same module; wstk-client.h has the headers it needs. */
#include "wstk-client.h"
#include <sys/eventfd.h>
#include <sys/epoll.h>
#include <sys/timerfd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <errno.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <dbus/dbus.h>
#include <time.h>
#include <stdlib.h>
#include <crypt.h>
#include <sys/utsname.h>
#include <pulse/pulseaudio.h>
#include "wlr-output-management-unstable-v1-client-protocol.h"
