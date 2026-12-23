# shellcheck shell=sh
# What check-pins and update-pins share. They read this file; it runs nothing.
#
# MIT License. Copyright (c) FOG Project.

spec=$(cd "$(dirname "$0")/.." && pwd)
provenance=$spec/openapi/PROVENANCE.json

# One value from PROVENANCE.json; "documents" prints one line per document.
field() {
    php -r '
        $p = json_decode(file_get_contents($argv[1]), true);
        if ("documents" === $argv[2]) {
            foreach ($p["documents"] as $d) {
                echo $d["api"], " ", $d["file"], " ", $d["sha256"], "\n";
            }
        } else {
            echo $p[$argv[2]], "\n";
        }
    ' "$provenance" "$1"
}

# The clone or URL of the first argument, or the repo of PROVENANCE.json.
fogproject() {
    if [ -d "${1:-}" ]; then
        (cd "$1" && pwd)
    else
        echo "${1:-$(field repo)}"
    fi
}

# An empty folder in $work, which goes away at the end, and the list of the
# documents in $work/documents.
start() {
    mkdir -p "$spec/build"
    work=$(mktemp -d "$spec/build/pins.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    field documents > "$work/documents"
    if [ ! -s "$work/documents" ]; then
        echo "FAIL: PROVENANCE.json lists no document"
        exit 1
    fi
}

# dump <api> <version> <file>: writes one document of the checkout in $work/src.
dump() {
    php "$spec/tools/dump-openapi.php" --web "$work/src/packages/web" \
        --api "$1" --version "$2" --out "$3" </dev/null 2>"$work/log" \
        || { cat "$work/log" >&2; return 1; }
}
