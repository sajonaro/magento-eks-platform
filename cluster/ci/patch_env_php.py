#!/usr/bin/env python3
"""
patch_env_php.py -- Patch Magento env.php with deployment-specific values.

Usage:
    python3 patch_env_php.py <path> <PLACEHOLDER>=<value> [...]

Replaces placeholder strings in env.php with real values using simple string
replacement. Each PLACEHOLDER=value argument replaces every occurrence of
the placeholder with the value.

Standard placeholders (KNOWN_PLACEHOLDERS below):
    DB_HOST, DB_USER, DB_NAME, DB_PASS, BASE_URL,
    REDIS_HOST, REDIS_PORT,
    RABBITMQ_HOST, RABBITMQ_USER, RABBITMQ_PASS

Validation (fails non-zero on any of these — silent partial substitution
caused a multi-hour outage where Magento served http://localhost/ for days):
    1. Every provided value must be non-empty (catches silent SSM lookup
       failures that would otherwise substitute "" into env.php).
    2. After substitution, no KNOWN_PLACEHOLDER may remain in the file
       (catches the case where the template was extended with a new
       placeholder but the caller wasn't updated to provide it — exactly
       what happened when Redis cache + AMQP were added to the template).

Example:
    python3 patch_env_php.py app/etc/env.php \\
        DB_HOST=rds.eu-central-1.rds.amazonaws.com \\
        DB_USER=admin DB_NAME=magento \\
        'DB_PASS=p@$$w0rd!' \\
        'BASE_URL=https://stg-magento-green.example.com/' \\
        REDIS_HOST=master.magento-redis.euc1.cache.amazonaws.com \\
        REDIS_PORT=6379 \\
        RABBITMQ_HOST=b-1234.mq.eu-central-1.amazonaws.com \\
        RABBITMQ_USER=mq_admin RABBITMQ_PASS=secret
"""

import sys

# Every placeholder the template MAY contain. After substitution, none of
# these may still appear in the output — if any do, the caller failed to
# provide a value and we exit non-zero so the deploy aborts.
KNOWN_PLACEHOLDERS = frozenset({
    "DB_HOST", "DB_USER", "DB_NAME", "DB_PASS",
    "BASE_URL",
    # Redis has no password — the ElastiCache cluster does not set auth_token,
    # so env.php's Redis backend entries omit the 'password' key entirely.
    "REDIS_HOST", "REDIS_PORT",
    "RABBITMQ_HOST", "RABBITMQ_USER", "RABBITMQ_PASS",
})


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 1

    path = argv[1]
    pairs = {}
    for arg in argv[2:]:
        if "=" not in arg:
            print(f"ERROR: argument '{arg}' is not of the form NAME=value")
            return 2
        k, v = arg.split("=", 1)
        pairs[k] = v

    # ── Validation 1: refuse empty values ────────────────────────────────────
    # An empty SSM Parameter.Value (or an unset shell variable in the caller)
    # would otherwise become a literal '' in env.php and Magento would happily
    # try to dial host="". Fail loudly instead.
    empty = sorted(k for k, v in pairs.items() if v == "")
    if empty:
        print(f"ERROR: empty value(s) provided for: {', '.join(empty)}")
        print("       Likely cause: an SSM lookup in the caller returned an empty string.")
        return 3

    with open(path) as f:
        content = f.read()

    for placeholder, value in pairs.items():
        if placeholder not in content:
            print(f"  [WARN] placeholder '{placeholder}' not found in template")
        content = content.replace(placeholder, value)

    # ── Validation 2: no known placeholder may remain ────────────────────────
    # Catches "template grew a new placeholder, caller didn't grow with it"
    # — the bug that made Magento run for weeks without a Redis cache backend.
    leftover = sorted(p for p in KNOWN_PLACEHOLDERS if p in content)
    if leftover:
        print(f"ERROR: unsubstituted placeholders remain in {path}: {', '.join(leftover)}")
        print("       The template contains placeholders the caller did not provide.")
        print("       Add them to the patch_env_php.py invocation in prepare-magento-deployment.sh,")
        print("       or remove them from cluster/configs/env.php.template.")
        return 4

    with open(path, "w") as f:
        f.write(content)

    # Print summary (redact secrets — anything containing 'pass' or 'key' or 'token').
    def is_secret(k):
        kl = k.lower()
        return "pass" in kl or "key" in kl or "token" in kl

    safe = {k: ("[redacted]" if is_secret(k) else v) for k, v in pairs.items()}
    print(f"✓ env.php patched: {' '.join(f'{k}={v}' for k, v in safe.items())}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
