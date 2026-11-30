#!/usr/bin/env python3
"""Fetch verified upstream releases and apply the small, audited decoder hooks."""
import argparse
import hashlib
import json
import pathlib
import re
import tarfile
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
LOCK = ROOT / "ThirdParty/archive-sources.lock.json"


def replace_once(path, before, after):
    text = path.read_text(encoding="utf-8")
    if text.count(before) != 1:
        raise RuntimeError(f"Upstream hook no longer matches exactly once: {path.name}")
    path.write_text(text.replace(before, after), encoding="utf-8", newline="\n")


def preserve_unicode_paths(output):
    # The archive bridge exchanges UTF-8, independently of installed POSIX
    # locale files. Keep that contract inside this private libarchive build;
    # changing the worker's locale would add an unrelated runtime dependency.
    replace_once(output / "libarchive-3.8.9/libarchive/archive_string.c",
                 '#if HAVE_LOCALE_CHARSET && !defined(__APPLE__)\n'
                 '\t/* locale_charset() is broken on Mac OS */\n'
                 '\treturn locale_charset();\n'
                 '#elif HAVE_NL_LANGINFO\n'
                 '\treturn nl_langinfo(CODESET);\n'
                 '#elif defined(__BIONIC__)\n'
                 '\treturn "UTF-8";\n'
                 '#else\n'
                 '\treturn "";\n'
                 '#endif',
                 '\treturn "UTF-8";')
    # libarchive normally normalizes imported names for filesystem extraction.
    # Neiro writes numeric staging names and must retain the original spelling
    # so its one path registry can reject NFC/NFD aliases, including directories.
    replace_once(output / "libarchive-3.8.9/libarchive/archive_string.c",
                 "\tsc->flag = flag;\n\n\t/*\n\t * Set up converters.",
                 "\tif ((flag & SCONV_FROM_CHARSET) &&\n"
                 "\t    (flag & (SCONV_TO_UTF8 | SCONV_TO_UTF16)))\n"
                 "\t\tflag &= ~(SCONV_NORMALIZATION_C | SCONV_NORMALIZATION_D);\n\n"
                 "\tsc->flag = flag;\n\n\t/*\n\t * Set up converters.")
    # Keep invalid UTF-8 ZIP names as raw bytes when conversion to the host
    # locale fails. The Neiro bridge repairs those bytes after header parsing.
    replace_once(output / "libarchive-3.8.9/libarchive/archive_read_support_format_zip.c",
                 "\tif (archive_entry_copy_pathname_l(entry,\n"
                 "\t    h, filename_length, sconv) != 0) {\n"
                 "\t\tif (errno == ENOMEM) {\n"
                 "\t\t\tarchive_set_error(&a->archive, ENOMEM,\n"
                 "\t\t\t    \"Can't allocate memory for Pathname\");\n"
                 "\t\t\treturn (ARCHIVE_FATAL);\n"
                 "\t\t}\n"
                 "\t\tarchive_set_error(&a->archive,\n"
                 "\t\t    ARCHIVE_ERRNO_FILE_FORMAT,\n"
                 "\t\t    \"Pathname cannot be converted \"\n"
                 "\t\t    \"from %s to current locale\",\n"
                 "\t\t    archive_string_conversion_charset_name(sconv));\n"
                 "\t\tret = ARCHIVE_WARN;\n"
                 "\t}",
                 "\tif (archive_entry_copy_pathname_l(entry,\n"
                 "\t    h, filename_length, sconv) != 0) {\n"
                 "\t\tif (errno == ENOMEM) {\n"
                 "\t\t\tarchive_set_error(&a->archive, ENOMEM,\n"
                 "\t\t\t    \"Can't allocate memory for Pathname\");\n"
                 "\t\t\treturn (ARCHIVE_FATAL);\n"
                 "\t\t}\n"
                 "\t\tif (archive_entry_copy_pathname_l(entry,\n"
                 "\t\t    h, filename_length, NULL) != 0) {\n"
                 "\t\t\tarchive_set_error(&a->archive, ENOMEM,\n"
                 "\t\t\t    \"Can't retain raw Pathname bytes\");\n"
                 "\t\t\treturn (ARCHIVE_FATAL);\n"
                 "\t\t}\n"
                 "\t\tarchive_set_error(&a->archive,\n"
                 "\t\t    ARCHIVE_ERRNO_FILE_FORMAT,\n"
                 "\t\t    \"Pathname cannot be converted \"\n"
                 "\t\t    \"from %s to current locale\",\n"
                 "\t\t    archive_string_conversion_charset_name(sconv));\n"
                 "\t\tret = ARCHIVE_WARN;\n"
                 "\t}")


def patch_sources(output):
    # All data-dependent UnRAR container storage uses the per-job allocator.
    # Fixed-size decoder objects remain ordinary C++ allocations.
    unrar = output / "unrar"
    for path in sorted(unrar.iterdir()):
        if path.suffix not in (".cpp", ".hpp"):
            continue
        original = path.read_text(encoding="utf-8")
        text = original
        for name in ("vector", "wstring", "string", "to_wstring", "to_string"):
            text = text.replace("std::" + name, "neiro_unrar::" + name)
        if text != original:
            path.write_text(text, encoding="utf-8", newline="\n")
    replace_once(unrar / "rar.hpp", '#include "os.hpp"',
                 '#include "os.hpp"\n#include "NeiroUnrarAllocator.hpp"')
    replace_once(unrar / "largepage.hpp",
                 "T *Allocated=(T*)new_large(Size*sizeof(T));\n      if (Allocated==nullptr)\n        Allocated=Clear ? new T[Size]{} : new T[Size];",
                 "if (Size > SIZE_MAX / sizeof(T) || !neiro_archive_dictionary_allowed(Size * sizeof(T)))\n"
                 "        throw std::bad_alloc();\n"
                 "      T *Allocated=(T*)neiro_archive_calloc(Size, sizeof(T));\n"
                 "      if (Allocated==nullptr) throw std::bad_alloc();")
    replace_once(unrar / "largepage.hpp",
                 "if (!delete_large(Addr))\n        delete[] Addr;",
                 "neiro_archive_free(Addr);")
    for file_name in ("suballoc.cpp", "unpack50frag.cpp", "unpack50mt.cpp"):
        path = unrar / file_name
        text = path.read_text(encoding="utf-8")
        for name in ("malloc", "calloc", "realloc", "free"):
            text = re.sub(r"\b" + name + r"\(", "neiro_archive_" + name + "(", text)
        path.write_text(text, encoding="utf-8", newline="\n")
    replace_once(unrar / "suballoc.cpp", "uint t=SASize << 20;",
                 "uint t=SASize << 20;\n  if (!neiro_archive_dictionary_allowed(t)) throw std::bad_alloc();")
    replace_once(unrar / "system.cpp", "void Wait()\n{",
                 "void Wait()\n{\n  if (neiro_archive_should_stop()) ErrHandler.Exit(RARX_USERBREAK);")
    # A truncated filename must never become a different valid import path.
    replace_once(unrar / "dll.cpp", "FileHeader *hd=&Data->Arc.FileHead;",
                 "FileHeader *hd=&Data->Arc.FileHead;\n"
                 "    if (hd->FileName.size() >= 4096) return ERAR_SMALL_BUF;")
    # Check LZMA/LZMA2 dictionaries before allocating, including ZIP-LZMA.
    replace_once(output / "xz-5.8.2/src/liblzma/lz/lz_decoder.c",
                 "if (lz_options.dict_size < 4096)",
                 "if (!neiro_archive_dictionary_allowed(lz_options.dict_size))\n"
                 "\t\treturn LZMA_MEMLIMIT_ERROR;\n\n\tif (lz_options.dict_size < 4096)")
    for version in (7, 8):
        replace_once(output / f"libarchive-3.8.9/libarchive/archive_ppmd{version}.c",
                     f"static Bool Ppmd{version}_Alloc(CPpmd{version} *p, UInt32 size)\n{{",
                     f"static Bool Ppmd{version}_Alloc(CPpmd{version} *p, UInt32 size)\n{{\n"
                     "  if (!neiro_archive_dictionary_allowed(size)) return False;")
    preserve_unicode_paths(output)


def prepare(output):
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    fingerprint = hashlib.sha256(LOCK.read_bytes() + pathlib.Path(__file__).read_bytes()).hexdigest()
    marker = output / ".neiro-hooks"
    if marker.exists():
        if marker.read_text() != fingerprint:
            raise RuntimeError(f"Dependency hooks changed; choose a fresh build directory: {output}")
        return
    for item in json.loads(LOCK.read_text())["sources"]:
        archive = output / (item["name"] + ".tar.gz")
        if not archive.exists():
            print(f"Fetching {item['name']} {item['version']}", flush=True)
            temporary = archive.with_suffix(".download")
            with urllib.request.urlopen(item["url"], timeout=90) as source, temporary.open("wb") as target:
                while chunk := source.read(256 * 1024):
                    target.write(chunk)
            temporary.replace(archive)
        digest = hashlib.file_digest(archive.open("rb"), "sha256").hexdigest()
        if digest != item["sha256"]:
            raise RuntimeError(f"SHA-256 mismatch: {item['name']} ({digest})")
        # Reject links and paths outside this build directory, even for pinned source archives.
        with tarfile.open(archive) as source:
            for member in source.getmembers():
                target = (output / member.name).resolve()
                if not target.is_relative_to(output) or not (member.isfile() or member.isdir()):
                    raise RuntimeError(f"Unexpected source archive member: {member.name}")
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with source.extractfile(member) as data, target.open("wb") as dest:
                        while chunk := data.read(256 * 1024):
                            dest.write(chunk)
    patch_sources(output)
    marker.write_text(fingerprint)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=pathlib.Path, required=True)
    prepare(parser.parse_args().output)
