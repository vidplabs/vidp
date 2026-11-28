# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Input: bundled VERSIONS.txt, then the release-specific source index.
FILENAME == ARGV[1] {
    if ($0 ~ /^#/ || !NF) next
    if (NF != 2 || ($1 in versions)) exit 1
    # Prefix versions so numeric-looking fields can only compare as strings.
    versions[$1] = "v:" $2
    count++
    next
}
{
    if (NF != 3 || !($1 in versions) || ("v:" $2) != versions[$1] || seen[$1]++ ||
        $3 !~ /^https:\/\/[^\/[:space:]<>]+\// || $3 ~ /[<>]/) exit 1
    printf "- %s %s: <%s>\n", $1, $2, $3
    matched++
}
END { if (!count || count != matched) exit 1 }
