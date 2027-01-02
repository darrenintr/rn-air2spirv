"""Check test workspace ownership without running Cargo or loading a driver."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

HELPER = Path(__file__).resolve().parents[1] / "tools/test-workdir.sh"


def run(parent, command, *, keep=False, status=0, reports=True):
    script = """
        set -euo pipefail
        source "$1"
        rn_test_workspace 'shared target' host "$2"
        printf '%s\\n' "$rn_test_dir"
        ln -s "$PWD/shared target/host.previous" "$work/sibling"
        touch "$work/probe"
    """
    result = subprocess.run(
        ["bash", "-c", script + command, "test", str(HELPER), "reports" if reports else ""],
        cwd=parent, capture_output=True, text=True,
        env={**os.environ, "RN_M2V_KEEP_TEST_ARTIFACTS": str(int(keep))},
    )
    assert result.returncode == status, result
    path = Path(result.stdout.strip())
    assert path.parent == parent / "shared target" and path.name.startswith("host.")
    return path


with TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    sibling = root / "shared target/host.previous"
    sibling.mkdir(parents=True)
    (sibling / "report").write_text("untouched")
    assert not run(root, "true", reports=False).exists()
    assert not run(root, "exit 7", status=7).exists()
    assert not run(root, 'kill -TERM "$$"', status=143).exists()
    for code in (0, 9):
        output = run(root, 'touch "$rn_test_dir/result.log"; exit ' + str(code), status=code)
        assert list(output.iterdir()) == [output / "result.log"]
    kept = run(root, "false", keep=True, status=1)
    assert (kept / "probe").exists()
    built = run(root, "rn_test_finish_build --build-only; exit 1", reports=False)
    assert (built / "probe").exists()
    assert not run(root, "rn_test_finish_build --rx7600", reports=False).exists()
    assert (sibling / "report").read_text() == "untouched"
