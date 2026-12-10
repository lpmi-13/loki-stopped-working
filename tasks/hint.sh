#!/bin/bash
# hintcheck for every verification task: print the hint the task's last run
# kept, if any. Always exits 0.
#   hint.sh <task>
source "$(dirname "$0")/_common.sh" >/dev/null 2>&1
show_hint "$1"
exit 0
