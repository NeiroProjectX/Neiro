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


def enable_7zip_aes_decryption(output):
    # Add 7zAES (AES-256-CBC + SHA-256 key derivation) support for both encrypted
    # file payloads and encrypted headers (kEncodedHeader) in libarchive's 7-Zip reader.
    sevenzip = output / "libarchive-3.8.9/libarchive/archive_read_support_format_7zip.c"

    replace_once(
        sevenzip,
        '#include "archive_endian.h"',
        '#include "archive_endian.h"\n#include "Neiro7zAes.h"',
    )

    replace_once(
        sevenzip,
        '\t/* Custom value that is non-zero if this archive contains encrypted entries. */\n'
        '\tint\t\t\t has_encrypted_entries;\n'
        '};',
        '\t/* Custom value that is non-zero if this archive contains encrypted entries. */\n'
        '\tint\t\t\t has_encrypted_entries;\n'
        '\n'
        '\t/* 7zAES (AES-256-CBC + SHA-256) decryption state. */\n'
        '\tint\t\t\t aes_valid;\n'
        '\tNeiro7zAesContext\t aes_ctx;\n'
        '\tint64_t\t\t\t aes_plain_remaining;\n'
        '\tunsigned char\t\t*aes_plain_buf;\n'
        '\tsize_t\t\t\t aes_plain_buf_size;\n'
        '\tsize_t\t\t\t aes_plain_pos;\n'
        '\tsize_t\t\t\t aes_plain_len;\n'
        '\tunsigned char\t\t aes_tail[16];\n'
        '\tsize_t\t\t\t aes_tail_len;\n'
        '\tchar\t\t\t*aes_passphrase;\n'
        '\tint\t\t\t aes_key_cache_valid;\n'
        '\tuint8_t\t\t\t aes_key_cache_cycles;\n'
        '\tuint8_t\t\t\t aes_key_cache_salt_size;\n'
        '\tuint8_t\t\t\t aes_key_cache_salt[16];\n'
        '\tuint8_t\t\t\t aes_key_cache_key[32];\n'
        '};',
    )

    replace_once(
        sevenzip,
        '\tfree(zip->tmp_stream_buff);\n'
        '\tfree(zip);',
        '\tfree(zip->tmp_stream_buff);\n'
        '\tneiro_7z_aes_free(&zip->aes_ctx);\n'
        '\tif (zip->aes_plain_buf) {\n'
        '\t\tneiro_7z_secure_zero(zip->aes_plain_buf, zip->aes_plain_buf_size);\n'
        '\t\tfree(zip->aes_plain_buf);\n'
        '\t}\n'
        '\tif (zip->aes_passphrase) {\n'
        '\t\tneiro_7z_secure_zero(zip->aes_passphrase, strlen(zip->aes_passphrase));\n'
        '\t\tfree(zip->aes_passphrase);\n'
        '\t}\n'
        '\tneiro_7z_secure_zero(zip->aes_key_cache_key, sizeof(zip->aes_key_cache_key));\n'
        '\tneiro_7z_secure_zero(zip->aes_key_cache_salt, sizeof(zip->aes_key_cache_salt));\n'
        '\tneiro_7z_secure_zero(zip->aes_tail, sizeof(zip->aes_tail));\n'
        '\tfree(zip);',
    )

    replace_once(
        sevenzip,
        '\t\t\telse\n'
        '\t\t\t\tarchive_set_error(&a->archive, -1,\n'
        '\t\t\t\t    "Damaged 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\n'
        '\t\t/*\n'
        '\t\t *  Must be kEnd.\n'
        '\t\t */\n'
        '\t\tif ((p = header_bytes(a, 1)) == NULL ||*p != kEnd) {\n'
        '\t\t\tarchive_set_error(&a->archive, -1,\n'
        '\t\t\t    "Malformed 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\n'
        '\t\t/* Check the Header CRC.*/\n'
        '\t\tif (check_header_crc && zip->header_crc32 != next_header_crc) {\n'
        '#ifndef DONT_FAIL_ON_CRC_ERROR\n'
        '\t\t\tarchive_set_error(&a->archive, -1,\n'
        '\t\t\t    "Malformed 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '#endif\n'
        '\t\t}',
        '\t\t\telse if (zip->aes_valid)\n'
        '\t\t\t\tarchive_set_error(&a->archive, ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t    "Incorrect passphrase for encrypted 7-Zip header");\n'
        '\t\t\telse\n'
        '\t\t\t\tarchive_set_error(&a->archive, -1,\n'
        '\t\t\t\t    "Damaged 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\n'
        '\t\t/*\n'
        '\t\t *  Must be kEnd.\n'
        '\t\t */\n'
        '\t\tif ((p = header_bytes(a, 1)) == NULL ||*p != kEnd) {\n'
        '\t\t\tarchive_set_error(&a->archive, -1,\n'
        '\t\t\t    zip->aes_valid ? "Incorrect passphrase for encrypted 7-Zip header"\n'
        '\t\t\t                   : "Malformed 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\n'
        '\t\t/* Check the Header CRC.*/\n'
        '\t\tif (check_header_crc && zip->header_crc32 != next_header_crc) {\n'
        '#ifndef DONT_FAIL_ON_CRC_ERROR\n'
        '\t\t\tarchive_set_error(&a->archive, -1,\n'
        '\t\t\t    zip->aes_valid ? "Incorrect passphrase for encrypted 7-Zip header"\n'
        '\t\t\t                   : "Malformed 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '#endif\n'
        '\t\t}',
    )

    replace_once(
        sevenzip,
        '\tzip->uncompressed_buffer_bytes_remaining = 0;\n'
        '\tzip->pack_stream_bytes_unconsumed = 0;\n'
        '\tzip->header_is_being_read = 0;',
        '\tzip->uncompressed_buffer_bytes_remaining = 0;\n'
        '\tzip->pack_stream_bytes_unconsumed = 0;\n'
        '\tzip->header_is_being_read = 0;\n'
        '\tif (zip->aes_valid) {\n'
        '\t\tneiro_7z_aes_free(&zip->aes_ctx);\n'
        '\t\tzip->aes_valid = 0;\n'
        '\t\tzip->aes_plain_remaining = 0;\n'
        '\t\tzip->aes_plain_pos = 0;\n'
        '\t\tzip->aes_plain_len = 0;\n'
        '\t\tzip->aes_tail_len = 0;\n'
        '\t}',
    )

    replace_once(
        sevenzip,
        '\tif (zip->codec == _7Z_COPY && zip->codec2 == -1) {\n'
        '\t\t/* Copy mode. */',
        '\tif (zip->codec == _7Z_COPY && zip->codec2 == -1 && !zip->aes_valid) {\n'
        '\t\t/* Copy mode. */',
    )

    replace_once(
        sevenzip,
        '\tif (zip->codec == _7Z_COPY && zip->codec2 == -1) {\n'
        '\t\tif (minimum == 0)',
        '\tif (zip->codec == _7Z_COPY && zip->codec2 == -1 && !zip->aes_valid) {\n'
        '\t\tif (minimum == 0)',
    )

    replace_once(
        sevenzip,
        '\t\t/*\n'
        '\t\t * Note: \'1\' here is a performance optimization.\n'
        '\t\t * Recall that the decompression layer returns a count of\n'
        '\t\t * available bytes; asking for more than that forces the\n'
        '\t\t * decompressor to combine reads by copying data.\n'
        '\t\t */\n'
        '\t\tbuff_in = __archive_read_ahead(a, 1, &bytes_avail);\n'
        '\t\tif (bytes_avail <= 0) {\n'
        '\t\t\tarchive_set_error(&a->archive,\n'
        '\t\t\t    ARCHIVE_ERRNO_FILE_FORMAT,\n'
        '\t\t\t    "Truncated 7-Zip file body");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\n'
        '\t\tbuff_out = zip->uncompressed_buffer\n'
        '\t\t\t+ zip->uncompressed_buffer_bytes_remaining;\n'
        '\t\tbytes_out = zip->uncompressed_buffer_size\n'
        '\t\t\t- zip->uncompressed_buffer_bytes_remaining;\n'
        '\t\tbytes_in = bytes_avail;\n'
        '\t\tif (bytes_in > (uint64_t)zip->pack_stream_inbytes_remaining)\n'
        '\t\t\tbytes_in = (size_t)zip->pack_stream_inbytes_remaining;\n'
        '\t\t/* Drive decompression. */\n'
        '\t\tr = decompress(a, zip, buff_out, &bytes_out,\n'
        '\t\t\tbuff_in, &bytes_in);\n'
        '\t\tswitch (r) {\n'
        '\t\tcase ARCHIVE_OK:\n'
        '\t\t\tend_of_data = 0;\n'
        '\t\t\tbreak;\n'
        '\t\tcase ARCHIVE_EOF:\n'
        '\t\t\tend_of_data = 1;\n'
        '\t\t\tbreak;\n'
        '\t\tdefault:\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tzip->pack_stream_inbytes_remaining -= bytes_in;\n'
        '\t\tif (bytes_out > (uint64_t)zip->folder_outbytes_remaining)\n'
        '\t\t\tbytes_out = (size_t)zip->folder_outbytes_remaining;\n'
        '\t\tzip->folder_outbytes_remaining -= bytes_out;\n'
        '\t\tzip->uncompressed_buffer_bytes_remaining += bytes_out;\n'
        '\t\tzip->pack_stream_bytes_unconsumed = bytes_in;\n'
        '\n'
        '\t\t/*\n'
        '\t\t * Continue decompression until uncompressed_buffer is full.\n'
        '\t\t */\n'
        '\t\tif (zip->uncompressed_buffer_bytes_remaining ==\n'
        '\t\t    zip->uncompressed_buffer_size)\n'
        '\t\t\tbreak;\n'
        '\t\tif (zip->codec2 == _7Z_X86 && zip->odd_bcj_size &&\n'
        '\t\t    zip->uncompressed_buffer_bytes_remaining + 5 >\n'
        '\t\t    zip->uncompressed_buffer_size)\n'
        '\t\t\tbreak;\n'
        '\t\tif (zip->pack_stream_inbytes_remaining == 0 &&\n'
        '\t\t    zip->folder_outbytes_remaining == 0)\n'
        '\t\t\tbreak;\n'
        '\t\tif (end_of_data || (bytes_in == 0 && bytes_out == 0)) {\n'
        '\t\t\tarchive_set_error(&(a->archive),\n'
        '\t\t\t    ARCHIVE_ERRNO_MISC, "Damaged 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tread_consume(a);',
        '\t\tif (zip->aes_valid) {\n'
        '\t\t\twhile (zip->aes_plain_pos == zip->aes_plain_len && zip->pack_stream_inbytes_remaining > 0) {\n'
        '\t\t\t\tconst unsigned char *cipher_ptr;\n'
        '\t\t\t\tsize_t avail_cipher, take_cipher, total_ready, blocks_bytes, usable_plain;\n'
        '\t\t\t\tunsigned char first_block[16];\n'
        '\t\t\t\tzip->aes_plain_pos = 0;\n'
        '\t\t\t\tzip->aes_plain_len = 0;\n'
        '\t\t\t\tbuff_in = __archive_read_ahead(a, 1, &bytes_avail);\n'
        '\t\t\t\tif (bytes_avail <= 0) {\n'
        '\t\t\t\t\tarchive_set_error(&a->archive, ARCHIVE_ERRNO_FILE_FORMAT,\n'
        '\t\t\t\t\t    "Truncated 7-Zip file body");\n'
        '\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t}\n'
        '\t\t\t\tavail_cipher = (size_t)bytes_avail;\n'
        '\t\t\t\tif (avail_cipher > (uint64_t)zip->pack_stream_inbytes_remaining)\n'
        '\t\t\t\t\tavail_cipher = (size_t)zip->pack_stream_inbytes_remaining;\n'
        '\t\t\t\tcipher_ptr = (const unsigned char *)buff_in;\n'
        '\t\t\t\tif (zip->aes_tail_len > 0) {\n'
        '\t\t\t\t\tsize_t need = 16 - zip->aes_tail_len;\n'
        '\t\t\t\t\tif (avail_cipher < need) {\n'
        '\t\t\t\t\t\tmemcpy(zip->aes_tail + zip->aes_tail_len, cipher_ptr, avail_cipher);\n'
        '\t\t\t\t\t\tzip->aes_tail_len += avail_cipher;\n'
        '\t\t\t\t\t\tif (__archive_read_consume(a, (int64_t)avail_cipher) < 0)\n'
        '\t\t\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t\t\tzip->stream_offset += (int64_t)avail_cipher;\n'
        '\t\t\t\t\t\tzip->pack_stream_inbytes_remaining -= (int64_t)avail_cipher;\n'
        '\t\t\t\t\t\tcontinue;\n'
        '\t\t\t\t\t}\n'
        '\t\t\t\t\tmemcpy(first_block, zip->aes_tail, zip->aes_tail_len);\n'
        '\t\t\t\t\tmemcpy(first_block + zip->aes_tail_len, cipher_ptr, need);\n'
        '\t\t\t\t\tzip->aes_tail_len = 0;\n'
        '\t\t\t\t\tif (neiro_7z_aes_decrypt(&zip->aes_ctx, first_block, zip->aes_plain_buf, 16) != 0) {\n'
        '\t\t\t\t\t\tarchive_set_error(&a->archive, ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t\t\t    "Failed to decrypt 7-Zip stream");\n'
        '\t\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t\t}\n'
        '\t\t\t\t\tif (__archive_read_consume(a, (int64_t)need) < 0)\n'
        '\t\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t\tzip->stream_offset += (int64_t)need;\n'
        '\t\t\t\t\tzip->pack_stream_inbytes_remaining -= (int64_t)need;\n'
        '\t\t\t\t\tusable_plain = zip->aes_plain_remaining > 0 ? 16 : 0;\n'
        '\t\t\t\t\tif ((int64_t)usable_plain > zip->aes_plain_remaining)\n'
        '\t\t\t\t\t\tusable_plain = (size_t)zip->aes_plain_remaining;\n'
        '\t\t\t\t\tzip->aes_plain_remaining -= (int64_t)usable_plain;\n'
        '\t\t\t\t\tzip->aes_plain_len = usable_plain;\n'
        '\t\t\t\t\tcontinue;\n'
        '\t\t\t\t}\n'
        '\t\t\t\ttake_cipher = avail_cipher;\n'
        '\t\t\t\tif (take_cipher > zip->aes_plain_buf_size)\n'
        '\t\t\t\t\ttake_cipher = zip->aes_plain_buf_size;\n'
        '\t\t\t\tif (take_cipher < 16) {\n'
        '\t\t\t\t\tmemcpy(zip->aes_tail, cipher_ptr, take_cipher);\n'
        '\t\t\t\t\tzip->aes_tail_len = take_cipher;\n'
        '\t\t\t\t\tif (__archive_read_consume(a, (int64_t)take_cipher) < 0)\n'
        '\t\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t\tzip->stream_offset += (int64_t)take_cipher;\n'
        '\t\t\t\t\tzip->pack_stream_inbytes_remaining -= (int64_t)take_cipher;\n'
        '\t\t\t\t\tcontinue;\n'
        '\t\t\t\t}\n'
        '\t\t\t\ttotal_ready = take_cipher & ~(size_t)15;\n'
        '\t\t\t\tblocks_bytes = total_ready;\n'
        '\t\t\t\tif (neiro_7z_aes_decrypt(&zip->aes_ctx, cipher_ptr, zip->aes_plain_buf, blocks_bytes) != 0) {\n'
        '\t\t\t\t\tarchive_set_error(&a->archive, ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t\t    "Failed to decrypt 7-Zip stream");\n'
        '\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t}\n'
        '\t\t\t\tif (__archive_read_consume(a, (int64_t)blocks_bytes) < 0)\n'
        '\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\tzip->stream_offset += (int64_t)blocks_bytes;\n'
        '\t\t\t\tzip->pack_stream_inbytes_remaining -= (int64_t)blocks_bytes;\n'
        '\t\t\t\tusable_plain = zip->aes_plain_remaining > 0 ? blocks_bytes : 0;\n'
        '\t\t\t\tif ((int64_t)usable_plain > zip->aes_plain_remaining)\n'
        '\t\t\t\t\tusable_plain = (size_t)zip->aes_plain_remaining;\n'
        '\t\t\t\tzip->aes_plain_remaining -= (int64_t)usable_plain;\n'
        '\t\t\t\tzip->aes_plain_len = usable_plain;\n'
        '\t\t\t}\n'
        '\t\t\tif (zip->aes_plain_pos == zip->aes_plain_len && zip->aes_tail_len > 0) {\n'
        '\t\t\t\tarchive_set_error(&a->archive, ARCHIVE_ERRNO_FILE_FORMAT,\n'
        '\t\t\t\t    "Truncated 7-Zip cipher block");\n'
        '\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t}\n'
        '\t\t\tbuff_out = zip->uncompressed_buffer + zip->uncompressed_buffer_bytes_remaining;\n'
        '\t\t\tbytes_out = zip->uncompressed_buffer_size - zip->uncompressed_buffer_bytes_remaining;\n'
        '\t\t\tbuff_in = zip->aes_plain_buf + zip->aes_plain_pos;\n'
        '\t\t\tbytes_in = zip->aes_plain_len - zip->aes_plain_pos;\n'
        '\t\t\tr = decompress(a, zip, buff_out, &bytes_out, buff_in, &bytes_in);\n'
        '\t\t\tswitch (r) {\n'
        '\t\t\tcase ARCHIVE_OK:\n'
        '\t\t\t\tend_of_data = 0;\n'
        '\t\t\t\tbreak;\n'
        '\t\t\tcase ARCHIVE_EOF:\n'
        '\t\t\t\tend_of_data = 1;\n'
        '\t\t\t\tbreak;\n'
        '\t\t\tdefault:\n'
        '\t\t\t\tarchive_set_error(&a->archive, ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t    "Incorrect passphrase or damaged encrypted 7-Zip stream");\n'
        '\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t}\n'
        '\t\t\tzip->aes_plain_pos += bytes_in;\n'
        '\t\t\tif (bytes_out > (uint64_t)zip->folder_outbytes_remaining)\n'
        '\t\t\t\tbytes_out = (size_t)zip->folder_outbytes_remaining;\n'
        '\t\t\tzip->folder_outbytes_remaining -= bytes_out;\n'
        '\t\t\tzip->uncompressed_buffer_bytes_remaining += bytes_out;\n'
        '\t\t\tzip->pack_stream_bytes_unconsumed = 0;\n'
        '\t\t\tif (zip->uncompressed_buffer_bytes_remaining == zip->uncompressed_buffer_size)\n'
        '\t\t\t\tbreak;\n'
        '\t\t\tif (zip->codec2 == _7Z_X86 && zip->odd_bcj_size &&\n'
        '\t\t\t    zip->uncompressed_buffer_bytes_remaining + 5 > zip->uncompressed_buffer_size)\n'
        '\t\t\t\tbreak;\n'
        '\t\t\tif (zip->folder_outbytes_remaining == 0) {\n'
        '\t\t\t\tzip->pack_stream_inbytes_remaining = 0;\n'
        '\t\t\t\tbreak;\n'
        '\t\t\t}\n'
        '\t\t\tif (end_of_data || (bytes_in == 0 && bytes_out == 0)) {\n'
        '\t\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t    "Incorrect passphrase or damaged encrypted 7-Zip stream");\n'
        '\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t}\n'
        '\t\t\tcontinue;\n'
        '\t\t}\n'
        '\n'
        '\t\t/*\n'
        '\t\t * Note: \'1\' here is a performance optimization.\n'
        '\t\t * Recall that the decompression layer returns a count of\n'
        '\t\t * available bytes; asking for more than that forces the\n'
        '\t\t * decompressor to combine reads by copying data.\n'
        '\t\t */\n'
        '\t\tbuff_in = __archive_read_ahead(a, 1, &bytes_avail);\n'
        '\t\tif (bytes_avail <= 0) {\n'
        '\t\t\tarchive_set_error(&a->archive,\n'
        '\t\t\t    ARCHIVE_ERRNO_FILE_FORMAT,\n'
        '\t\t\t    "Truncated 7-Zip file body");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\n'
        '\t\tbuff_out = zip->uncompressed_buffer\n'
        '\t\t\t+ zip->uncompressed_buffer_bytes_remaining;\n'
        '\t\tbytes_out = zip->uncompressed_buffer_size\n'
        '\t\t\t- zip->uncompressed_buffer_bytes_remaining;\n'
        '\t\tbytes_in = bytes_avail;\n'
        '\t\tif (bytes_in > (uint64_t)zip->pack_stream_inbytes_remaining)\n'
        '\t\t\tbytes_in = (size_t)zip->pack_stream_inbytes_remaining;\n'
        '\t\t/* Drive decompression. */\n'
        '\t\tr = decompress(a, zip, buff_out, &bytes_out,\n'
        '\t\t\tbuff_in, &bytes_in);\n'
        '\t\tswitch (r) {\n'
        '\t\tcase ARCHIVE_OK:\n'
        '\t\t\tend_of_data = 0;\n'
        '\t\t\tbreak;\n'
        '\t\tcase ARCHIVE_EOF:\n'
        '\t\t\tend_of_data = 1;\n'
        '\t\t\tbreak;\n'
        '\t\tdefault:\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tzip->pack_stream_inbytes_remaining -= bytes_in;\n'
        '\t\tif (bytes_out > (uint64_t)zip->folder_outbytes_remaining)\n'
        '\t\t\tbytes_out = (size_t)zip->folder_outbytes_remaining;\n'
        '\t\tzip->folder_outbytes_remaining -= bytes_out;\n'
        '\t\tzip->uncompressed_buffer_bytes_remaining += bytes_out;\n'
        '\t\tzip->pack_stream_bytes_unconsumed = bytes_in;\n'
        '\n'
        '\t\t/*\n'
        '\t\t * Continue decompression until uncompressed_buffer is full.\n'
        '\t\t */\n'
        '\t\tif (zip->uncompressed_buffer_bytes_remaining ==\n'
        '\t\t    zip->uncompressed_buffer_size)\n'
        '\t\t\tbreak;\n'
        '\t\tif (zip->codec2 == _7Z_X86 && zip->odd_bcj_size &&\n'
        '\t\t    zip->uncompressed_buffer_bytes_remaining + 5 >\n'
        '\t\t    zip->uncompressed_buffer_size)\n'
        '\t\t\tbreak;\n'
        '\t\tif (zip->pack_stream_inbytes_remaining == 0 &&\n'
        '\t\t    zip->folder_outbytes_remaining == 0)\n'
        '\t\t\tbreak;\n'
        '\t\tif (end_of_data || (bytes_in == 0 && bytes_out == 0)) {\n'
        '\t\t\tarchive_set_error(&(a->archive),\n'
        '\t\t\t    ARCHIVE_ERRNO_MISC, "Damaged 7-Zip archive");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tread_consume(a);',
    )

    replace_once(
        sevenzip,
        '\tsize_t i;\n'
        '\tint r, found_bcj2 = 0;\n'
        '\n'
        '\t/*\n'
        '\t * Release the memory which the previous folder used for BCJ2.\n'
        '\t */\n'
        '\tfor (i = 0; i < 3; i++) {\n'
        '\t\tfree(zip->sub_stream_buff[i]);\n'
        '\t\tzip->sub_stream_buff[i] = NULL;\n'
        '\t}\n'
        '\n'
        '\t/*\n'
        '\t * Check coder types before modifying any stream-reader state, so that\n'
        '\t * an early return leaves zip unchanged (avoids partially-initialized\n'
        '\t * state that callers would have to reason about).\n'
        '\t */\n'
        '\tfor (i = 0; i < folder->numCoders; i++) {\n'
        '\t\tswitch(folder->coders[i].codec) {\n'
        '\t\t\tcase _7Z_CRYPTO_MAIN_ZIP:\n'
        '\t\t\tcase _7Z_CRYPTO_RAR_29:\n'
        '\t\t\tcase _7Z_CRYPTO_AES_256_SHA_256: {\n'
        '\t\t\t\t/* For entry that is associated with this folder, mark\n'
        '\t\t\t\t   it as encrypted (data+metadata). */\n'
        '\t\t\t\tzip->has_encrypted_entries = 1;\n'
        '\t\t\t\tif (a->entry) {\n'
        '\t\t\t\t\tarchive_entry_set_is_data_encrypted(a->entry, 1);\n'
        '\t\t\t\t\tarchive_entry_set_is_metadata_encrypted(a->entry, 1);\n'
        '\t\t\t\t}\n'
        '\t\t\t\tarchive_set_error(&(a->archive),\n'
        '\t\t\t\t\tARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t\t"The %s is encrypted, "\n'
        '\t\t\t\t\t"but currently not supported", cname);\n'
        '\t\t\t\treturn (header ? ARCHIVE_FATAL : ARCHIVE_FAILED);\n'
        '\t\t\t}\n'
        '\t\t\tcase _7Z_X86_BCJ2: {\n'
        '\t\t\t\tfound_bcj2++;\n'
        '\t\t\t\tbreak;\n'
        '\t\t\t}\n'
        '\t\t}\n'
        '\t}\n'
        '\t/* Now that we\'ve checked for encryption, if there were still no\n'
        '\t * encrypted entries found we can say for sure that there are none.\n'
        '\t */\n'
        '\tif (zip->has_encrypted_entries == ARCHIVE_READ_FORMAT_ENCRYPTION_DONT_KNOW) {\n'
        '\t\tzip->has_encrypted_entries = 0;\n'
        '\t}\n'
        '\n'
        '\tif ((folder->numCoders > 2 && !found_bcj2) || found_bcj2 > 1) {\n'
        '\t\tarchive_set_error(&(a->archive),\n'
        '\t\t    ARCHIVE_ERRNO_MISC,\n'
        '\t\t    "The %s is encoded with many filters, "\n'
        '\t\t    "but currently not supported", cname);\n'
        '\t\treturn (header ? ARCHIVE_FATAL : ARCHIVE_FAILED);\n'
        '\t}\n'
        '\n'
        '\t/*\n'
        '\t * Initialize a stream reader.\n'
        '\t */\n'
        '\tzip->pack_stream_remaining = folder->numPackedStreams;\n'
        '\tzip->pack_stream_index = folder->packIndex;\n'
        '\tzip->folder_outbytes_remaining = folder_uncompressed_size(folder);\n'
        '\tzip->uncompressed_buffer_bytes_remaining = 0;\n'
        '\tcoder1 = &(folder->coders[0]);\n'
        '\tif (folder->numCoders == 2)\n'
        '\t\tcoder2 = &(folder->coders[1]);\n'
        '\telse\n'
        '\t\tcoder2 = NULL;',
        '\tsize_t i, out_cursor = 0, aes_coder_index = SIZE_MAX, aes_out_index = 0;\n'
        '\tint r, found_bcj2 = 0, found_aes = 0;\n'
        '\tstatic const struct _7z_coder coder_copy_only = { _7Z_COPY, 1, 1, 0, NULL };\n'
        '\n'
        '\t/*\n'
        '\t * Release the memory which the previous folder used for BCJ2.\n'
        '\t */\n'
        '\tfor (i = 0; i < 3; i++) {\n'
        '\t\tfree(zip->sub_stream_buff[i]);\n'
        '\t\tzip->sub_stream_buff[i] = NULL;\n'
        '\t}\n'
        '\n'
        '\tfor (i = 0; i < folder->numCoders; i++) {\n'
        '\t\tswitch (folder->coders[i].codec) {\n'
        '\t\t\tcase _7Z_CRYPTO_MAIN_ZIP:\n'
        '\t\t\tcase _7Z_CRYPTO_RAR_29: {\n'
        '\t\t\t\tzip->has_encrypted_entries = 1;\n'
        '\t\t\t\tif (a->entry) {\n'
        '\t\t\t\t\tarchive_entry_set_is_data_encrypted(a->entry, 1);\n'
        '\t\t\t\t\tarchive_entry_set_is_metadata_encrypted(a->entry, 1);\n'
        '\t\t\t\t}\n'
        '\t\t\t\tarchive_set_error(&(a->archive),\n'
        '\t\t\t\t\tARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t\t"The %s is encrypted, "\n'
        '\t\t\t\t\t"but currently not supported", cname);\n'
        '\t\t\t\treturn (header ? ARCHIVE_FATAL : ARCHIVE_FAILED);\n'
        '\t\t\t}\n'
        '\t\t\tcase _7Z_CRYPTO_AES_256_SHA_256: {\n'
        '\t\t\t\tzip->has_encrypted_entries = 1;\n'
        '\t\t\t\tif (a->entry) {\n'
        '\t\t\t\t\tarchive_entry_set_is_data_encrypted(a->entry, 1);\n'
        '\t\t\t\t\tarchive_entry_set_is_metadata_encrypted(a->entry, 1);\n'
        '\t\t\t\t}\n'
        '\t\t\t\tfound_aes++;\n'
        '\t\t\t\taes_coder_index = i;\n'
        '\t\t\t\taes_out_index = out_cursor;\n'
        '\t\t\t\tbreak;\n'
        '\t\t\t}\n'
        '\t\t\tcase _7Z_X86_BCJ2: {\n'
        '\t\t\t\tfound_bcj2++;\n'
        '\t\t\t\tbreak;\n'
        '\t\t\t}\n'
        '\t\t}\n'
        '\t\tout_cursor += folder->coders[i].numOutStreams;\n'
        '\t}\n'
        '\tif (zip->has_encrypted_entries == ARCHIVE_READ_FORMAT_ENCRYPTION_DONT_KNOW) {\n'
        '\t\tzip->has_encrypted_entries = 0;\n'
        '\t}\n'
        '\n'
        '\tif (found_aes > 0) {\n'
        '\t\tconst struct _7z_coder *aes_coder;\n'
        '\t\tuint8_t cycles = 0, salt[16], iv[16], key[32];\n'
        '\t\tsize_t salt_size = 0;\n'
        '\t\tif (found_aes > 1 || found_bcj2 > 0 || folder->numPackedStreams != 1 ||\n'
        '\t\t    folder->coders[aes_coder_index].numInStreams != 1 ||\n'
        '\t\t    folder->coders[aes_coder_index].numOutStreams != 1 ||\n'
        '\t\t    aes_out_index >= folder->numOutStreams ||\n'
        '\t\t    folder->numCoders - 1 > 2) {\n'
        '\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t    "The %s is encrypted with an unsupported filter layout", cname);\n'
        '\t\t\treturn (header ? ARCHIVE_FATAL : ARCHIVE_FAILED);\n'
        '\t\t}\n'
        '\t\tif (zip->aes_passphrase == NULL) {\n'
        '\t\t\tconst char *pw;\n'
        '\t\t\t__archive_read_reset_passphrase(a);\n'
        '\t\t\tpw = __archive_read_next_passphrase(a);\n'
        '\t\t\tif (pw != NULL && pw[0] != \'\\0\') {\n'
        '\t\t\t\tzip->aes_passphrase = strdup(pw);\n'
        '\t\t\t\tif (zip->aes_passphrase == NULL) {\n'
        '\t\t\t\t\tarchive_set_error(&(a->archive), ENOMEM,\n'
        '\t\t\t\t\t    "No memory for 7-Zip passphrase");\n'
        '\t\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t\t}\n'
        '\t\t\t}\n'
        '\t\t}\n'
        '\t\tif (zip->aes_passphrase == NULL || zip->aes_passphrase[0] == \'\\0\') {\n'
        '\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t    "The %s is encrypted, passphrase required", cname);\n'
        '\t\t\treturn (header ? ARCHIVE_FATAL : ARCHIVE_FAILED);\n'
        '\t\t}\n'
        '\t\taes_coder = &(folder->coders[aes_coder_index]);\n'
        '\t\tif (neiro_7z_aes_parse_properties(aes_coder->properties, aes_coder->propertiesSize,\n'
        '\t\t    &cycles, salt, &salt_size, iv) != 0) {\n'
        '\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_FILE_FORMAT,\n'
        '\t\t\t    "Invalid 7-Zip AES properties");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tif (zip->aes_key_cache_valid &&\n'
        '\t\t    zip->aes_key_cache_cycles == cycles &&\n'
        '\t\t    zip->aes_key_cache_salt_size == (uint8_t)salt_size &&\n'
        '\t\t    (salt_size == 0 || memcmp(zip->aes_key_cache_salt, salt, salt_size) == 0)) {\n'
        '\t\t\tmemcpy(key, zip->aes_key_cache_key, 32);\n'
        '\t\t} else {\n'
        '\t\t\tif (neiro_7z_aes_derive_key_ex(zip->aes_passphrase, cycles, salt, salt_size, key,\n'
        '\t\t\t    neiro_archive_should_stop) != 0) {\n'
        '\t\t\t\tif (neiro_archive_should_stop()) {\n'
        '\t\t\t\t\tarchive_set_error(&(a->archive), ECANCELED,\n'
        '\t\t\t\t\t    "Archive processing interrupted");\n'
        '\t\t\t\t} else {\n'
        '\t\t\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t\t\t    "Unsupported 7-Zip encryption parameters for %s", cname);\n'
        '\t\t\t\t}\n'
        '\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t}\n'
        '\t\t\tzip->aes_key_cache_cycles = cycles;\n'
        '\t\t\tzip->aes_key_cache_salt_size = (uint8_t)salt_size;\n'
        '\t\t\tmemcpy(zip->aes_key_cache_salt, salt, 16);\n'
        '\t\t\tmemcpy(zip->aes_key_cache_key, key, 32);\n'
        '\t\t\tzip->aes_key_cache_valid = 1;\n'
        '\t\t}\n'
        '\t\tif (folder->unPackSize[aes_out_index] < 0) {\n'
        '\t\t\tneiro_7z_secure_zero(key, sizeof(key));\n'
        '\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_FILE_FORMAT,\n'
        '\t\t\t    "Invalid 7-Zip AES stream size");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tif (zip->aes_plain_buf == NULL) {\n'
        '\t\t\tzip->aes_plain_buf_size = UBUFF_SIZE;\n'
        '\t\t\tzip->aes_plain_buf = malloc(zip->aes_plain_buf_size);\n'
        '\t\t\tif (zip->aes_plain_buf == NULL) {\n'
        '\t\t\t\tneiro_7z_secure_zero(key, sizeof(key));\n'
        '\t\t\t\tarchive_set_error(&(a->archive), ENOMEM,\n'
        '\t\t\t\t    "No memory for 7-Zip decryption buffer");\n'
        '\t\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t\t}\n'
        '\t\t}\n'
        '\t\tif (neiro_7z_aes_init(&zip->aes_ctx, key, iv) != 0) {\n'
        '\t\t\tneiro_7z_secure_zero(key, sizeof(key));\n'
        '\t\t\tarchive_set_error(&(a->archive), ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t    "Failed to initialize 7-Zip AES cipher");\n'
        '\t\t\treturn (ARCHIVE_FATAL);\n'
        '\t\t}\n'
        '\t\tneiro_7z_secure_zero(key, sizeof(key));\n'
        '\t\tzip->aes_valid = 1;\n'
        '\t\tzip->aes_plain_remaining = folder->unPackSize[aes_out_index];\n'
        '\t\tzip->aes_plain_pos = 0;\n'
        '\t\tzip->aes_plain_len = 0;\n'
        '\t\tzip->aes_tail_len = 0;\n'
        '\t} else {\n'
        '\t\tif (zip->aes_valid) {\n'
        '\t\t\tneiro_7z_aes_free(&zip->aes_ctx);\n'
        '\t\t\tzip->aes_valid = 0;\n'
        '\t\t}\n'
        '\t\tzip->aes_plain_remaining = 0;\n'
        '\t\tzip->aes_plain_pos = 0;\n'
        '\t\tzip->aes_plain_len = 0;\n'
        '\t\tzip->aes_tail_len = 0;\n'
        '\t\tif ((folder->numCoders > 2 && !found_bcj2) || found_bcj2 > 1) {\n'
        '\t\t\tarchive_set_error(&(a->archive),\n'
        '\t\t\t    ARCHIVE_ERRNO_MISC,\n'
        '\t\t\t    "The %s is encoded with many filters, "\n'
        '\t\t\t    "but currently not supported", cname);\n'
        '\t\t\treturn (header ? ARCHIVE_FATAL : ARCHIVE_FAILED);\n'
        '\t\t}\n'
        '\t}\n'
        '\n'
        '\t/*\n'
        '\t * Initialize a stream reader.\n'
        '\t */\n'
        '\tzip->pack_stream_remaining = folder->numPackedStreams;\n'
        '\tzip->pack_stream_index = folder->packIndex;\n'
        '\tzip->folder_outbytes_remaining = folder_uncompressed_size(folder);\n'
        '\tzip->uncompressed_buffer_bytes_remaining = 0;\n'
        '\tif (found_aes > 0) {\n'
        '\t\tconst struct _7z_coder *non_aes[2] = { NULL, NULL };\n'
        '\t\tsize_t non_aes_count = 0;\n'
        '\t\tfor (i = 0; i < folder->numCoders; i++) {\n'
        '\t\t\tif (i == aes_coder_index) continue;\n'
        '\t\t\tif (non_aes_count < 2) non_aes[non_aes_count++] = &(folder->coders[i]);\n'
        '\t\t}\n'
        '\t\tcoder1 = non_aes_count >= 1 ? non_aes[0] : &coder_copy_only;\n'
        '\t\tcoder2 = non_aes_count >= 2 ? non_aes[1] : NULL;\n'
        '\t\tif (coder2 != NULL &&\n'
        '\t\t    (coder1->codec == _7Z_X86 || coder1->codec == _7Z_ARM ||\n'
        '\t\t     coder1->codec == _7Z_ARM64 || coder1->codec == _7Z_POWERPC ||\n'
        '\t\t     coder1->codec == _7Z_SPARC || coder1->codec == _7Z_DELTA)) {\n'
        '\t\t\tconst struct _7z_coder *swap_coder = coder1;\n'
        '\t\t\tcoder1 = coder2;\n'
        '\t\t\tcoder2 = swap_coder;\n'
        '\t\t}\n'
        '\t} else {\n'
        '\t\tcoder1 = &(folder->coders[0]);\n'
        '\t\tif (folder->numCoders == 2)\n'
        '\t\t\tcoder2 = &(folder->coders[1]);\n'
        '\t\telse\n'
        '\t\t\tcoder2 = NULL;\n'
        '\t}',
    )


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
    enable_7zip_aes_decryption(output)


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
