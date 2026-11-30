#ifndef NEIRO_ARCHIVE_ALLOCATOR_H
#define NEIRO_ARCHIVE_ALLOCATOR_H
// Forced into the C decoder targets only, after libc declarations.
#include <stdlib.h>
#include <string.h>
#include "NeiroArchiveMemory.h"
#define malloc neiro_archive_malloc
#define calloc neiro_archive_calloc
#define realloc neiro_archive_realloc
#define free neiro_archive_free
#define strdup neiro_archive_strdup
#define strndup neiro_archive_strndup
#endif
