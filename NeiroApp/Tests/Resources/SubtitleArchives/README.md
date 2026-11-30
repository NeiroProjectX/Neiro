# Synthetic archive fixtures

These archives contain original test text, not user subtitle packs. The equivalent
ZIP, 7z LZMA2 solid, RAR4 solid, and RAR5 solid fixtures contain exactly these bytes:

- `RJ01619315/mp3/01 星.lrc`: 43 bytes, SHA-256 in `manifest.json`.
- `RJ123456/CD1/02 Rain.srt`: 37 bytes, SHA-256 in `manifest.json`.

The cancellation archives begin with a 19 MiB non-subtitle member so tests can
observe decoding work and cancellation even when no output file is retained.
Encrypted archives use the public test password `fixture-only`.
Bad CRC, split ZIP, and unsafe path fixtures are intentionally rejected.

`streaming-utf8-descriptors.zip` is separately generated from three synthetic
Chinese/Japanese paths across `RJ01619315/mp3/` and `RJ123456/CD1/`. Its text is
only `synthetic-only-A/B/C` with minimal subtitle timestamps. Every entry uses
Deflate (method 8), flags `0x0808` (UTF-8 plus data descriptor), zero local-header
CRC/sizes, and an actual signed data descriptor. No user archive was read to
create it. Expected byte counts and hashes are in `streamingEntries`.

Run `python tools/generate_archive_fixtures.py --streaming-only` to regenerate only
this ZIP and its manifest entry; it needs no RAR writer or third-party packages
and preserves the hashes of all existing fixtures.

`bulk-name-collisions.zip` contains 5,001 synthetic work directories and 20,018
retained subtitle occurrences (25,024 headers including nested containers).
It covers NFC/NFD spelling, case aliases, exact duplicates with equal and different
bytes, a file sharing a logical name with a directory, distinct and duplicate
nested-container names, and a literal directory path matching a nested member.
Every physical output remains distinct; the import service decides content reuse.
Run `python tools/generate_archive_fixtures.py --collisions-only` to regenerate
only this standard-library fixture and its manifest entry. No user archive is read.

Regenerate with `tools/generate_archive_fixtures.py`. The RAR writer used was the
official RAR 6.24 executable from `winrar-x64-624.exe`, SHA-256
`794481dbbc9009a2565726fb5b4a4ab2fe216ff9edbb08951548ee765de9b4a6`.
Its installer and executable are development tools outside the committed fixture
directory. UnRAR 7.20 is the production decoder.
