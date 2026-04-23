#!/usr/bin/env python3
"""
strip_sql_definers.py — Make a mysqldump importable on AWS RDS.

Usage:
    python3 strip_sql_definers.py <path>

Modifies the file in-place.

═══════════════════════════════════════════════════════════════════════════════
WHY THIS IS NEEDED
═══════════════════════════════════════════════════════════════════════════════

AWS RDS imposes several restrictions compared to a self-hosted MySQL server:

  1. No SUPER privilege
     The master user has broad but not unrestricted access.  Statements that
     require SUPER will fail.

  2. Binary logging is always enabled
     `log_bin = ON` on all RDS instances.  Combined with the SUPER restriction
     this blocks stored-object creation unless DEFINER is the current user or
     the session flag is set — but that flag itself requires GLOBAL scope which
     is also restricted.

  3. `log_bin_trust_function_creators` is GLOBAL-only on some RDS versions
     `SET SESSION log_bin_trust_function_creators=1` raises:
       ERROR 1229 (HY000): Variable 'log_bin_trust_function_creators' is a
       GLOBAL variable and should be set with SET GLOBAL
     GLOBAL requires SUPER, which is not available.

  4. GTID management statements in dumps from GTID-enabled servers
     Lines like `SET @@SESSION.GTID_NEXT = '...'` or
     `SET @@GLOBAL.GTID_PURGED += '...'` cause import failures on RDS
     instances with different GTID topology.

═══════════════════════════════════════════════════════════════════════════════
WHAT THIS SCRIPT DOES (three passes)
═══════════════════════════════════════════════════════════════════════════════

Pass 1 — strip DEFINER sub-blocks:
  Pattern:  /*!<version> DEFINER=`user`@`host`*/
  Example:  /*!50017 DEFINER=`magento`@`%`*/
  Action:   replaced with empty string inside the same line

Pass 2 — strip entire DELIMITER ;; … DELIMITER ; blocks:
  mysqldump wraps stored routines (triggers, procedures, functions) between
  DELIMITER ;; and DELIMITER ;.  RDS cannot import these without SUPER or
  the trust flag.  Magento's setup:upgrade recreates all required triggers
  after import, so removing them here is safe.

  Example block that is removed in its entirety:

    DELIMITER ;;
    /*!50003 CREATE*/ /*!50003 TRIGGER `trg_foo` AFTER INSERT ...
    BEGIN
      ...
    END */;;
    DELIMITER ;

Pass 3 — strip problematic SET statements (per-line):
  Removed patterns (case-insensitive):
    SET @@SESSION.GTID_NEXT = ...
    SET @@GLOBAL.GTID_PURGED ...
    SET @MYSQLDUMP_TEMP_LOG_BIN = ...
    SET SESSION log_bin_trust_function_creators = ...  (in case it was prepended)

═══════════════════════════════════════════════════════════════════════════════
WHAT IS NOT CHANGED
═══════════════════════════════════════════════════════════════════════════════

All other SQL (CREATE TABLE, INSERT, ALTER TABLE, indexes, foreign keys,
character set declarations, etc.) is left completely intact.  Only the
specific constructs listed above are removed.
"""

import re
import sys

# ── Regex patterns ────────────────────────────────────────────────────────────

# Pass 1: inline DEFINER sub-block inside a conditional comment.
#
# Two forms appear in mysqldump output:
#
#   Trigger form (DEFINER immediately before */):
#     /*!50017 DEFINER=`magento`@`%`*/
#
#   View form (DEFINER followed by SQL SECURITY clause before */):
#     /*!50013 DEFINER=`magento`@`%` SQL SECURITY INVOKER */
#
# The .*? handles any optional extra content (e.g. SQL SECURITY INVOKER)
# between the host backtick and the closing */.  No re.DOTALL so it
# never crosses line boundaries.
DEFINER_RE = re.compile(r"/\*!\d+ DEFINER=`[^`]+`@`[^`]+`.*?\*/")

# Pass 3: full lines that start with a problematic SET statement.
# We match the start of the trimmed line so leading whitespace is ignored.
#
# Covered cases:
#   SET @@SESSION.GTID_NEXT = 'uuid:n'        (from GTID-mode dumps)
#   SET @@GLOBAL.GTID_PURGED = ...            (from GTID-mode dumps)
#   SET @MYSQLDUMP_TEMP_LOG_BIN = ...         (from --set-gtid-purged dumps)
#   SET SESSION log_bin_trust_function_creators = 1   (added by older versions of
#                                                      this script — remove if present)
BAD_SET_RE = re.compile(
    r"^\s*SET\s+("
    r"@@SESSION\.GTID_NEXT\b"
    r"|@@GLOBAL\.GTID_PURGED\b"
    r"|@MYSQLDUMP_TEMP_LOG_BIN\b"
    r"|SESSION\s+log_bin_trust_function_creators\b"
    r")",
    re.IGNORECASE,
)


# ── Core logic ────────────────────────────────────────────────────────────────


def strip_dump_for_rds(path: str) -> dict:
    """Remove all RDS-incompatible constructs from the SQL dump at *path*.

    Performs three passes:
      1. Strip DEFINER sub-blocks inline (regex substitution per character run)
      2. Drop entire DELIMITER ;; ... DELIMITER ; blocks (stored routines)
      3. Drop lines that contain problematic SET statements

    Returns a dict with counts:
      {'definers': int, 'delimiter_blocks': int, 'bad_sets': int}

    Example — a typical Magento dump section before and after:

      Before:
        /*!50003 CREATE*/ /*!50017 DEFINER=`magento`@`%`*/  /*!50003 TRIGGER
          `trg_catalog_category_entity_after_insert` AFTER INSERT ...
        END */;;

      After (entire DELIMITER block removed):
        (nothing — the block is dropped entirely)
    """
    with open(path) as fh:
        lines = fh.readlines()

    out_lines = []
    counts = {"definers": 0, "delimiter_blocks": 0, "bad_sets": 0}

    # Pass 2 state: are we inside a DELIMITER ;; block?
    in_delimiter_block = False
    block_lines = []

    for raw_line in lines:
        stripped = raw_line.rstrip("\n")

        # ── Pass 2: DELIMITER ;; block detection ──────────────────────────────
        if stripped.strip() == "DELIMITER ;;":
            # Start of a stored-routine block — begin collecting
            in_delimiter_block = True
            block_lines = []
            continue  # do not emit the DELIMITER ;; line

        if in_delimiter_block:
            if stripped.strip() == "DELIMITER ;":
                # End of block — discard it entirely
                counts["delimiter_blocks"] += 1
                in_delimiter_block = False
                block_lines = []
            else:
                block_lines.append(stripped)
            continue  # never emit lines inside a DELIMITER block

        # ── Pass 3: problematic SET statements ────────────────────────────────
        if BAD_SET_RE.match(stripped):
            counts["bad_sets"] += 1
            continue

        # ── Pass 1: inline DEFINER sub-blocks ─────────────────────────────────
        new_line, n = DEFINER_RE.subn("", raw_line)
        counts["definers"] += n

        out_lines.append(new_line)

    with open(path, "w") as fh:
        fh.writelines(out_lines)

    return counts


# ── CLI entry point ───────────────────────────────────────────────────────────

if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(1)

    result = strip_dump_for_rds(sys.argv[1])
    print(
        f"✓ RDS-compat pass complete — "
        f"DEFINER blocks removed: {result['definers']}, "
        f"stored-routine blocks removed: {result['delimiter_blocks']}, "
        f"bad SET statements removed: {result['bad_sets']}"
    )
