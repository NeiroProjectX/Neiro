#ifndef NEIRO_UNRAR_ALLOCATOR_HPP
#define NEIRO_UNRAR_ALLOCATOR_HPP
/*
UnRAR source code may be used in any software to handle RAR archives without
limitations free of charge, but cannot be used to develop RAR (WinRAR) compatible
archiver and to re-create RAR compression algorithm, which is proprietary.
Distribution of modified UnRAR source code in separate form or as a part of other
software is permitted, provided that full text of this paragraph, starting from
"UnRAR source code" words, is included in license, or in documentation if license
is not available, and in source code comments of resulting package.
*/
#include <limits>
#include <new>
#include <string>
#include <vector>
#include "NeiroArchiveMemory.h"
#ifdef NEIRO_UNRAR_PORTABLE_CPU
#undef USE_SSE
#endif

namespace neiro_unrar {
template<class T> struct Allocator {
    using value_type = T;
    Allocator() noexcept = default;
    template<class U> Allocator(const Allocator<U>&) noexcept {}
    T *allocate(size_t count) {
        if (count > std::numeric_limits<size_t>::max() / sizeof(T)) throw std::bad_alloc();
        void *result = neiro_archive_malloc(count * sizeof(T));
        if (!result) throw std::bad_alloc();
        return static_cast<T *>(result);
    }
    void deallocate(T *pointer, size_t) noexcept { neiro_archive_free(pointer); }
    template<class U> bool operator==(const Allocator<U>&) const noexcept { return true; }
    template<class U> bool operator!=(const Allocator<U>&) const noexcept { return false; }
};
template<class T> using vector = std::vector<T, Allocator<T>>;
using string = std::basic_string<char, std::char_traits<char>, Allocator<char>>;
using wstring = std::basic_string<wchar_t, std::char_traits<wchar_t>, Allocator<wchar_t>>;
template<class T> wstring to_wstring(T value) {
    const auto text = std::to_wstring(value);
    return wstring(text.begin(), text.end());
}
template<class T> string to_string(T value) {
    const auto text = std::to_string(value);
    return string(text.begin(), text.end());
}
}
#endif
