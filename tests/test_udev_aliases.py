"""Tests for scripts/setup_udev_aliases.sh.

`id` and `udevadm` are stubbed on PATH, and the rules file and /dev directory
are redirected into a temp dir, so no root or hardware is needed.
"""
import os
import pathlib
import stat
import subprocess

import pytest

SCRIPT = pathlib.Path(__file__).parents[1] / "scripts" / "setup_udev_aliases.sh"


@pytest.fixture
def node(tmp_path):
    bin_dir = tmp_path / "bin"
    dev_dir = tmp_path / "dev"
    bin_dir.mkdir()
    dev_dir.mkdir()
    stubs = {
        "id": "echo 0",
        "udevadm": '[ "$1" = info ] && printf "ID_SERIAL_SHORT=ABC\\nID_USB_INTERFACE_NUM=00\\n"; exit 0',
    }
    for name, body in stubs.items():
        stub = bin_dir / name
        stub.write_text(f"#!/bin/sh\n{body}\n")
        stub.chmod(0o755)
    rules = tmp_path / "99-test.rules"
    env = dict(
        os.environ,
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        CONFLUENCE_RULES_FILE=str(rules),
        CONFLUENCE_DEV_DIR=str(dev_dir),
    )

    def run(*args):
        return subprocess.run(["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True)

    run.rules = rules
    run.dev = dev_dir
    return run


def rule_lines(node):
    return [l for l in node.rules.read_text().splitlines() if not l.startswith("#")]


def rule(name, serial, ifnum=None):
    match = f'ENV{{ID_SERIAL_SHORT}}=="{serial}"'
    if ifnum is not None:
        match += f', ENV{{ID_USB_INTERFACE_NUM}}=="{ifnum}"'
    return f'SUBSYSTEM=="tty", {match}, SYMLINK+="{name}"'


def test_second_run_keeps_first_alias(node):
    assert node("massa=AAA").returncode == 0
    assert node("vfd=BBB:01").returncode == 0
    assert rule_lines(node) == [rule("massa", "AAA"), rule("vfd", "BBB", "01")]
    assert stat.S_IMODE(node.rules.stat().st_mode) == 0o644


def test_same_alias_is_updated(node):
    node("massa=AAA", "vfd=BBB")
    node("massa=CCC")
    assert rule_lines(node) == [rule("massa", "CCC"), rule("vfd", "BBB")]


def test_new_name_for_same_port_replaces_old(node):
    node("old=AAA:00")
    result = node("new=AAA:00")
    assert "replaces 'old'" in result.stdout
    assert rule_lines(node) == [rule("new", "AAA", "00")]


def test_two_names_for_one_port_in_one_run_are_kept(node):
    node("a=AAA", "b=AAA")
    assert rule_lines(node) == [rule("a", "AAA"), rule("b", "AAA")]


def test_reads_rules_written_by_previous_version(node):
    node.rules.write_text(f"# header\n{rule('massa', 'AAA', '01')}\n")
    node("vfd=BBB")
    assert rule_lines(node) == [rule("massa", "AAA", "01"), rule("vfd", "BBB")]


def test_remove(node):
    node("massa=AAA", "vfd=BBB")
    assert node("--remove", "massa").returncode == 0
    assert rule_lines(node) == [rule("vfd", "BBB")]
    assert node("--remove", "vfd").returncode == 0
    assert rule_lines(node) == []


def test_remove_unknown_changes_nothing(node):
    node("massa=AAA")
    result = node("--remove", "massa", "nope")
    assert result.returncode == 1
    assert rule_lines(node) == [rule("massa", "AAA")]


def test_replace(node):
    node("massa=AAA", "vfd=BBB")
    assert node("--replace", "clearcore=CCC").returncode == 0
    assert rule_lines(node) == [rule("clearcore", "CCC")]


@pytest.mark.parametrize("bad", ["massa", "=AAA", "massa=", "massa=AAA:", 'a"b=AAA', "../x=AAA"])
def test_invalid_argument_changes_nothing(node, bad):
    node("keep=AAA")
    for args in ([bad], ["good=BBB", bad], ["--replace", bad]):
        assert node(*args).returncode == 1
        assert rule_lines(node) == [rule("keep", "AAA")]


def test_list_shows_configured_aliases_and_devices(node):
    node("massa=ABC:00", "vfd=BBB")
    (node.dev / "ttyUSB0").touch()
    (node.dev / "massa").symlink_to("ttyUSB0")  # what udev would create
    out = node("--list").stdout
    target = (node.dev / "ttyUSB0").resolve()
    assert "ID_SERIAL_SHORT=ABC  ID_USB_INTERFACE_NUM=00  alias=massa" in out
    assert f"massa  =  ABC:00  ->  {target}" in out
    assert "vfd  =  BBB  ->  not present" in out


def test_list_with_nothing_configured(node):
    result = node("--list")
    assert result.returncode == 0
    assert "(none configured)" in result.stdout
    assert not node.rules.exists()
