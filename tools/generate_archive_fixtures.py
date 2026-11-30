#!/usr/bin/env python3
"""Recreate synthetic subtitle fixtures; requires py7zr 1.0.0 and RAR 6.24.

RAR's writer is used only by this contributor script, never shipped or invoked by iOS.
Pass --bandizip to also regenerate the genuinely encrypted ZIP fixture.
Pass --streaming-only to update only the synthetic streaming ZIP with the standard library.
Pass --collisions-only to update the large synthetic logical-name collision ZIP.
Pass --names-only to update the filename encoding/repair ZIP.
"""
import argparse
import hashlib
import io
import json
import pathlib
import stat
import struct
import subprocess
import warnings
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "NeiroApp/Tests/Resources/SubtitleArchives"
INPUT = ROOT / "build/archive-fixture-input"
CONTENTS = {
    "RJ01619315/mp3/01 星.lrc": "[00:00.00]星の声\n[00:03.20]おやすみ\n".encode(),
    "RJ123456/CD1/02 Rain.srt": b"1\n00:00:01,000 --> 00:00:02,500\nRain\n",
}
STREAMING_NAME = "streaming-utf8-descriptors.zip"
COLLISION_NAME = "bulk-name-collisions.zip"
STREAMING_CONTENTS = {
    "RJ01619315/mp3/01 合成中文.lrc": b"[00:00.00]synthetic-only-A\n",
    "RJ01619315/mp3/02 合成テスト.srt": b"1\n00:00:01,000 --> 00:00:02,000\nsynthetic-only-B\n",
    "RJ123456/CD1/03 中文テスト.vtt": b"WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nsynthetic-only-C\n",
}


def rar(writer, name, arguments, files):
    target = FIXTURES / name
    if target.exists():
        target.unlink()
    result = subprocess.run([str(writer), "a", "-cfg-", "-idq", "-y", "-mt1", *arguments,
                             str(target), *files], cwd=INPUT, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"RAR fixture failed: {name}: {result.stdout!r} {result.stderr!r}")


def make_zip(name, contents, compression=zipfile.ZIP_DEFLATED):
    with zipfile.ZipFile(FIXTURES / name, "w", compression) as archive:
        for path, data in contents.items():
            info = zipfile.ZipInfo(path, (2026, 10, 8, 0, 0, 0))
            info.compress_type = compression
            info.external_attr = (stat.S_IFREG | 0o600) << 16
            archive.writestr(info, data)


def update_filename_fixture():
    """Invalid UTF-8 is intentional; write exact ZIP names without charset guessing."""
    import zlib
    members = [
        (b"RJ01619315/normal.lrc", b"[00:01]normal"),
        ("RJ01619315/字幕/星.lrc".encode(), b"[00:01]unicode"),
        (b"RJ01619315/broken\xff.lrc", b"[00:01]raw-name"),
        (b"RJ01619315/broken~FF.lrc", b"[00:01]literal-name"),
        (b"RJ01619315/control\x01.lrc", b"[00:01]control"),
        (b"RJ01619315/colon:name.lrc", b"[00:01]colon"),
    ]
    payload = bytearray()
    central = bytearray()
    for name, data in members:
        offset = len(payload)
        crc = zlib.crc32(data)
        payload += struct.pack("<IHHHHHIIIHH", 0x04034b50, 20, 0x800, 0, 0, 0, crc, len(data), len(data), len(name), 0)
        payload += name + data
        central += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 0x314, 20, 0x800, 0, 0, 0,
                               crc, len(data), len(data), len(name), 0, 0, 0, 0, (stat.S_IFREG | 0o600) << 16, offset)
        central += name
    central_offset = len(payload)
    payload += central
    payload += struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, len(members), len(members), len(central), central_offset, 0)
    name = "filename-repair.zip"
    (FIXTURES / name).write_bytes(payload)
    manifest_path = FIXTURES / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["fixtureSHA256"][name] = hashlib.sha256(payload).hexdigest()
    manifest["fixtureSHA256"] = dict(sorted(manifest["fixtureSHA256"].items()))
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def make_seven(name, contents, password=None, encrypted_header=False, dictionary=8 * 1024 * 1024):
    import py7zr

    with py7zr.SevenZipFile(FIXTURES / name, "w", password=password,
                           header_encryption=encrypted_header,
                           filters=[{"id": py7zr.FILTER_LZMA2, "dict_size": dictionary}]
                           if password is None else None) as archive:
        for path, data in contents.items():
            archive.writestr(data, path)


def make_streaming_zip():
    class NonSeekable(io.BytesIO):
        def seekable(self):
            return False

        def seek(self, *args):
            raise io.UnsupportedOperation("Synthetic non-seekable ZIP output")

    output = NonSeekable()
    with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as archive:
        for path, data in STREAMING_CONTENTS.items():
            info = zipfile.ZipInfo(path, (2026, 10, 8, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = (stat.S_IFREG | 0o600) << 16
            archive.writestr(info, data)
    payload = output.getvalue()
    # Verify real descriptors, not just patched flag bits or ZIP_STORED entries.
    with zipfile.ZipFile(io.BytesIO(payload)) as archive:
        for entry in archive.infolist():
            assert entry.compress_type == 8 and entry.flag_bits == 0x0808
            offset = entry.header_offset
            assert struct.unpack_from("<HH", payload, offset + 6) == (0x0808, 8)
            assert struct.unpack_from("<III", payload, offset + 14) == (0, 0, 0)
            name_size, extra_size = struct.unpack_from("<HH", payload, offset + 26)
            descriptor = offset + 30 + name_size + extra_size + entry.compress_size
            assert payload[descriptor:descriptor + 4] == b"PK\x07\x08"
            assert struct.unpack_from("<III", payload, descriptor + 4) == (
                entry.CRC, entry.compress_size, entry.file_size)
            assert archive.read(entry) == STREAMING_CONTENTS[entry.filename]
    FIXTURES.mkdir(parents=True, exist_ok=True)
    (FIXTURES / STREAMING_NAME).write_bytes(payload)
    return {path: {"sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}
            for path, data in STREAMING_CONTENTS.items()}


def update_streaming_fixture():
    manifest_path = FIXTURES / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["streamingEntries"] = make_streaming_zip()
    manifest["fixtureSHA256"][STREAMING_NAME] = hashlib.sha256((FIXTURES / STREAMING_NAME).read_bytes()).hexdigest()
    manifest["fixtureSHA256"] = dict(sorted(manifest["fixtureSHA256"].items()))
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def make_collision_zip():
    def member(archive, path, data, directory=False):
        info = zipfile.ZipInfo(path, (2026, 10, 8, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = ((stat.S_IFDIR | 0o755) if directory else (stat.S_IFREG | 0o600)) << 16
        if directory:
            info.external_attr |= 0x10
        archive.writestr(info, data)

    def inner(text):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w") as archive:
            member(archive, "RJ888888/01.lrc", text)
        return output.getvalue()

    first_inner = inner(b"[00:01.00]Synthetic nested first\n")
    second_inner = inner(b"[00:01.00]Synthetic nested second\n")
    output = io.BytesIO()
    # Duplicates are intentional fixtures, including identical names with distinct payloads.
    with warnings.catch_warnings():
        warnings.filterwarnings("ignore", message="Duplicate name:.*", category=UserWarning, module="zipfile")
        with zipfile.ZipFile(output, "w") as archive:
            for work in range(5001):
                directory = f"RJ{10000000 + work}/"
                member(archive, directory, b"", directory=True)
                for track in range(1, 5):
                    member(archive, f"{directory}{track:02d}.lrc", b"[00:00.00]Synthetic collection cue\n")
            for path, data in [
                ("RJ777777/Caf\u00e9/01.lrc", b"[00:01.00]Synthetic NFC\n"),
                ("RJ777777/Cafe\u0301/01.lrc", b"[00:01.00]Synthetic NFD\n"),
                ("RJ777777/Case/02.lrc", b"[00:01.00]Synthetic uppercase\n"),
                ("RJ777777/case/02.lrc", b"[00:01.00]Synthetic lowercase\n"),
                ("RJ777777/repeated.lrc", b"[00:01.00]Synthetic repeated A\n"),
                ("RJ777777/repeated.lrc", b"[00:01.00]Synthetic repeated A\n"),
                ("RJ777777/repeated.lrc", b"[00:01.00]Synthetic repeated B\n"),
                ("RJ777777/Container.lrc", b"[00:01.00]Synthetic file and directory\n"),
            ]:
                member(archive, path, data)
            member(archive, "RJ777777/Container.lrc/", b"", directory=True)
            member(archive, "RJ777777/Container.lrc/03.lrc", b"[00:01.00]Synthetic child\n")
            member(archive, "same.zip/RJ888888/01.lrc", b"[00:01.00]Synthetic literal directory\n")
            for path, data in [("first.zip", first_inner), ("second.zip", second_inner),
                               ("same.zip", first_inner), ("same.zip", second_inner)]:
                member(archive, path, data)
    payload = output.getvalue()
    with zipfile.ZipFile(io.BytesIO(payload)) as archive:
        assert len(archive.infolist()) == 25020
        assert archive.testzip() is None
        repeated = [archive.read(info) for info in archive.infolist() if info.filename == "RJ777777/repeated.lrc"]
        assert repeated == [b"[00:01.00]Synthetic repeated A\n"] * 2 + [b"[00:01.00]Synthetic repeated B\n"]
    FIXTURES.mkdir(parents=True, exist_ok=True)
    (FIXTURES / COLLISION_NAME).write_bytes(payload)
    return {"baseWorkCount": 5001, "baseTracksPerWork": 4, "outerEntries": 25020,
            "entriesIncludingNested": 25024, "retainedSubtitles": 20018,
            "cases": ["NFC/NFD", "case aliases", "exact duplicate", "file/directory aliases",
                      "separate nested containers", "duplicate nested containers", "literal/nested path aliases"]}


def update_collision_fixture():
    manifest_path = FIXTURES / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["bulkCollisionFixture"] = make_collision_zip()
    manifest["fixtureSHA256"][COLLISION_NAME] = hashlib.sha256((FIXTURES / COLLISION_NAME).read_bytes()).hexdigest()
    manifest["fixtureSHA256"] = dict(sorted(manifest["fixtureSHA256"].items()))
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def main(writer, bandizip):
    FIXTURES.mkdir(parents=True, exist_ok=True)
    INPUT.mkdir(parents=True, exist_ok=True)
    for path, content in CONTENTS.items():
        disk = INPUT / path
        disk.parent.mkdir(parents=True, exist_ok=True)
        disk.write_bytes(content)
    expected = {path: {"sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}
                for path, data in CONTENTS.items()}
    make_zip("equivalent.zip", CONTENTS)
    make_seven("equivalent-lzma2-solid.7z", CONTENTS)
    rar(writer, "equivalent-rar4-solid.rar", ["-ma4", "-s", "-m5", "-md4m"], list(CONTENTS))
    rar(writer, "equivalent-rar5-solid.rar", ["-ma5", "-s", "-m5", "-md8m"], list(CONTENTS))
    rar(writer, "encrypted.rar", ["-ma5", "-s", "-pfixture-only"], list(CONTENTS))
    rar(writer, "encrypted-headers.rar", ["-ma5", "-s", "-hpfixture-only"], list(CONTENTS))
    make_seven("encrypted.7z", CONTENTS, "fixture-only")
    make_seven("encrypted-headers.7z", CONTENTS, "fixture-only", True)
    if bandizip:
        result = subprocess.run([str(bandizip), "c", "-y", "-p:fixture-only", "-fmt:zip",
                                 str(FIXTURES / "encrypted.zip"), *CONTENTS], cwd=INPUT,
                                capture_output=True)
        if result.returncode:
            raise RuntimeError(f"Encrypted ZIP fixture failed: {result.stdout!r}")
    make_seven("large-dictionary.7z", CONTENTS, dictionary=128 * 1024 * 1024)
    # RAR shrinks the declared dictionary for tiny inputs. A >64 MiB source
    # ensures the fixture actually retains the requested 128 MiB dictionary.
    dictionary_input = INPUT / "dictionary-input.bin"
    with dictionary_input.open("wb") as output:
        for _ in range(65):
            output.write(b"dictionary size fixture\n" * 45590 + b"x" * 6)
    rar(writer, "large-dictionary.rar", ["-ma5", "-s", "-md128m", "-m5"], [dictionary_input.name])
    make_zip("nested.zip", {"RJ654321.7z": (FIXTURES / "equivalent-lzma2-solid.7z").read_bytes()})
    make_zip("third-layer.zip", {"collection.zip": (FIXTURES / "nested.zip").read_bytes()})
    make_zip("traversal.zip", {"../outside.lrc": b"[00:00]unsafe"})
    make_zip("absolute.zip", {"/outside.lrc": b"[00:00]unsafe"})
    make_zip("drive-path.zip", {"C:\\outside.lrc": b"[00:00]unsafe"})
    make_zip("case-collision.zip", {"Disc/01.lrc": b"[00:00]one", "disc/02.lrc": b"[00:00]two"})
    unicode_paths = {"Caf\u00e9/01.lrc": b"[00:00]one", "Cafe\u0301/02.lrc": b"[00:00]two"}
    make_zip("unicode-collision.zip", unicode_paths)
    make_seven("unicode-collision.7z", unicode_paths)
    make_zip("skipped-case-collision.zip", {"Disc/image.png": b"not an image", "disc/02.lrc": b"[00:00]two"})
    with zipfile.ZipFile(FIXTURES / "duplicate-path.zip", "w") as archive:
        archive.writestr("01.lrc", b"[00:00]one")
        archive.writestr("01.lrc", b"[00:00]two")
    with zipfile.ZipFile(FIXTURES / "symlink.zip", "w") as archive:
        info = zipfile.ZipInfo("link.lrc", (2026, 10, 8, 0, 0, 0))
        info.create_system = 3
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        archive.writestr(info, "../../outside")
    make_zip("bad-crc.zip", {"safe.lrc": b"[00:00]valid originally"}, zipfile.ZIP_STORED)
    broken = bytearray((FIXTURES / "bad-crc.zip").read_bytes())
    start = 30 + struct.unpack_from("<H", broken, 26)[0] + struct.unpack_from("<H", broken, 28)[0]
    broken[start] ^= 1
    (FIXTURES / "bad-crc.zip").write_bytes(broken)
    split = bytearray((FIXTURES / "equivalent.zip").read_bytes())
    end = split.rfind(b"PK\x05\x06")
    struct.pack_into("<H", split, end + 4, 1)
    (FIXTURES / "split.zip").write_bytes(split)
    (FIXTURES / "truncated.7z").write_bytes((FIXTURES / "equivalent-lzma2-solid.7z").read_bytes()[:50])
    make_zip("empty.zip", {})
    (FIXTURES / "unknown.bin").write_bytes(b"This is not an archive.\n")
    bulk = {"00-skipped-audio.bin": b"audio fixture block\n" * (1024 * 1024), **CONTENTS}
    make_zip("cancellation.zip", bulk)
    make_seven("cancellation-solid.7z", bulk)
    (INPUT / "00-skipped-audio.bin").write_bytes(bulk["00-skipped-audio.bin"])
    rar(writer, "cancellation-rar4-solid.rar", ["-ma4", "-s", "-ds", "-m5", "-md4m"], list(bulk))
    rar(writer, "cancellation-rar5-solid.rar", ["-ma5", "-s", "-ds", "-m5", "-md8m"], list(bulk))
    bulk_collision = make_collision_zip()
    manifest = {"generator": "CPython zipfile; py7zr 1.0.0; RAR 6.24; Bandizip 7.36 for encrypted.zip",
                "equivalentEntries": expected,
                "streamingEntries": make_streaming_zip(),
                "bulkCollisionFixture": bulk_collision,
                "fixtureSHA256": {path.name: hashlib.sha256(path.read_bytes()).hexdigest()
                                  for path in sorted(FIXTURES.iterdir()) if path.suffix in (".zip", ".7z", ".rar", ".bin")}}
    (FIXTURES / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--rar", type=pathlib.Path)
    parser.add_argument("--bandizip", type=pathlib.Path)
    parser.add_argument("--streaming-only", action="store_true")
    parser.add_argument("--collisions-only", action="store_true")
    parser.add_argument("--names-only", action="store_true")
    args = parser.parse_args()
    if args.names_only:
        update_filename_fixture()
    elif args.streaming_only:
        update_streaming_fixture()
    elif args.collisions_only:
        update_collision_fixture()
    else:
        if args.rar is None:
            parser.error("--rar is required unless --streaming-only is selected")
        main(args.rar.resolve(), args.bandizip.resolve() if args.bandizip else None)
