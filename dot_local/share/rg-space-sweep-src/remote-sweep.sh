SCRIPT_VERSION='space-sweep-remote-v1'

narrow_roots_to_projects() {
  # When ROOTS is exactly $HOME (or empty fallback), prefer code-ish subdirs for speed.
  local -a preferred=()
  local name candidate
  for name in Git git src code Code projects Projects work Work dev Dev repos Repos workspace Workspace lab Lab wt var/scratch build; do
    candidate="$HOME_DIR/$name"
    [[ -d "$candidate" ]] && preferred+=("$candidate")
  done
  [[ -d "$HOME_DIR/.local/share" ]] && preferred+=("$HOME_DIR/.local/share")
  if ((${#preferred[@]} > 0)) && ((${#ROOTS[@]} == 1)) && [[ "${ROOTS[0]}" == "$HOME_DIR" ]]; then
    ROOTS=("${preferred[@]}")
  fi
}

CANDIDATES="$(mktemp)"
SIZES="$(mktemp)"
SORTED="$(mktemp)"
trap 'for temporary in "$CANDIDATES" "$SIZES" "$SORTED"; do unlink -- "$temporary"; done' EXIT

format_bytes() {
  awk -v bytes="$1" 'BEGIN { printf "%6.1fG", bytes / 1024 / 1024 / 1024 }'
}

json_escape() {
  sed 's/\\/\\\\/g; s/"/\\"/g; s/	/\\t/g' <<<"$1"
}

json_bool() {
  if [[ "${1:-0}" == "1" ]]; then
    printf 'true'
  else
    printf 'false'
  fi
}

display_path() {
  local path="$1"
  if [[ "$path" == "$HOME_DIR" ]]; then
    printf '~\n'
  elif [[ "$path" == "$HOME_DIR/"* ]]; then
    printf '~/%s\n' "${path#"$HOME_DIR"/}"
  else
    printf '%s\n' "$path"
  fi
}

path_is_under_roots() {
  local path="$1"
  local root
  for root in "${ROOTS[@]}"; do
    [[ "$path" == "$root" || "$path" == "$root/"* ]] && return 0
  done
  return 1
}

path_is_excluded() {
  local path="$1"
  local excluded
  for excluded in "${EXCLUDE_PATHS[@]}" "${PRUNE_PATHS[@]}"; do
    [[ -n "$excluded" ]] || continue
    [[ "$path" == "$excluded" || "$path" == "$excluded/"* || "$excluded" == "$path/"* ]] && return 0
  done
  return 1
}

add_candidate() {
  local category="$1"
  local path="$2"
  [[ -d "$path" ]] || return 0
  path_is_under_roots "$path" || return 0
  path_is_excluded "$path" && return 0
  printf '%s\t%s\n' "$category" "$path" >> "$CANDIDATES"
}

find_dirs_in_root() {
  local root="$1"
  shift
  local prune_args=()
  local prune
  for prune in "${PRUNE_PATHS[@]}" "${EXCLUDE_PATHS[@]}"; do
    [[ -n "${prune:-}" ]] || continue
    prune_args+=(-o -path "$prune")
  done
  find "$root" -xdev \
    \( -path "$HOME_DIR/.cache" \
    -o -path "$HOME_DIR/.cargo" \
    -o -path "$HOME_DIR/.local/share/containers" \
    -o -path "$HOME_DIR/.local/share/Trash" \
    -o -name .git \
    -o -name .direnv \
    -o -name .pixi \
    -o -name .nox \
    -o -name __pycache__ \
    "${prune_args[@]}" \) -prune \
    -o -type d "$@" -prune -print 2>/dev/null || true
}

find_dirs() {
  local root
  for root in "${ROOTS[@]}"; do
    [[ -d "$root" ]] || continue
    find_dirs_in_root "$root" "$@"
  done
}

find_named() {
  find_dirs -name "$1"
}

find_path() {
  find_dirs -path "$1"
}

find_named_any() {
  # One walk for all requested directory names (OR).
  local names=("$@")
  [[ ${#names[@]} -gt 0 ]] || return 0
  local root name_args=() name
  for name in "${names[@]}"; do
    if [[ ${#name_args[@]} -eq 0 ]]; then
      name_args=(-name "$name")
    else
      name_args+=(-o -name "$name")
    fi
  done
  for root in "${ROOTS[@]}"; do
    [[ -d "$root" ]] || continue
    find_dirs_in_root "$root" \( "${name_args[@]}" \)
  done
}

has_cargo_parent() {
  local path="$1"
  local parent
  parent="$(dirname "$path")"
  [[ -f "$parent/Cargo.toml" || -f "$parent/Cargo.lock" ]]
}

looks_like_rust_target() {
  local path="$1"
  [[ -d "$path/debug" || -d "$path/release" || -d "$path/.fingerprint" || -e "$path/.rustc_info.json" || -f "$path/CACHEDIR.TAG" ]]
}

has_native_build_markers() {
  local path="$1"
  [[ -f "$path/meson-private/coredata.dat" && -f "$path/meson-info/meson-info.json" ]] ||
    [[ -f "$path/CMakeCache.txt" && -d "$path/CMakeFiles" ]]
}

validate_native_build() {
  has_native_build_markers "$1" || return 1
  # JSON is read as data. No pickle, generated build command, or project
  # script is executed while establishing the source/build relationship.
  python3 - "$1" <<'PY'
import json
import pathlib
import sys

try:
    actual = pathlib.Path(sys.argv[1]).resolve(strict=True)
    if (actual / "meson-private/coredata.dat").is_file():
        directories = json.loads((actual / "meson-info/meson-info.json").read_text())["directories"]
        source = pathlib.Path(directories["source"])
        recorded = pathlib.Path(directories["build"])
    else:
        cache = dict(line.split("=", 1) for line in
                     (actual / "CMakeCache.txt").read_text().splitlines()
                     if "=" in line and not line.startswith(("#", "//")))
        source = pathlib.Path(cache["CMAKE_HOME_DIRECTORY:INTERNAL"])
        recorded = pathlib.Path(cache["CMAKE_CACHEFILE_DIR:INTERNAL"])
    if not source.is_absolute() or not recorded.is_absolute():
        raise ValueError("absolute source and build paths are required")
    source = source.resolve(strict=True)
    recorded = recorded.resolve(strict=True)
    if actual != recorded or source == actual or actual in source.parents:
        raise ValueError("build tree contains source or disagrees with metadata")
except (OSError, ValueError, KeyError, TypeError) as error:
    print(f"cannot validate generated build: {error}", file=sys.stderr)
    sys.exit(1)
PY
}

candidate_is_stale() {
  local path="$1" category="${2:-}" days="${MIN_AGE_DAYS:-0}" now cutoff recent name max_days
  [[ "$days" =~ ^[0-9]+$ ]] || return 1
  [[ "$days" == "0" ]] && return 0
  name="${path##*/}"
  if [[ "$category" != native && "$category" != scratch ]]; then
    case "$name" in
      target|target-nomount|.venv|.tox|.pytest_cache|.mypy_cache|.ruff_cache|.hypothesis) ;;
      .cache) [[ "${path%/*}" == */node_modules ]] || return 0 ;;
      *) return 0 ;;
    esac
  fi
  now="$(date +%s)" || return 1
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  # Saturation avoids signed shell arithmetic overflowing for a large age.
  max_days=$((now / 86400))
  if (( ${#days} > ${#max_days} )) ||
    { (( ${#days} == ${#max_days} )) && [[ "$days" > "$max_days" ]]; }; then
    cutoff=0
  else
    cutoff=$((now - days * 86400))
  fi
  recent="$(find "$path" -xdev -newermt "@$cutoff" -print -quit)" || return 1
  [[ -z "$recent" ]]
}

verify_untracked_artifact() {
  local path="$1" nested tracked ancestor message status
  nested="$(find "$path" -xdev -name .git -print -quit)" || return 1
  [[ -z "$nested" ]] || { echo "artifact contains repository metadata: $path" >&2; return 1; }
  command -v git >/dev/null || return 1
  if env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    tracked="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR git -C "$path" ls-files -- .)" || return 1
    [[ -z "$tracked" ]] || { echo "artifact contains tracked files: $path" >&2; return 1; }
  else
    # Invalid enclosing Git metadata does not prove a generated copy is
    # unversioned. Every ancestor is checked before accepting that case.
    ancestor="$path"
    while :; do
      [[ ! -e "$ancestor/.git" && ! -L "$ancestor/.git" ]] || return 1
      [[ "$ancestor" == / ]] && break
      ancestor="$(dirname "$ancestor")"
    done
    if message="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR git -C "$path" rev-parse --git-dir 2>&1)"; then status=0; else status=$?; fi
    [[ "$status" == 128 && "$message" == *'not a git repository'* ]] || return 1
  fi
}

verify_artifact_not_open() {
  local path="$1" inspection status
  command -v lsof >/dev/null || { echo 'lsof is required for cleanup inspection' >&2; return 1; }
  # Warnings or an inspection failure are unknown usage, not an empty set.
  if inspection="$(lsof -t +D "$path" 2>&1)"; then status=0; else status=$?; fi
  [[ "$status" == 1 && -z "$inspection" ]] || {
    echo "artifact is open or cannot be inspected: $path" >&2; return 1;
  }
}

verify_artifact_mounts() {
  local actual line point decoded separator index
  local fields=()
  actual="$(realpath -e "$1")" || return 1
  [[ -r /proc/self/mountinfo ]] || return 1
  local seen=0
  while IFS= read -r line; do
    read -r -a fields <<< "$line"
    (( ${#fields[@]} >= 10 )) || return 1
    [[ "${fields[0]}" =~ ^[0-9]+$ && "${fields[1]}" =~ ^[0-9]+$ ]] || return 1
    separator=0
    for (( index=6; index<${#fields[@]}; index++ )); do
      [[ "${fields[index]}" == - ]] && separator=$index && break
    done
    (( separator >= 6 && ${#fields[@]} >= separator + 4 )) || return 1
    point="${fields[4]}"
    decoded=""
    while [[ -n "$point" ]]; do
      if [[ "$point" == \\* ]]; then
        case "${point:0:4}" in
          '\040') decoded+=' ' ;;
          '\011') decoded+=$'\t' ;;
          '\012') decoded+=$'\n' ;;
          '\134') decoded+='\' ;;
          *) return 1 ;;
        esac
        point="${point:4}"
      else
        decoded+="${point:0:1}"
        point="${point:1}"
      fi
    done
    [[ "$decoded" == /* ]] || return 1
    [[ "$decoded" != "$actual" && "$decoded" != "$actual/"* ]] || {
      echo "artifact contains a mount point: $decoded" >&2; return 1;
    }
    seen=1
  done < /proc/self/mountinfo
  [[ "$seen" == 1 ]]
}

filter_candidates() {
  local category path parent skip output
  local native_roots=()
  output="$(mktemp)"
  while IFS=$'\t' read -r category path; do
    [[ -n "$path" ]] || continue
    skip=0
    for parent in "${native_roots[@]}"; do
      [[ "$path" == "$parent" || "$path" == "$parent/"* ]] && skip=1
    done
    [[ "$skip" == 0 ]] || continue
    native_roots+=("$path")
    candidate_is_stale "$path" "$category" || continue
    printf '%s\t%s\n' "$category" "$path" >> "$output"
  done < <(sort -t $'\t' -k2,2 -k1,1 -u "$CANDIDATES")
  mv -- "$output" "$CANDIDATES"
}

add_dated_scratch() {
  local root="$HOME_DIR/var/scratch" month name child now_ym touched
  [[ -d "$root" && ! -L "$root" ]] || return 0
  now_ym="$(date +%Y-%m)" || return 0
  for month in "$root"/*; do
    [[ -d "$month" && ! -L "$month" ]] || continue
    name="${month##*/}"
    [[ "$name" =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ && "$name" < "$now_ym" ]] || continue
    while IFS= read -r -d '' child; do
      [[ -e "$child" && ! -L "$child" ]] || continue
      touched="$(date -d "@$(stat -c %Y "$child")" +%Y-%m)" || continue
      [[ "$touched" < "$now_ym" ]] || continue
      add_candidate scratch "$child"
    done < <(find "$month" -mindepth 1 -maxdepth 1 ! -type l -print0)
  done
}

add_fixed() {
  local category="$1"
  shift
  local path
  for path in "$@"; do
    add_candidate "$category" "$path"
  done
}

collect_candidates() {
  narrow_roots_to_projects
  local category names=() need_js=0 need_native=0
  for category in $CATEGORIES; do
    case "$category" in
      rust)
        add_fixed rust \
          "$HOME_DIR/.cargo/registry/cache" \
          "$HOME_DIR/.cargo/registry/src" \
          "$HOME_DIR/.cargo/git/db" \
          "$HOME_DIR/.cache/sccache" \
          "$HOME_DIR/.cache/ccache"
        names+=(target target-nomount)
        ;;
      python)
        add_fixed python \
          "$HOME_DIR/.cache/pip" \
          "$HOME_DIR/.cache/uv" \
          "$HOME_DIR/.cache/pre-commit" \
          "$HOME_DIR/.local/share/hatch"
        names+=(.pytest_cache .mypy_cache .ruff_cache .hypothesis)
        ;;
      pixi)
        add_fixed pixi "$HOME_DIR/.cache/rattler/cache"
        ;;
      tox)
        names+=(.tox)
        ;;
      venv)
        names+=(.venv)
        ;;
      js)
        need_js=1
        add_fixed js "$HOME_DIR/.npm"
        ;;
      go)
        add_fixed go "$HOME_DIR/.cache/go-build" "$HOME_DIR/.cache/go-mod"
        ;;
      java)
        add_fixed java "$HOME_DIR/.gradle/caches" "$HOME_DIR/.m2/repository"
        ;;
      native)
        need_native=1
        ;;
      scratch)
        add_dated_scratch
        ;;
      *)
        echo "unknown category in remote script: $category" >&2
        exit 64
        ;;
    esac
  done

  if ((${#names[@]} > 0)); then
    local -A seen_name=()
    local deduped=() n
    for n in "${names[@]}"; do
      [[ -n "${seen_name[$n]:-}" ]] && continue
      seen_name[$n]=1
      deduped+=("$n")
    done
    local path name
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      name="$(basename "$path")"
      case "$name" in
        target|target-nomount)
          if has_cargo_parent "$path" && looks_like_rust_target "$path"; then
            add_candidate rust "$path"
          fi
          ;;
        .pytest_cache|.mypy_cache|.ruff_cache|.hypothesis)
          add_candidate python "$path"
          ;;
        .tox)
          add_candidate tox "$path"
          ;;
        .venv)
          add_candidate venv "$path"
          ;;
        meson-private|CMakeFiles)
          local build_root
          build_root="$(dirname "$path")"
          if has_native_build_markers "$build_root"; then add_candidate native "$build_root"; fi
          ;;
      esac
    done < <(find_named_any "${deduped[@]}")
  fi

  if [[ "$need_native" == 1 ]]; then
    local marker build_root
    while IFS= read -r marker; do
      build_root="$(dirname "$marker")"
      if has_native_build_markers "$build_root"; then add_candidate native "$build_root"; fi
    done < <(find_named_any meson-private CMakeFiles)
  fi

  if [[ "$need_js" == "1" ]]; then
    local path
    while IFS= read -r path; do
      add_candidate js "$path"
    done < <(find_path "*/node_modules/.cache")
  fi

  sort -u "$CANDIDATES" -o "$CANDIDATES"
}

size_candidates() {
  local category path size
  : > "$SIZES"
  local paths=() cats=()
  while IFS=$'\t' read -r category path; do
    [[ -n "${category:-}" && -n "${path:-}" ]] || continue
    paths+=("$path")
    cats+=("$category")
  done < "$CANDIDATES"

  local i=0 n=${#paths[@]} chunk=200 end j
  while (( i < n )); do
    end=$((i + chunk))
    (( end > n )) && end=$n
    local -a args=()
    for (( j = i; j < end; j++ )); do
      args+=("${paths[j]}")
    done
    local idx=0 line
    local chunk_ok=1
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      size="$(awk '{print $1}' <<<"$line")"
      printf '%s\t%s\t%s\n' "$size" "${cats[i + idx]}" "${paths[i + idx]}" >> "$SIZES"
      idx=$((idx + 1))
    done < <(du -s --block-size=1 -- "${args[@]}" 2>/dev/null || true)
    if (( idx != end - i )); then
      chunk_ok=0
    fi
    if [[ "$chunk_ok" != "1" ]]; then
      for (( j = i; j < end; j++ )); do
        size="$(du -s --block-size=1 "${paths[j]}" 2>/dev/null | awk '{print $1}')" || continue
        [[ -n "$size" ]] || continue
        printf '%s\t%s\t%s\n' "$size" "${cats[j]}" "${paths[j]}" >> "$SIZES"
      done
    fi
    i=$end
  done
  # Keep first line per path (stable after sort -rn prefers larger if dups slipped in).
  sort -rn "$SIZES" | awk -F '\t' '!seen[$3]++ { print }' > "$SORTED"
}

print_report_text() {
  local category total count shown size label path display total_all count_all
  echo "Category totals"
  for category in $CATEGORIES; do
    read -r total count < <(awk -F '\t' -v cat="$category" '$2 == cat { total += $1; count += 1 } END { printf "%s %s\n", total + 0, count + 0 }' "$SORTED")
    if [[ "$count" != "0" ]]; then
      label="$(format_bytes "$total")"
      printf '%s  %-6s (%2d paths)\n' "$label" "$category" "$count"
    fi
  done

  echo
  echo "Top paths"
  shown=0
  while IFS=$'\t' read -r size category path; do
    [[ -n "${size:-}" ]] || continue
    label="$(format_bytes "$size")"
    display="$(display_path "$path")"
    printf '%s  %-6s  %s\n' "$label" "$category" "$display"
    shown=$((shown + 1))
    [[ "$shown" -ge "$LIMIT" ]] && break
  done < "$SORTED"

  read -r total_all count_all < <(awk -F '\t' '{ total += $1; count += 1 } END { printf "%s %s\n", total + 0, count + 0 }' "$SORTED")
  echo
  printf 'Grand total: %s across %d matched paths\n' "$(format_bytes "$total_all")" "$count_all"
}

print_report_json() {
  local size category path count total_all first display total paths
  read -r total_all count < <(awk -F '\t' '{ total += $1; count += 1 } END { printf "%s %s\n", total + 0, count + 0 }' "$SORTED")
  printf '{"mode":"%s","target":"%s","grand_total_bytes":%s,"matched_paths":%s,"totals":[' "$MODE" "$(json_escape "$TARGET_NAME")" "$total_all" "$count"
  first=1
  while IFS=$'\t' read -r category total paths; do
    [[ -n "${category:-}" ]] || continue
    if [[ "$first" == 0 ]]; then printf ','; fi
    first=0
    printf '{"category":"%s","size_bytes":%s,"paths":%s}' "$(json_escape "$category")" "$total" "$paths"
  done < <(awk -F '\t' '{ total[$2] += $1; count[$2] += 1 } END { for (category in total) printf "%s\t%s\t%s\n", category, total[category] + 0, count[category] + 0 }' "$SORTED" | sort)
  printf '],"top_paths":['
  first=1
  while IFS=$'\t' read -r size category path; do
    [[ -n "${size:-}" ]] || continue
    display="$(display_path "$path")"
    if [[ "$first" == 0 ]]; then printf ','; fi
    first=0
    printf '{"size_bytes":%s,"category":"%s","path":"%s"}' "$size" "$(json_escape "$category")" "$(json_escape "$display")"
  done < <(head -n "$LIMIT" "$SORTED")
  printf ']'
  if [[ "$MODE" == "clean" && "$DRY_RUN" == "1" ]]; then
    printf ',"dry_run":true,"would_remove":['
    first=1
    while IFS=$'\t' read -r size category path; do
      [[ -n "${size:-}" ]] || continue
      display="$(display_path "$path")"
      if [[ "$first" == 0 ]]; then printf ','; fi
      first=0
      printf '{"size_bytes":%s,"category":"%s","path":"%s"}' "$size" "$(json_escape "$category")" "$(json_escape "$display")"
    done < "$SORTED"
    printf ']'
  fi
  printf '}\n'
}

safe_to_remove() {
  local category="$1"
  local path="$2"
  local name parent
  path_is_under_roots "$path" || return 1
  [[ "$path" != "$HOME_DIR" ]] || return 1
  path_is_excluded "$path" && return 1
  local canonical_home canonical_path protected
  canonical_home="$(realpath -e "$HOME_DIR")" || return 1
  canonical_path="$(realpath -e "$path")" || return 1
  [[ "$canonical_path" != "$canonical_home" && "$canonical_path" == "$canonical_home/"* ]] || return 1
  for protected in "$HOME_DIR/.local/bin" "$HOME_DIR/.cargo/bin" "$HOME_DIR/.local/pipx" "$HOME_DIR/.local/share/pipx"; do
    [[ "$protected" != "$path" && "$protected" != "$path/"* ]] || return 1
  done
  case "$path" in
    "$HOME_DIR/.local/bin"|"$HOME_DIR/.local/bin/"*|"$HOME_DIR/.cargo/bin"|"$HOME_DIR/.cargo/bin/"*|"$HOME_DIR/.local/pipx"|"$HOME_DIR/.local/pipx/"*|"$HOME_DIR/.local/share/pipx"|"$HOME_DIR/.local/share/pipx/"*)
      return 1
      ;;
    "$HOME_DIR/.cargo/registry/cache"|"$HOME_DIR/.cargo/registry/src"|"$HOME_DIR/.cargo/git/db"|"$HOME_DIR/.cache/pip"|"$HOME_DIR/.cache/uv"|"$HOME_DIR/.cache/rattler/cache"|"$HOME_DIR/.cache/pre-commit"|"$HOME_DIR/.cache/sccache"|"$HOME_DIR/.cache/ccache"|"$HOME_DIR/.cache/go-build"|"$HOME_DIR/.cache/go-mod"|"$HOME_DIR/.local/share/hatch"|"$HOME_DIR/.npm"|"$HOME_DIR/.gradle/caches"|"$HOME_DIR/.m2/repository")
      return 0
      ;;
  esac

  name="${path##*/}"
  case "$category" in
    rust)
      [[ "$name" == "target" || "$name" == "target-nomount" ]] && has_cargo_parent "$path" && looks_like_rust_target "$path"
      ;;
    python)
      [[ "$name" == ".pytest_cache" || "$name" == ".mypy_cache" || "$name" == ".ruff_cache" || "$name" == ".hypothesis" ]]
      ;;
    pixi)
      [[ "$path" == "$HOME_DIR/.cache/rattler/cache" ]]
      ;;
    tox)
      [[ "$name" == ".tox" ]]
      ;;
    venv)
      [[ "$name" == ".venv" ]]
      ;;
    js)
      parent="$(basename "$(dirname "$path")")"
      [[ "$name" == ".cache" && "$parent" == "node_modules" ]]
      ;;
    go)
      [[ "$path" == "$HOME_DIR/.cache/go-build" || "$path" == "$HOME_DIR/.cache/go-mod" ]]
      ;;
    java)
      [[ "$path" == "$HOME_DIR/.gradle/caches" || "$path" == "$HOME_DIR/.m2/repository" ]]
      ;;
    native)
      validate_native_build "$path"
      ;;
    scratch)
      local month now_ym
      [[ -e "$path" && ! -L "$path" ]] || return 1
      parent="$(dirname "$path")"
      month="$(basename "$parent")"
      now_ym="$(date +%Y-%m)"
      [[ "$(dirname "$parent")" == "$HOME_DIR/var/scratch" ]] || return 1
      [[ "$month" =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ && "$month" < "$now_ym" ]]
      ;;
    *)
      return 1
      ;;
  esac
}

# Git checkouts inside dated scratch are copies. Skip the tracking refusal
# that protects a build directory which still holds source.
cleanup_checks() {
  local category="$1" path="$2"
  if [[ "$category" == scratch ]]; then
    verify_artifact_not_open "$path" && verify_artifact_mounts "$path" && candidate_is_stale "$path" "$category"
  else
    verify_untracked_artifact "$path" && verify_artifact_not_open "$path" &&
      verify_artifact_mounts "$path" && candidate_is_stale "$path" "$category"
  fi
}

clean_paths() {
  local size category path label display rtrash scope before after parent
  if [[ "${YES:-0}" != "1" ]]; then
    echo "refusing to clean without --yes; use --dry-run to preview first" >&2
    exit 64
  fi
  rtrash="$(command -v rtrash || true)"
  if [[ -z "$rtrash" && -x "$HOME_DIR/.local/bin/rtrash" ]]; then rtrash="$HOME_DIR/.local/bin/rtrash"; fi
  [[ -n "$rtrash" ]] || { echo 'rtrash is required for cleanup' >&2; exit 65; }

  while IFS=$'\t' read -r size category path; do
    [[ -n "${path:-}" ]] || continue
    if ! safe_to_remove "$category" "$path"; then
      echo "refusing to remove unexpected path: $path" >&2
      exit 65
    fi
    cleanup_checks "$category" "$path" || {
      echo "refusing active, tracked, recent, or unverified artifact: $path" >&2; exit 65;
    }
  done < "$SORTED"

  local failed=0 removed=0
  while IFS=$'\t' read -r size category path; do
    [[ -n "${path:-}" ]] || continue
    safe_to_remove "$category" "$path" && cleanup_checks "$category" "$path" || {
        echo "artifact changed before cleanup: $path" >&2; exit 65;
      }
    label="$(format_bytes "$size")"
    display="$(display_path "$path")"
    printf 'removing %s  %-6s  %s\n' "$label" "$category" "$display"
    parent="$(dirname "$path")"
    [[ "$(stat -c %d "$parent")" == "$(stat -c %d "$path")" ]] || {
      echo "refusing filesystem mount point: $path" >&2; exit 65;
    }
    before="$(df -B1 --output=avail "$parent" | awk 'NR==2 {print $1}')"
    [[ "$before" =~ ^[0-9]+$ ]] || exit 65
    scope="$(mktemp -d -p "$parent" .artifact-trash.XXXXXXXXXX)" || exit 65
    [[ -d "$scope" && ! -L "$scope" && "$(stat -c %u "$scope")" == "$(id -u)" &&
       "$(stat -c %a "$scope")" == 700 && "$(dirname "$scope")" == "$parent" ]] || exit 65
    [[ -z "$(find "$scope" -mindepth 1 -print -quit)" ]] || exit 65
    # This fresh private scope contains only this operation's entries.
    # A failed put retains its partial scope and never requests a purge.
    if ! "$rtrash" put --trash-dir "$scope" --json -rf -- "$path" >/dev/null; then
      echo "rtrash put failed; retained $scope" >&2
      failed=1
      continue
    fi
    if ! "$rtrash" empty --plain --trash-dir "$scope" --json >/dev/null; then
      echo "rtrash purge failed; retained $scope" >&2
      failed=1
      continue
    fi
    # Empty control directories belong to this operation; unexpected
    # contents stay in place rather than entering a wider removal pass.
    rmdir -- "$scope/files" "$scope/info" "$scope" 2>/dev/null || true
    after="$(df -B1 --output=avail "$parent" | awk 'NR==2 {print $1}')"
    [[ "$after" =~ ^[0-9]+$ ]] || exit 65
    printf 'post-clean free=%s (%s bytes observed change)\n' "$(format_bytes "$after")" "$((after-before))"
    removed=$((removed + 1))
  done < "$SORTED"
  if (( failed > 0 && removed == 0 )); then
    exit 65
  fi
}

pressure_text() {
  echo "Target: $TARGET_NAME"
  echo
  echo "Filesystem"
  df -h "$HOME_DIR" 2>/dev/null || true
  echo
  echo "Filesystem type"
  stat -f -c '%T' "$HOME_DIR" 2>/dev/null || true
  echo
  echo "Top cache roots"
  du -sh "$HOME_DIR/.cache" "$HOME_DIR/.cargo" "$HOME_DIR/.npm" "$HOME_DIR/.local/share/containers" 2>/dev/null | sort -h || true
  echo
  echo "Top Git children"
  du -sh "$HOME_DIR/Git"/* "$HOME_DIR/Git"/*/* 2>/dev/null | sort -h | tail -20 || true
}

pressure_json() {
  local free fs_type
  free="$(df -B1 --output=avail "$HOME_DIR" 2>/dev/null | awk 'NR == 2 { print $1 + 0 }')"
  fs_type="$(stat -f -c '%T' "$HOME_DIR" 2>/dev/null || true)"
  printf '{"mode":"pressure","target":"%s","home":"%s","free_bytes":%s,"min_free_gb":%s,"fs_type":"%s"}\n' \
    "$(json_escape "$TARGET_NAME")" "$(json_escape "$HOME_DIR")" "${free:-0}" "$MIN_FREE_GB" "$(json_escape "$fs_type")"
}

target_check() {
  local missing=0 tool fs_type
  if [[ "$OUTPUT_FORMAT" == "json" ]]; then
    fs_type="$(stat -f -c '%T' "$HOME_DIR" 2>/dev/null || true)"
    printf '{"mode":"target-check","target":"%s","runner":"%s","ssh_target":"%s","home":"%s","fs_type":"%s"' \
      "$(json_escape "$TARGET_NAME")" "$(json_escape "$RUNNER")" "$(json_escape "$SSH_TARGET")" "$(json_escape "$HOME_DIR")" "$(json_escape "$fs_type")"
    if [[ -n "${SSH_CONFIG_PATH:-}" ]]; then
      printf ',"ssh_config_path":"%s"' "$(json_escape "$SSH_CONFIG_PATH")"
    fi
    printf ',"local_gsocket":{"secret_file_configured":'
    json_bool "$GSOCKET_SECRET_FILE_CONFIGURED"
    printf ',"secret_file_ok":'
    json_bool "$GSOCKET_SECRET_FILE_OK"
    printf ',"gs_netcat":'
    json_bool "$LOCAL_GS_NETCAT_OK"
    printf '},"tools":{'
    local first=1
    for tool in bash find du awk sort df stat unlink git lsof python3 rtrash; do
      if [[ "$first" == 0 ]]; then printf ','; fi
      first=0
      if command -v "$tool" >/dev/null 2>&1 || { [[ "$tool" == rtrash ]] && [[ -x "$HOME_DIR/.local/bin/rtrash" ]]; }; then
        printf '"%s":true' "$tool"
      else
        printf '"%s":false' "$tool"
        missing=1
      fi
    done
    printf '},"ok":'
    if [[ "$missing" == 0 && -d "$HOME_DIR" ]]; then printf 'true'; else printf 'false'; fi
    printf '}\n'
  else
    echo "Target: $TARGET_NAME"
    echo "Runner: $RUNNER"
    echo "SSH target: $SSH_TARGET"
    if [[ -n "${SSH_CONFIG_PATH:-}" ]]; then
      echo "SSH config: $SSH_CONFIG_PATH"
    fi
    echo "Home: $HOME_DIR"
    echo "Host: $(hostname 2>/dev/null || true)"
    echo "Tools:"
    for tool in bash find du awk sort df stat unlink git lsof python3 rtrash; do
      if command -v "$tool" >/dev/null 2>&1 || { [[ "$tool" == rtrash ]] && [[ -x "$HOME_DIR/.local/bin/rtrash" ]]; }; then
        echo "  $tool: ok"
      else
        echo "  $tool: missing"
        missing=1
      fi
    done
    echo "Filesystem:"
    df -h "$HOME_DIR" 2>/dev/null || true
  fi
  return "$missing"
}

case "$MODE" in
  target-check)
    target_check
    ;;
  pressure)
    if [[ "$OUTPUT_FORMAT" == "json" ]]; then
      pressure_json
    else
      pressure_text
    fi
    ;;
  report|clean)
    collect_candidates
    filter_candidates
    size_candidates
    if [[ "$MODE" == "report" ]]; then
      if [[ "$OUTPUT_FORMAT" == "json" ]]; then print_report_json; else print_report_text; fi
    elif [[ "$DRY_RUN" == "1" ]]; then
      if [[ "$OUTPUT_FORMAT" == "json" ]]; then
        print_report_json
      else
        print_report_text
        echo
        echo "Dry run"
        while IFS=$'\t' read -r size category path; do
          [[ -n "${path:-}" ]] || continue
          printf 'would remove %s  %-6s  %s\n' "$(format_bytes "$size")" "$category" "$(display_path "$path")"
        done < "$SORTED"
      fi
    else
      clean_paths
    fi
    ;;
  *)
    echo "unsupported remote mode: $MODE" >&2
    exit 64
    ;;
esac
