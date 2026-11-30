#ifndef NEIRO_ARCHIVE_MEMORY_H
#define NEIRO_ARCHIVE_MEMORY_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
void *neiro_archive_malloc(size_t size);
void *neiro_archive_calloc(size_t count, size_t size);
void *neiro_archive_realloc(void *pointer, size_t size);
void neiro_archive_free(void *pointer);
char *neiro_archive_strdup(const char *string);
char *neiro_archive_strndup(const char *string, size_t maximum);
int neiro_archive_dictionary_allowed(size_t size);
int neiro_archive_should_stop(void);
#ifdef __cplusplus
}
#endif
#endif
