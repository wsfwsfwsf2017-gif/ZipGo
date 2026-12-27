"""Integration checks for the signed, bundled zipgo executable."""

import json
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zipfile


cli = Path(sys.argv[1]).resolve()


def result(stdout, stderr, status, expected):
    assert not stderr, stderr
    assert status == expected, (status, stdout)
    assert stdout.endswith("\n") and len(stdout.splitlines()) == 1, stdout
    parsed = json.loads(stdout)
    assert parsed["schema_version"] == 1 and parsed["ok"] == (expected == 0), parsed
    return parsed


with tempfile.TemporaryDirectory(prefix="zipgo-cli-") as tmp:
    root = Path(tmp).resolve()
    source = root / "中文 目录"
    source.mkdir()
    output = root / "结果 目录"
    output.mkdir()
    output_link = root / "输出链接"
    output_link.symlink_to(output, target_is_directory=True)
    first = source / "资料 1.txt"
    second = source / "-资料 2.txt"
    first.write_text("测试一", encoding="utf-8")
    second.write_text("测试二", encoding="utf-8")

    link = root / "bin" / "zipgo"
    link.parent.mkdir()
    link.symlink_to(cli)

    def run(*args, expected=0, password=None, timeout=15):
        p = subprocess.run(
            [link, *args],
            cwd=source,
            input=password,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )
        return result(p.stdout, p.stderr, p.returncode, expected)

    archive = source / (first.stem + ".zip")
    packed = run("compress", "--", first.name)
    assert len(packed["results"]) == 1
    assert [Path(path).resolve() for path in packed["results"][0]["inputs"]] == [first]
    assert Path(packed["results"][0]["output"]).resolve() == archive
    unpacked = run("extract", archive.name)
    numbered = source / "资料 1 2.txt"
    assert Path(unpacked["results"][0]["output"]).resolve() == numbered
    assert numbered.read_bytes() == first.read_bytes() and first.read_text() == "测试一"

    group = source / "中文 目录.7z"
    packed = run("compress", "--format", "7z", "--", first.name, second.name)
    assert Path(packed["results"][0]["output"]).resolve() == group
    unpacked = run("extract", "--to", "../输出链接", group.name)
    folder = output / "中文 目录"
    assert Path(unpacked["results"][0]["output"]).resolve() == folder
    for item in (first, second):
        assert (folder / item.name).read_bytes() == item.read_bytes()

    broken = source / "损坏.zip"
    broken.write_bytes(b"invalid")
    batch = run("extract", "--to", output, archive.name, broken.name, group.name, expected=1)
    assert [item.get("error", {}).get("code") for item in batch["results"]] == [None, "archive_failed", None]
    assert Path(batch["results"][2]["output"]).name == "中文 目录 2"
    for args in [
        ("extract", archive.name, output / "another.zip"),
        ("extract", "--to", first.name, archive.name),
        ("extract", "--to", "missing", archive.name),
        ("compress", "--format", "rar", first.name),
        ("compress", "--name", "../out", first.name),
        ("extract", "--password-stdin", archive.name, group.name),
    ]:
        invalid = run(*args, expected=2)
        assert invalid["results"] == [] and invalid["error"]["code"] == "invalid_arguments"

    password = "临时测试值"
    encrypted = source / "加密.7z"
    run("compress", "--format", "7z", "--name", "加密", "--password-stdin", first.name,
        password=password + "\n")
    for value, code in [(None, "password_required"), ("wrong\n", "incorrect_password")]:
        flag = ["--password-stdin"] if value is not None else []
        failure = run("extract", *flag, encrypted.name, expected=1, password=value)
        assert failure["results"][0]["error"]["code"] == code
    decrypted = run("extract", "--password-stdin", encrypted.name, password=password + "\n")
    assert Path(decrypted["results"][0]["output"]).read_bytes() == first.read_bytes()
    assert password not in json.dumps(decrypted, ensure_ascii=False)

    # The list lives outside the working directory. Its entries use the same
    # base as positional paths and are never interpreted as options.
    manifest = root / "清单.json"
    list_arg = "../清单.json"
    manifest.write_text(json.dumps([first.name, second.name], ensure_ascii=False), encoding="utf-8")
    listed = run("compress", "--files-from", list_arg, "--name", "清单测试", "--format", "7z",
                 "--password-stdin", password=password + "\n")
    assert [Path(p).resolve() for p in listed["results"][0]["inputs"]] == [first, second]
    restored = run("extract", "--to", output, "--password-stdin", listed["results"][0]["output"],
                   password=password + "\n")
    for item in (first, second):
        assert (Path(restored["results"][0]["output"]) / item.name).read_bytes() == item.read_bytes()
    mixed = root / "另一份.txt"
    mixed.write_text("跨目录", encoding="utf-8")
    manifest.write_text(json.dumps([first.name, str(mixed)]), encoding="utf-8")
    packed = run("compress", "--to", output, "--files-from", list_arg)["results"][0]
    assert [Path(p).resolve() for p in packed["inputs"]] == [first, mixed]
    with zipfile.ZipFile(packed["output"]) as saved:
        assert saved.read(mixed.name) == mixed.read_bytes()
    for args in [
        ("compress", "--files-from", list_arg),  # Different parents require --to.
        ("compress", "--files-from"),
        ("compress", "--to", output, "--files-from", list_arg, "--", first.name),
        ("compress", "--to", output, first.name, "--files-from", list_arg),
        ("compress", "--to", output, "--files-from", list_arg, "--files-from", list_arg),
        ("compress", "--files-from", "."),
        ("extract", "--files-from", list_arg),
    ]:
        invalid = run(*args, expected=2)
        assert invalid["results"] == [] and invalid["error"]["code"] == "invalid_arguments"
    for data in [b"", b"{", b"42", b"[1]", b"[]", b'[""]', b'["a\\u0000b"]', b'["\xff"]']:
        manifest.write_bytes(data)
        invalid = run("compress", "--files-from", list_arg, expected=2)
        assert invalid["results"] == [] and invalid["error"]["code"] == "invalid_arguments"

    # More than 4096 input files used to abort Foundation.Process before any JSON was emitted.
    many = source / "多选"
    many.mkdir()
    names = ["@列表.txt", "-选项.txt", "a*b?.txt", 'a"b.txt', " 前 后 ", "开发👩‍💻.md", "换\n行.txt"]
    names.extend(f"资料-{i:04}.txt" for i in range(5000 - len(names)))
    for name in names:
        (many / name).write_bytes(name.encode("utf-8"))
    relative = [str(Path(many.name) / name) for name in names]
    manifest.write_text(json.dumps(relative[:4100], ensure_ascii=False), encoding="utf-8")
    for count, args in [(4100, ["--files-from", list_arg]), (5000, ["--", *relative])]:
        packed = run("compress", "--to", output, *args, timeout=60)["results"][0]
        assert [Path(p).name for p in packed["inputs"]] == names[:count]
        with zipfile.ZipFile(packed["output"]) as saved:
            assert sorted(saved.namelist()) == sorted(names[:count])
            for name in names[:count]:
                assert saved.read(name) == name.encode("utf-8")
        assert not list(output.glob(".zipgo-*"))

    # Pause the second item inside the engine so the signal test is deterministic.
    helpers = root / "test-helpers"
    helpers.mkdir()
    copied_cli = helpers / "zipgo"
    shutil.copy2(cli, copied_cli)
    engine = helpers / "7zz"
    real_engine = shlex.quote(str(cli.with_name("7zz")))
    engine.write_text(
        "#!/bin/sh\n"
        "for last do :; done\n"
        'case "$last" in */slow.zip) touch running; exec /bin/sleep 30;; esac\n'
        f'exec {real_engine} "$@"\n'
    )
    engine.chmod(0o700)
    slow = source / "slow.zip"
    slow.touch()
    for sig in (signal.SIGINT, signal.SIGTERM):
        destination = root / f"cancel-{sig.name}"
        destination.mkdir()
        process = subprocess.Popen(
            [copied_cli, "extract", "--to", destination, archive, slow, group],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 5
            while not list(destination.glob(".zipgo-*/running")) and time.monotonic() < deadline:
                time.sleep(0.02)
            assert list(destination.glob(".zipgo-*/running")), "second engine did not start"
            process.send_signal(sig)
            stdout, stderr = process.communicate(timeout=5)
            cancelled = result(stdout, stderr, process.returncode, 1)
            assert cancelled["error"]["code"] == "cancelled"
            assert len(cancelled["results"]) == 2
            assert cancelled["results"][1]["error"]["code"] == "cancelled"
            assert sorted(p.name for p in destination.iterdir()) == [first.name]
            assert (destination / first.name).read_bytes() == first.read_bytes()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()

print("ZipGo CLI checks passed")
