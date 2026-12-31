// Which desktop headers this machine has, and how to ask the linker for their libraries.
#pragma once
// Optional desktop headers: headless Linux hosts without -dev packages compile fail-closed stubs
// (NULL / 0 / false with errno = ENOSYS) instead of failing the whole batch at C compile time.
#if defined(__has_include)
#  if __has_include(<wayland-client.h>) && __has_include(<xcb/xcb.h>) && \
      __has_include(<xkbcommon/xkbcommon.h>) && __has_include(<xkbcommon/xkbcommon-keysyms.h>)
#    define UI_LINUX_HAS_SHELL 1
#  endif
#  if defined(UI_LINUX_HAS_SHELL) && __has_include(<wayland-util.h>)
#    define UI_LINUX_HAS_WAYLAND_PROTO 1
#  endif
#  if defined(UI_LINUX_HAS_SHELL) && __has_include(<dbus/dbus.h>)
#    define UI_LINUX_HAS_ATSPI 1
#  endif
#endif
#ifndef UI_LINUX_HAS_SHELL
#  define UI_LINUX_HAS_SHELL 0
#endif
#ifndef UI_LINUX_HAS_WAYLAND_PROTO
#  define UI_LINUX_HAS_WAYLAND_PROTO 0
#endif
#ifndef UI_LINUX_HAS_ATSPI
#  define UI_LINUX_HAS_ATSPI 0
#endif

// On ELF (Clang or GCC), emit SHT_LLVM_DEPENDENT_LIBRARIES (0x6fff4c04) records only when the
// matching system headers were present above, so headless links never require desktop -dev libs.
// Numeric `%0x6fff4c04` is portable across x86_64, aarch64, and 32-bit ARM gas.
// Clang uses a pragma, since Blood can't reuse test results past inline assembly.
#if defined(__ELF__) && defined(__clang__)
#  define UI_LINUX_PRAGMA(text) _Pragma(#text)
#  define UI_LINUX_DEP_LIB(name) UI_LINUX_PRAGMA(comment(lib, name)) extern int ui_linux_deplib_unused(void)
#elif defined(__ELF__) && defined(__GNUC__)
#  define UI_LINUX_DEP_LIB(lib) \
     __asm__(".section .deplibs,\"MS\",%0x6fff4c04,1\n.asciz \"" lib "\"\n.previous")
#else
#  define UI_LINUX_DEP_LIB(lib) extern int ui_linux_deplib_unused(void)
#endif
