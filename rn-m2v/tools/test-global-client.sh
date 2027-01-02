#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /tmp/rn-global.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
python3 -I - "$work" <<'PY'
import runpy, sys
from pathlib import Path
root = Path(sys.argv[1])
header = runpy.run_path('tools/video_policy.py')['header']
(root/'rednavi-deny').write_text("  Discord Helper # disabled\r\n測試程式\n", encoding="utf-8")
(root/'rednavi-on').write_text("Unlisted Application\nDiscord Helper\n! Discord Helper\n")
profile = header(root)
assert not any(name in profile for name in ('Discord', '測試程式', 'Unlisted Application'))
(root/'profile.h').write_text(profile, encoding='ascii')
PY
clang -Wall -Wextra -Werror -fobjc-arc -framework Foundation -include "$work/profile.h" \
    tests/global_client.m -o "$work/test"
"$work/test" "$work"
