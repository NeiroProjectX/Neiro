# The enclosing project builds the pinned zlibstatic target. Do not try to link
# an unbuilt target in libarchive's unrelated libc feature probes.
if(NOT TARGET zlibstatic)
    message(FATAL_ERROR "Neiro's pinned zlib target is missing")
endif()
set(ZLIB_FOUND TRUE)
set(ZLIB_VERSION_STRING 1.3.1)
set(ZLIB_INCLUDE_DIR "${NEIRO_ARCHIVE_SOURCES_DIR}/zlib-1.3.1;${CMAKE_BINARY_DIR}/zlib")
set(ZLIB_INCLUDE_DIRS "${ZLIB_INCLUDE_DIR}")
set(ZLIB_LIBRARIES "")
