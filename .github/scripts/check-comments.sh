#!/usr/bin/env bash
# Check the comment style rules. Semicolons are for Zig statements, not comment
# prose. Long inline `//` comments should use "we" instead of an imperative or
# a first-person singular/second-person pronoun. Short notes are exempt.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
status=0

# Commas, not semicolons, in comments.
if git grep -nE '//.*;' -- '*.zig'; then
    status=1
fi
if git grep -nE '^[[:space:]]*#.*;' -- '*.nix' '*.sh' '*.yml' '*.yaml' '*.zon'; then
    status=1
fi

# The imperative list is heuristic. A hit means the comment should probably
# start with "we", not that the wording is definitely wrong.
while IFS= read -r file; do
    awk -v file="$file" '
        function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
        function check_block() {
            if (!in_block) return
            in_block = 0
            txt = trim(block)
            block = ""
            if (txt == "") return
            words = split(txt, a, /[ \t]+/)
            if (words <= 5) return
            if (a[1] ~ /:$/) return
            first = tolower(a[1])
            if (first in imperative) {
                printf "%s:%d: use \"we\" instead of an imperative: %s\n", file, block_start, txt
                bad = 1
            }
            probe = txt
            gsub(/I\/O/, "IO", probe)
            if (probe ~ /(^|[^[:alnum:]_])(I|me|my|mine|you|your|yours)([^[:alnum:]_]|$)/) {
                printf "%s:%d: use \"we\", not first-person singular or second person: %s\n", file, block_start, txt
                bad = 1
            }
        }
        BEGIN {
            n = split("do let set publish preserve deliver connect prevent disable emulate probe build compile race wait arm force retire push cancel stop resolve open close send receive return keep use check add remove start finish complete release acquire read write allocate free reserve submit drain wake fill get reset clear mark call create destroy init deinit handle test verify ensure avoid run never", v, " ")
            for (i = 1; i <= n; i++) imperative[v[i]] = 1
        }
        {
            line = trim($0)
            if (line ~ /^\/\//) {
                if (line ~ /^\/\/[\/!]/) {
                    check_block()
                    next
                }
                body = line
                sub(/^\/\/ ?/, "", body)
                if (!in_block) {
                    in_block = 1
                    block_start = NR
                    block = body
                } else {
                    block = block " " body
                }
                next
            }
            check_block()
        }
        END {
            check_block()
            exit bad
        }
    ' "$file" || status=1
done < <(git ls-files '*.zig')

exit "$status"
