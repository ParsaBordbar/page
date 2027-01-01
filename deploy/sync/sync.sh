#!/usr/bin/env bash
# page mirror sync — populates WWW_DIR with everything page.raangi.ir links:
#   /            the static page from this repo
#   /python-docs/  official Python docs (browsable + tar.bz2 archives)
#   /rust-docs/    rust-docs (browsable + tar.gz archives)
#   /cargo/        sparse Cargo registry: top N crates + dependency closure
#
# Runs anywhere with bash (3.2+), curl, jq, tar, grep, find.
# Idempotent: re-running only fetches what is missing.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd)

# ---- configuration (override via environment / config.env) -------------
# NOTE: `${VAR-default}` (not `:-`) so an explicitly empty value in
# config.env disables a section instead of falling back to the default.
PUBLIC_URL=${PUBLIC_URL-https://page.raangi.ir}
PYTHON_MINORS=${PYTHON_MINORS-"3.15 3.14 3.13"}
RUST_BROWSE=${RUST_BROWSE-1.101.0}          # space-separated versions, or "stable"
RUST_ARCHIVE=${RUST_ARCHIVE-"1.100.0 1.99.0"}
RUST_TARGET=${RUST_TARGET-x86_64-unknown-linux-gnu}
CARGO_TOP_N=${CARGO_TOP_N-100}
# Cap on the dependency closure (walked breadth-first, so the top crates
# and their nearest deps are always mirrored first). Raise it to widen
# the set; 0 = unlimited.
CARGO_MAX_CRATES=${CARGO_MAX_CRATES-2000}
WWW_DIR=${WWW_DIR-$ROOT_DIR/deploy/www}
SRC_DIR=${SRC_DIR-$ROOT_DIR}
UA=${UA-"page-mirror-sync/1.0 (+https://page.raangi.ir)"}

# ---- upstreams -----------------------------------------------------------
PY_ARCHIVES=${PY_ARCHIVES:-https://docs.python.org}
RUST_DIST=${RUST_DIST:-https://static.rust-lang.org/dist}
CRATES_API=${CRATES_API:-https://crates.io/api/v1/crates}
CRATES_INDEX=${CRATES_INDEX:-https://index.crates.io}
CRATES_CDN=${CRATES_CDN:-https://static.crates.io/crates}

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# --retry-all-errors: retry transient DNS/connect failures too.
# --speed-*: abort stalled transfers; unattended runs must not hang forever.
fetch() {
  curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors \
        --connect-timeout 15 --speed-limit 1024 --speed-time 30 \
        -A "$UA" "$@"
}

# fetch_into URL DEST — atomic download (no half files on failure)
fetch_into() {
  local url=$1 dest=$2
  mkdir -p "$(dirname "$dest")"
  if fetch -o "$dest.part" "$url"; then
    mv "$dest.part" "$dest"
  else
    rm -f "$dest.part"
    return 1
  fi
}

human() { du -h "$1" 2>/dev/null | cut -f1; }

# ---- the page itself -----------------------------------------------------
sync_static() {
  log "page files: $SRC_DIR -> $WWW_DIR"
  local f
  for f in index.html robots.txt sitemap.xml; do
    if [ -f "$SRC_DIR/$f" ]; then
      cp "$SRC_DIR/$f" "$WWW_DIR/$f"
      echo "  $f"
    fi
  done
}

# ---- Python docs ---------------------------------------------------------
sync_python() {
  [ -n "$PYTHON_MINORS" ] || return 0
  log "Python docs: $PYTHON_MINORS"
  local minor file root
  mkdir -p "$WWW_DIR/python-docs/archives"
  for minor in $PYTHON_MINORS; do
    file="python-$minor-docs-html.tar.bz2"
    root="$WWW_DIR/python-docs/$minor"
    if [ ! -f "$root/index.html" ]; then
      log "  Python $minor: fetching $file"
      if fetch_into "$PY_ARCHIVES/$minor/archives/$file" \
                    "$WWW_DIR/python-docs/archives/$file"; then
        mkdir -p "$root"
        tar -xjf "$WWW_DIR/python-docs/archives/$file" \
            --strip-components=1 -C "$root"
        echo "  Python $minor: extracted"
      else
        warn "Python $minor archive unavailable — skipping"
      fi
    else
      echo "  Python $minor: already present"
      [ -f "$WWW_DIR/python-docs/archives/$file" ] || \
        fetch_into "$PY_ARCHIVES/$minor/archives/$file" \
                   "$WWW_DIR/python-docs/archives/$file" \
                   || warn "Python $minor archive unavailable"
    fi
  done
}

# ---- Rust docs -----------------------------------------------------------
# rust-docs tarballs live in dated dist dirs; channel-rust-<ver>.toml
# resolves the exact URL for a version + target.
rust_doc_url() { # VERSION -> prints tarball URL
  local v=$1 toml url
  toml=$(fetch "$RUST_DIST/channel-rust-$v.toml") || return 1
  url=$(printf '%s\n' "$toml" \
        | grep -A8 "\[pkg.rust-docs.target.$RUST_TARGET\]" \
        | grep -m1 '^url' | cut -d'"' -f2)
  [ -n "$url" ] && printf '%s\n' "$url"
}

rust_stable_version() {
  fetch "$RUST_DIST/channel-rust-stable.toml" \
    | grep -A2 '^\[pkg.rust-docs\]' | grep -m1 '^version' \
    | cut -d'"' -f2 | awk '{print $1}'
}

RUST_BROWSE_RESOLVED=""

# Browsable docs sit at a fixed depth inside the tarball. Find that depth
# so the version dir root IS the docs root. Handles the per-target
# component layout (<top>/rust-docs/share/doc/rust[/html]/) and the plain
# rust-docs/doc/ layout of versioned tarballs.
docs_strip() { # tarball -> number of path components to strip
  local t=$1 entry
  entry=$(tar -tzf "$t" | grep -m1 '/share/doc/rust/html/')
  if [ -n "$entry" ]; then
    printf '%s\n' "${entry%%/html/*}/html" | awk -F/ '{print NF}'; return
  fi
  entry=$(tar -tzf "$t" | grep -m1 '/share/doc/rust/')
  if [ -n "$entry" ]; then
    printf '%s\n' "${entry%%/rust/*}/rust" | awk -F/ '{print NF}'; return
  fi
  entry=$(tar -tzf "$t" | grep -m1 '/doc/')
  if [ -n "$entry" ]; then
    printf '%s\n' "${entry%%/doc/*}/doc" | awk -F/ '{print NF}'; return
  fi
  echo 1
}

sync_rust() {
  [ -n "${RUST_BROWSE}${RUST_ARCHIVE}" ] || return 0
  local browse=$RUST_BROWSE
  if [ "$browse" = "stable" ]; then
    browse=$(rust_stable_version) || die "cannot resolve current stable Rust"
  fi
  RUST_BROWSE_RESOLVED=$browse
  log "Rust docs: browse=[$browse] archive=[$RUST_ARCHIVE] target=$RUST_TARGET"

  local v url file root
  mkdir -p "$WWW_DIR/rust-docs/archives"

  for v in $browse; do
    root="$WWW_DIR/rust-docs/$v"
    file="$WWW_DIR/rust-docs/archives/rust-docs-$v-$RUST_TARGET.tar.gz"
    if [ ! -f "$root/index.html" ]; then
      if [ ! -f "$file" ]; then
        url=$(rust_doc_url "$v") || { warn "no rust-docs $v for $RUST_TARGET"; continue; }
        log "  Rust $v: downloading $(basename "$url")"
        fetch_into "$url" "$file" || { warn "rust-docs $v download failed"; continue; }
      fi
      rm -rf "$root"          # clean re-extract, no stale layouts
      mkdir -p "$root"
      local strip
      strip=$(docs_strip "$file")
      tar -xzf "$file" --strip-components="$strip" -C "$root"
      echo "  Rust $v: extracted (strip $strip)"
    else
      echo "  Rust $v: already present"
      if [ ! -f "$file" ]; then
        url=$(rust_doc_url "$v") || { warn "no rust-docs $v for $RUST_TARGET"; continue; }
        fetch_into "$url" "$file" || warn "rust-docs $v archive download failed"
      fi
    fi
  done

  for v in $RUST_ARCHIVE; do
    file="$WWW_DIR/rust-docs/archives/rust-docs-$v-$RUST_TARGET.tar.gz"
    if [ ! -f "$file" ]; then
      url=$(rust_doc_url "$v") || { warn "no rust-docs $v for $RUST_TARGET"; continue; }
      log "  Rust $v archive: $(basename "$url")"
      fetch_into "$url" "$file" || warn "rust-docs $v archive download failed"
    else
      echo "  Rust $v archive: already present"
    fi
  done
}

# ---- Cargo sparse registry ----------------------------------------------
# Mirrors the sparse index entries for the top CARGO_TOP_N crates (by
# all-time downloads) plus their runtime/build dependency closure, and
# the latest stable .crate file of every crate in that set.
index_path() { # crate name -> sparse index path
  local n=$1 len=${#1}
  if [ "$len" -ge 4 ]; then printf '%s/%s/%s\n' "${n:0:2}" "${n:2:2}" "$n"
  elif [ "$len" -eq 3 ]; then printf '3/%s/%s\n' "${n:0:1}" "$n"
  elif [ "$len" -eq 2 ]; then printf '2/%s\n' "$n"
  else printf '1/%s\n' "$n"
  fi
}
export -f index_path   # used by the parallel closure workers

sync_cargo() {
  log "Cargo mirror: top $CARGO_TOP_N crates + dependency closure"
  local idx=$WWW_DIR/cargo/index crates=$WWW_DIR/cargo/crates
  local work
  work=$(mktemp -d)
  mkdir -p "$idx" "$crates" "$work/index"

  # crates.io serves at most 100 crates per page
  local page pages=$(( (CARGO_TOP_N + 99) / 100 ))
  : > "$work/queue"
  for page in $(seq 1 "$pages"); do
    log "  fetching top list from crates.io (page $page/$pages)"
    fetch "$CRATES_API?sort=downloads&per_page=100&page=$page" \
      | jq -r '.crates[].name' >> "$work/queue" \
      || die "crates.io API failed (page $page)"
  done
  head -n "$CARGO_TOP_N" "$work/queue" > "$work/queue.top"
  mv "$work/queue.top" "$work/queue"
  [ -s "$work/queue" ] || die "crates.io API returned no crates"
  : > "$work/seen"
  : > "$work/versions"

  # Phase A: wave-parallel BFS over the dependency closure. Each wave
  # fetches the sparse index entries of all newly discovered crates
  # concurrently, records the version to mirror, and queues that
  # version's runtime+build deps for the next wave.
  local wave=$work/wave depth=0 total=0 capped=0
  cp "$work/queue" "$wave"
  rm -rf "$work/out"; mkdir -p "$work/out"

  while [ -s "$wave" ] && [ "$depth" -lt 50 ]; do
    depth=$((depth + 1))
    # new names = wave minus already-processed
    sort -u "$wave" > "$work/wave.s"
    if [ -s "$work/seen" ]; then sort "$work/seen" > "$work/seen.s"
    else : > "$work/seen.s"; fi
    comm -23 "$work/wave.s" "$work/seen.s" > "$work/todo"
    [ -s "$work/todo" ] || break
    if [ "$CARGO_MAX_CRATES" -gt 0 ] && [ "$total" -ge "$CARGO_MAX_CRATES" ]; then
      capped=1
      break
    fi
    if [ "$CARGO_MAX_CRATES" -gt 0 ] \
       && [ $((total + $(wc -l < "$work/todo" | tr -d ' '))) -gt "$CARGO_MAX_CRATES" ]; then
      head -n $((CARGO_MAX_CRATES - total)) "$work/todo" > "$work/todo.cap"
      mv "$work/todo.cap" "$work/todo"
      capped=1
    fi
    cat "$work/todo" >> "$work/seen"
    total=$((total + $(wc -l < "$work/todo" | tr -d ' ')))
    log "  closure wave $depth: $(wc -l < "$work/todo" | tr -d ' ') crates ($total walked)"

    IDXWORK=$work/index OUT=$work/out CRATES_INDEX=$CRATES_INDEX UA=$UA \
    xargs -P 8 -n 1 bash -c '
      name=$1
      path=$(index_path "$name")
      ipath=$IDXWORK/$path
      mkdir -p "$(dirname "$ipath")"
      if ! curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors \
                --connect-timeout 15 --speed-limit 1024 --speed-time 30 \
                -A "$UA" -o "$ipath" "$CRATES_INDEX/$path"; then
        rm -f "$ipath"
        echo "warning: no index entry for $name" >&2
        exit 0
      fi
      latest=$(jq -r "select((.yanked // false) | not) | .vers" "$ipath" \
               | grep -v -- - | sort -t. -k1,1n -k2,2n -k3,3n | tail -n1)
      [ -n "$latest" ] || \
        latest=$(jq -r "select((.yanked // false) | not) | .vers" "$ipath" | tail -n1)
      [ -n "$latest" ] || exit 0
      printf "%s %s\n" "$name" "$latest" > "$OUT/$name.vers"
      jq -r --arg v "$latest" \
        "select(.vers == \$v) | .deps[]?
         | select(.kind == null or .kind == \"normal\" or .kind == \"build\")
         | (.package // .name)" "$ipath" > "$OUT/$name.deps"
    ' _ < "$work/todo" || warn "closure wave $depth had failures"

    # collect: versions to mirror + dep names for the next wave
    find "$work/out" -type f -name '*.vers' -exec cat {} + >> "$work/versions" || true
    : > "$wave"
    find "$work/out" -type f -name '*.deps' -exec cat {} + >> "$wave" || true
    rm -rf "$work/out"; mkdir -p "$work/out"
  done
  if [ "$capped" -eq 1 ]; then
    warn "closure cap reached (CARGO_MAX_CRATES=$CARGO_MAX_CRATES) — crates beyond the cap were not walked"
  fi
  echo "  closure: $total crates walked, $(wc -l < "$work/versions" | tr -d ' ') to mirror"

  # Phase B: download the .crate files, 8 at a time.
  while read -r name latest; do
    [ -s "$crates/$name-$latest.crate" ] && continue
    printf '%s %s\n' "$name" "$latest"
  done < "$work/versions" > "$work/todo"
  if [ -s "$work/todo" ]; then
    log "  downloading $(wc -l < "$work/todo" | tr -d ' ') crate files"
    CRATES_DIR=$crates CRATES_CDN=$CRATES_CDN UA=$UA \
    xargs -P 8 -n 2 bash -c '
      name=$1 vers=$2
      dest=$CRATES_DIR/$name-$vers.crate
      if curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors \
               --connect-timeout 15 --speed-limit 1024 --speed-time 30 \
               --max-time 300 \
               -A "$UA" -o "$dest.part" "$CRATES_CDN/$name/$name-$vers.crate"; then
        mv "$dest.part" "$dest"
        echo "  $name-$vers"
      else
        rm -f "$dest.part"
        echo "warning: crate download failed: $name-$vers" >&2
      fi' _ < "$work/todo" || warn "some crate downloads failed"
  else
    echo "  all crate files already present"
  fi

  # publish: index entries (extension-less sparse files) + registry config
  printf '{"dl":"%s/cargo/crates/{crate}"}\n' "${PUBLIC_URL%/}" > "$idx/config.json"
  while IFS= read -r f; do
    path=${f#"$work/index"/}
    mkdir -p "$idx/$(dirname "$path")"
    cp "$f" "$idx/$path"
  done < <(find "$work/index" -type f)
  rm -rf "$work"

  echo "  index entries: $(find "$idx" -type f ! -name config.json | wc -l | tr -d ' '), crate files: $(find "$crates" -type f | wc -l | tr -d ' ')"
}

# ---- landing pages -------------------------------------------------------
page_style() {
  cat <<'EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body{margin:0;background:#faf8f2;color:#171717;font:17px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",Helvetica,Arial,sans-serif}
main{max-width:660px;margin:0 auto;padding:52px 22px 60px}
h1{font-size:42px;font-weight:400;letter-spacing:-.04em;margin:0 0 6px}
p{color:#6b655d}
ul{list-style:none;padding:0;border-top:1px solid rgba(23,23,23,.16)}
li{padding:12px 0;border-bottom:1px solid rgba(23,23,23,.16)}
li small{color:#6b655d;margin-left:8px}
a{color:#bf3523}
pre{border-left:2px solid #bf3523;background:rgba(23,23,23,.045);padding:12px 14px;overflow-x:auto;font:13.5px/1.6 ui-monospace,Menlo,Consolas,monospace}
code{font-family:ui-monospace,Menlo,Consolas,monospace}
.back{font-size:14px}
</style>
</head>
<body>
<main>
EOF
}

page_foot() {
  printf '<p class="back"><a href="/">&larr; back to the index</a></p>\n</main>\n</body>\n</html>\n'
}

write_landing_pages() {
  log "landing pages"
  local out m v

  # /python-docs/
  out="$WWW_DIR/python-docs/index.html"
  { page_style
    cat <<EOF
<h1>Python docs</h1>
<p>Local copies of the official Python documentation, kept in sync from docs.python.org.</p>
<ul>
EOF
    for m in $PYTHON_MINORS; do
      [ -f "$WWW_DIR/python-docs/$m/index.html" ] || continue
      printf '<li><a href="%s/">Python %s</a> — browse' "$m" "$m"
      if [ -f "$WWW_DIR/python-docs/archives/python-$m-docs-html.tar.bz2" ]; then
        printf ' &middot; <a href="archives/python-%s-docs-html.tar.bz2">archive</a> <small>%s</small>' \
          "$m" "$(human "$WWW_DIR/python-docs/archives/python-$m-docs-html.tar.bz2")"
      fi
      printf '</li>\n'
    done
    cat <<'EOF'
</ul>
EOF
    page_foot
  } > "$out"
  echo "  python-docs/index.html"

  # /rust-docs/
  out="$WWW_DIR/rust-docs/index.html"
  { page_style
    cat <<EOF
<h1>Rust docs</h1>
<p>Local copies of the rust-docs component, kept in sync from static.rust-lang.org.</p>
<ul>
EOF
    for v in $RUST_BROWSE_RESOLVED $RUST_ARCHIVE; do
      if [ -f "$WWW_DIR/rust-docs/$v/index.html" ]; then
        printf '<li><a href="%s/">Rust %s</a> — browse' "$v" "$v"
      elif [ -f "$WWW_DIR/rust-docs/archives/rust-docs-$v-$RUST_TARGET.tar.gz" ]; then
        printf '<li>Rust %s' "$v"
      else
        continue
      fi
      if [ -f "$WWW_DIR/rust-docs/archives/rust-docs-$v-$RUST_TARGET.tar.gz" ]; then
        printf ' &middot; <a href="archives/rust-docs-%s-%s.tar.gz">archive</a> <small>%s</small>' \
          "$v" "$RUST_TARGET" \
          "$(human "$WWW_DIR/rust-docs/archives/rust-docs-$v-$RUST_TARGET.tar.gz")"
      fi
      printf '</li>\n'
    done
    cat <<'EOF'
</ul>
EOF
    page_foot
  } > "$out"
  echo "  rust-docs/index.html"

  # /cargo/
  out="$WWW_DIR/cargo/index.html"
  { page_style
    cat <<EOF
<h1>Cargo mirror</h1>
<p>A sparse Cargo registry serving the top $CARGO_TOP_N crates (by all-time downloads, latest stable release) and their dependency closure$( [ "$CARGO_MAX_CRATES" -gt 0 ] && printf -- " — capped at %s crates" "$CARGO_MAX_CRATES"), mirrored from crates.io.</p>
<p>Point Cargo at it by adding this to <code>~/.cargo/config.toml</code> (or <code>.cargo/config.toml</code> in a project):</p>
<pre><code>[source.crates-io]
replace-with = "mirror"

[source.mirror]
registry = "sparse+${PUBLIC_URL%/}/cargo/index/"</code></pre>
<p>Undo it by deleting those lines. Only mirrored crates resolve here &mdash; anything outside the set returns 404, so remove the override before building projects that need other crates. The registry must be reached over HTTPS with a valid certificate, which this host has.</p>
EOF
    page_foot
  } > "$out"
  echo "  cargo/index.html"
}

# ---- run -----------------------------------------------------------------
mkdir -p "$WWW_DIR"
sync_static
sync_python
sync_rust
sync_cargo
write_landing_pages
log "done -> $WWW_DIR"
