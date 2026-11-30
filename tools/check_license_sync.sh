#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CANONICAL="$ROOT/LICENSE"
BUNDLED="$ROOT/NeiroApp/Resources/LICENSE.txt"

for FILE in "$CANONICAL" "$BUNDLED"; do
  [ -f "$FILE" ] || { echo "ERROR: missing licence copy: $FILE" >&2; exit 1; }
done

# Normalise line endings: the root file is LF, the resource copy may be CRLF.
if [ "$(tr -d '\r' <"$CANONICAL")" = "$(tr -d '\r' <"$BUNDLED")" ]; then
  echo 'Licence copies are identical: LICENSE == NeiroApp/Resources/LICENSE.txt'
  exit 0
fi

echo 'ERROR: the two licence copies have drifted apart:' >&2
echo '  LICENSE (repository root)' >&2
echo '  NeiroApp/Resources/LICENSE.txt (copy bundled in the app)' >&2
echo 'They must stay identical (ignoring CRLF line endings).' >&2
echo 'Re-sync them with: cp LICENSE NeiroApp/Resources/LICENSE.txt' >&2
exit 1
