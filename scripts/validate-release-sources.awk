# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Source links use a public DNS hostname, optionally with a decimal port.
function valid_source_url(url,    rest, slash, authority, endpoint, host, port, labels, n, i) {
    if (url !~ /^https:\/\// || url ~ /[[:cntrl:]<>\\]/) return 0
    rest = substr(url, 9)
    slash = index(rest, "/")
    if (slash < 2) return 0
    authority = substr(rest, 1, slash - 1)
    n = split(authority, endpoint, ":")
    if (n > 2) return 0
    if (n == 2) {
        port = endpoint[2]
        if (port !~ /^[0-9]+$/ || port + 0 < 1 || port + 0 > 65535) return 0
    }
    host = endpoint[1]
    sub(/\.$/, "", host)
    if (length(host) > 253) return 0
    n = split(host, labels, /[.]/)
    if (n < 2 || labels[n] !~ /[A-Za-z]/) return 0
    for (i = 1; i <= n; i++) {
        if (length(labels[i]) > 63 ||
            labels[i] !~ /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/) return 0
    }
    return 1
}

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
        !valid_source_url($3)) exit 1
    printf "- %s %s: <%s>\n", $1, $2, $3
    matched++
}
END { if (!count || count != matched) exit 1 }
