#!/bin/bash
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

valid_release_version() {
    local pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
    [[ "$1" =~ $pattern ]]
}
