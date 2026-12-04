import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
digest = sys.argv[2]
if not re.fullmatch(r"[0-9a-f]{64}", digest):
    raise SystemExit("bad digest")
text = path.read_text()
old_copy = "COPY --from=tools /opt/laputa/cpython/ /usr/\n"
anchor = "FROM base\n"
if text.count(old_copy) != 1 or text.count(anchor) != 1:
    raise SystemExit("unexpected builder Dockerfile layout")
stage = (
    f"FROM stuf148-packaged-cpython:{digest[:16]} AS packaged-python\n"
    "FROM base AS python\n"
    "COPY --from=packaged-python /cpython.tar.gz /tmp/cpython.tar.gz\n"
    "RUN set -eu; \\\n"
    f"    echo '{digest}  /tmp/cpython.tar.gz' | sha256sum -c -; \\\n"
    "    mkdir /tmp/cpython; tar -xzf /tmp/cpython.tar.gz -C /tmp/cpython; \\\n"
    "    set -- /tmp/cpython/*; [ \"$#\" -eq 1 ] && [ -d \"$1\" ]; \\\n"
    "    mkdir -p /opt/laputa; mv \"$1\" /opt/laputa/cpython; rm -rf /tmp/cpython /tmp/cpython.tar.gz\n"
)
text = text.replace(anchor, stage + anchor)
text = text.replace(old_copy, "COPY --from=python /opt/laputa/cpython/ /usr/\n")
path.write_text(text)
