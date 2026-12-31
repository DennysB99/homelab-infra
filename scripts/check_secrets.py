#!/usr/bin/env python3
"""Pre-commit check for secrets.yaml. Prints names and files, never values.

1. Every value in secrets.yaml must be encrypted.
2. No password, token or key from secrets.yaml may appear in another tracked file.
   Scanners can't spot a weak password, but this can. Needs SOPS_AGE_KEY.
"""
import base64
import os
import re
import subprocess
import sys

import yaml

CREDENTIAL = re.compile(r"pass|secret|token|key|license", re.I)
NOT_CREDENTIAL = re.compile(r"public_key|key_file|client_id$", re.I)


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True).stdout


def leaves(node, path=""):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from leaves(value, f"{path}.{key}" if path else str(key))
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from leaves(value, f"{path}[{i}]")
    elif node is not None and node != "":
        yield path, str(node)


def main():
    os.chdir(git("rev-parse", "--show-toplevel").decode().strip())
    staged = git("show", ":secrets.yaml")

    data = yaml.safe_load(staged)
    if "sops" not in data:
        print("secrets.yaml isn't encrypted. Encrypt it with: sops -e -i secrets.yaml")
        return 1
    data.pop("sops")
    plain = [name for name, value in leaves(data) if not value.startswith("ENC[")]
    if plain:
        print("Not encrypted in secrets.yaml: " + ", ".join(plain))
        return 1

    if not os.environ.get("SOPS_AGE_KEY"):
        print("Skipped: SOPS_AGE_KEY isn't set, so files weren't compared with the real secrets.")
        return 0
    result = subprocess.run(
        ["sops", "decrypt", "--input-type", "yaml", "--output-type", "yaml", "/dev/stdin"],
        input=staged, capture_output=True,
    )
    if result.returncode:
        print("sops couldn't decrypt secrets.yaml:\n" + result.stderr.decode())
        return 1

    secrets = {}
    for name, value in leaves(yaml.safe_load(result.stdout)):
        if len(value) >= 6 and CREDENTIAL.search(name) and not NOT_CREDENTIAL.search(name):
            secrets[name] = (value.encode(), base64.b64encode(value.encode()))

    found = 0
    for path in git("ls-files", "-z").decode().split("\0"):
        if not path or path == "secrets.yaml":
            continue
        content = git("show", f":{path}")
        for name, forms in secrets.items():
            if any(form in content for form in forms):
                print(f"{path} contains the value of {name}")
                found = 1
    return found


if __name__ == "__main__":
    sys.exit(main())
