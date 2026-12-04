#!/bin/sh
set -eu
echo "python3=$(command -v python3) -> $(readlink -f "$(command -v python3)")"
python3 - <<'PY'
import hashlib, ssl, sys, sysconfig
print("version", sys.version.replace("\n", " "))
print("executable", sys.executable, "prefix", sys.prefix)
print("ssl", ssl.OPENSSL_VERSION, ssl.__file__)
print("hashlib.sha256", hashlib.sha256().__class__.__module__, type(hashlib.sha256()).__qualname__)
print("LIBDIR", sysconfig.get_config_var("LIBDIR"))
PY
cd /usr
sha256sum bin/python3.15 lib/libpython3.15.so.1.0 lib/python3.15/rtls/_rustls.abi3.so lib/python3.15/lib-dynload/_hashlib_graviola.abi3.so lib/python3.15/ssl.py lib/python3.15/hashlib.py
