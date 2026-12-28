#if defined _WIN32
#    include <winsock2.h>
#endif

#include <3rd/fmt/format.cc>
#include <bee/async/async.cpp>
#include <bee/net/endpoint.cpp>
#include <bee/net/event.cpp>
#include <bee/net/socket.cpp>
#include <bee/sys/file_handle.cpp>
#include <bee/thread/atomic_sync.cpp>
#include <bee/thread/setname.cpp>
#include <bee/thread/spinlock.cpp>
#include <bee/time.cpp>

#if defined(_WIN32)
#    include <bee/async/async_win.cpp>
#    include <bee/net/uds_win.cpp>
#    include <bee/sys/file_handle_win.cpp>
#    include <bee/sys/path_win.cpp>
#    include <bee/thread/simplethread_win.cpp>
#    include <bee/win/file_holders.cpp>
#    include <bee/win/unicode.cpp>
#    include <bee/win/wtf8.cpp>
#else
#    include <bee/subprocess/subprocess_posix.cpp>
#    include <bee/sys/file_handle_posix.cpp>
#    include <bee/sys/path_posix.cpp>
#    include <bee/thread/simplethread_posix.cpp>
#endif

#if defined(__APPLE__)
#    include <bee/async/async_osx.cpp>
#    include <bee/sys/file_handle_osx.cpp>
#    include <bee/sys/path_osx.cpp>
#elif defined(__linux__)
#    include <bee/async/async_epoll_linux.cpp>
#    include <bee/async/async_uring_linux.cpp>
#    include <bee/sys/file_handle_linux.cpp>
#    include <bee/sys/path_linux.cpp>
#elif defined(__NetBSD__) || defined(__FreeBSD__) || defined(__OpenBSD__)
#    include <bee/async/async_bsd.cpp>
#    include <bee/sys/file_handle_bsd.cpp>
#    include <bee/sys/path_bsd.cpp>
#endif
