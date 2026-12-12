/* config.h for libserialport on macOS, written for GhostWave's copy of
 * flutter_libserialport (no autotools run). Only what macOS has. */
#define HAVE_CLOCK_GETTIME 1
#define HAVE_DLFCN_H 1
#define HAVE_FLOCK 1
#define HAVE_INTTYPES_H 1
#define HAVE_MEMORY_H 1
#define HAVE_REALPATH 1
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRINGS_H 1
#define HAVE_STRING_H 1
#define HAVE_SYS_FILE_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_UNISTD_H 1
#define HAVE_DECL_BOTHER 0
#define SP_API __attribute__((visibility("default")))
#define SP_PRIV __attribute__((visibility("hidden")))
#define SP_LIB_VERSION_AGE 1
#define SP_LIB_VERSION_CURRENT 1
#define SP_LIB_VERSION_REVISION 0
#define SP_LIB_VERSION_STRING "1:0:1"
#define SP_PACKAGE_VERSION_MAJOR 0
#define SP_PACKAGE_VERSION_MICRO 1
#define SP_PACKAGE_VERSION_MINOR 1
#define SP_PACKAGE_VERSION_STRING "0.1.1"
