#!/bin/bash
# Tests the chat against the real DeepSeek with made-up data. The key is typed here, hidden, and is not saved.
cd "$(dirname "$0")" || exit 1
read -r -s -p "Klucz DeepSeek (nie będzie widoczny): " DEEPSEEK_API_KEY; echo
export DEEPSEEK_API_KEY
RESULT="${TMPDIR:-/tmp}/deepseek-test.txt"
swift test --filter LiveDeepSeekTests 2>&1 | tee "$RESULT"
echo "Wynik zapisany w: $RESULT"
