cmake_minimum_required(VERSION 3.20...3.31)
project(NeiroArchive LANGUAGES C CXX)
set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
option(NEIRO_ARCHIVE_BUILD_TESTS "Build the portable native fixture runner" OFF)
set(NEIRO_ARCHIVE_SOURCES_DIR "${CMAKE_BINARY_DIR}/sources" CACHE PATH "Verified upstream sources")
find_package(Python3 3.11 REQUIRED COMPONENTS Interpreter)
execute_process(COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/../../tools/prepare_archive_sources.py"
    --output "${NEIRO_ARCHIVE_SOURCES_DIR}" RESULT_VARIABLE prepare_result)
if(NOT prepare_result EQUAL 0)
    message(FATAL_ERROR "Could not prepare verified archive decoder sources")
endif()

set(XZ_NLS OFF CACHE BOOL "" FORCE)
set(XZ_THREADS no CACHE STRING "" FORCE)
set(XZ_DOC OFF CACHE BOOL "" FORCE)
set(XZ_TOOL_XZ OFF CACHE BOOL "" FORCE)
set(XZ_TOOL_XZDEC OFF CACHE BOOL "" FORCE)
set(XZ_TOOL_LZMADEC OFF CACHE BOOL "" FORCE)
set(XZ_TOOL_LZMAINFO OFF CACHE BOOL "" FORCE)
set(XZ_TOOL_SCRIPTS OFF CACHE BOOL "" FORCE)
set(XZ_MICROLZMA_ENCODER OFF CACHE BOOL "" FORCE)
set(XZ_MICROLZMA_DECODER OFF CACHE BOOL "" FORCE)
add_subdirectory("${NEIRO_ARCHIVE_SOURCES_DIR}/xz-5.8.2" xz EXCLUDE_FROM_ALL)

set(ZLIB_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
add_subdirectory("${NEIRO_ARCHIVE_SOURCES_DIR}/zlib-1.3.1" zlib EXCLUDE_FROM_ALL)
# The codec targets do not exist on disk during configuration. Discovery supplies
# their pinned headers; real target linking is added after libarchive's probes.
foreach(module FindZLIB.cmake FindLibLZMA.cmake)
    configure_file("${CMAKE_CURRENT_SOURCE_DIR}/cmake/${module}"
        "${NEIRO_ARCHIVE_SOURCES_DIR}/libarchive-3.8.9/build/cmake/${module}" COPYONLY)
endforeach()
set(WITHOUT_LZMA_API_STATIC TRUE CACHE BOOL "" FORCE)
set(HAVE_LZMA_STREAM_ENCODER_MT FALSE CACHE BOOL "" FORCE)
foreach(option TAR CPIO CAT UNZIP TEST COVERAGE INSTALL OPENSSL NETTLE MBEDTLS LIBB2 LZ4 LZO ZSTD BZip2 LIBXML2 EXPAT WIN32_XMLLITE PCREPOSIX PCRE2POSIX LIBGCC CNG XATTR ACL)
    set(ENABLE_${option} OFF CACHE BOOL "" FORCE)
endforeach()
set(ENABLE_ZLIB ON CACHE BOOL "" FORCE)
set(ENABLE_LZMA ON CACHE BOOL "" FORCE)
set(ENABLE_ICONV ON CACHE BOOL "" FORCE)
set(POSIX_REGEX_LIB LIBC CACHE STRING "" FORCE)
# Archive input must never launch external helpers. These APIs are unavailable
# on iOS even when an SDK's linker still exports their symbols.
foreach(capability HAVE_FORK HAVE_VFORK HAVE_POSIX_SPAWN HAVE_POSIX_SPAWNP)
    set(${capability} FALSE CACHE BOOL "" FORCE)
endforeach()
add_subdirectory("${NEIRO_ARCHIVE_SOURCES_DIR}/libarchive-3.8.9" libarchive EXCLUDE_FROM_ALL)
target_include_directories(archive_static PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(archive_static liblzma zlibstatic)

foreach(target archive_static liblzma zlibstatic)
    target_compile_options(${target} PRIVATE -include "${CMAKE_CURRENT_SOURCE_DIR}/NeiroArchiveAllocator.h")
endforeach()

set(unrar_names rar strlist strfn pathfn smallfn global file filefn filcreat archive arcread unicode
    system crypt crc rawread encname resource match timefn rdwrfn consio options errhnd rarvm
    secpassword rijndael getbits sha1 sha256 blake2s hash extinfo extract volume list find unpack
    headers threadpool rs16 cmddata ui largepage filestr scantree dll qopen)
set(unrar_sources)
foreach(name IN LISTS unrar_names)
    list(APPEND unrar_sources "${NEIRO_ARCHIVE_SOURCES_DIR}/unrar/${name}.cpp")
endforeach()
add_library(neiro_unrar STATIC ${unrar_sources})
target_compile_definitions(neiro_unrar PRIVATE RARDLL SILENT _FILE_OFFSET_BITS=64 _LARGEFILE_SOURCE)
if(CMAKE_CXX_COMPILER MATCHES "zig(\\.exe)?$")
    # Zig's cross compiler does not provide GCC's __cpu_model runtime. The
    # upstream portable code path is sufficient for host correctness tests.
    target_compile_definitions(neiro_unrar PRIVATE NEIRO_UNRAR_PORTABLE_CPU)
endif()
target_include_directories(neiro_unrar PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(neiro_unrar PRIVATE -Wno-logical-op-parentheses -Wno-switch -Wno-dangling-else)

add_library(neiroarchive STATIC NeiroArchive.cpp)
target_include_directories(neiroarchive PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}"
    PRIVATE "${NEIRO_ARCHIVE_SOURCES_DIR}/unrar")
target_compile_definitions(neiroarchive PRIVATE _UNIX)
target_link_libraries(neiroarchive PUBLIC archive_static liblzma zlibstatic neiro_unrar)
if(APPLE)
    target_link_libraries(neiroarchive PUBLIC iconv)
endif()
if(NEIRO_ARCHIVE_BUILD_TESTS)
    add_executable(neiro_archive_tests "${CMAKE_CURRENT_SOURCE_DIR}/../../tools/archive_native_tests.cpp")
    target_link_libraries(neiro_archive_tests PRIVATE neiroarchive)
endif()
