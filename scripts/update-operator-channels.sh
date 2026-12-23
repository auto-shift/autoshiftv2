#!/bin/bash
# Update operator channels to the latest stable version-specific channels
# Usage: update-operator-channels.sh --pull-secret FILE [OPTIONS]
#
# This script auto-discovers operators from AutoShift values files,
# extracts the operator index image, and finds the latest version-specific
# channels for each operator.
#
# OPERATOR DETECTION REQUIREMENTS:
# This script dynamically discovers operators by scanning for '{operator}-subscription-name'
# entries in your values files. For each operator to be detected, you MUST define:
#
#   {operator}-subscription-name: 'package'   # OLM package name (REQUIRED for detection)
#   {operator}-channel: 'channel'             # Current operator channel
#
# The subscription-name label is the canonical key that links labels to OLM packages.
# Without it, the operator will NOT be discovered or updated by this script.
#
# Requirements:
#   - oc CLI (for oc image extract)
#   - jq (for JSON parsing)
#   - Pull secret for registry.redhat.io

set -e

# Detect Windows/Git Bash and test symlink capability
if [[ "$OSTYPE" == "msys" || "$OSTYPE" == "cygwin" ]]; then
    _test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.tmp/symlink-test-$$"
    mkdir -p "$_test_dir"
    if ! ln -s "$_test_dir" "$_test_dir/test-link" 2>/dev/null; then
        rm -rf "$_test_dir"
        echo -e "\033[0;31m[ERROR]\033[0m This script requires 'oc image extract' which creates Linux symlinks." >&2
        echo -e "\033[0;31m[ERROR]\033[0m Windows requires Developer Mode or admin privileges for symlinks." >&2
        echo -e "\033[0;31m[ERROR]\033[0m Either enable Developer Mode (Settings > System > For developers) or" >&2
        echo -e "\033[0;31m[ERROR]\033[0m run this on Mac/Linux/WSL2 instead." >&2
        exit 1
    fi
    rm -rf "$_test_dir"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Colors (enabled if either stdout or stderr is a terminal)
if [[ -t 1 ]] || [[ -t 2 ]]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m'
    CYAN=$'\033[0;36m'
    NC=$'\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    NC=''
fi

log() { echo -e "${BLUE}[INFO]${NC} $1" >&2; }
success() { echo -e "${GREEN}[OK]${NC} $1" >&2; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }
error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }

# Defaults
CATALOG=""
CATALOG_OVERRIDE=false
CACHE_DIR="$PROJECT_ROOT/.cache/catalog-cache"
DRY_RUN=false
CHECK_ONLY=false
PULL_SECRET=""
CATALOG_VERSION=""
VALUES_FILES=()  # User-specified values files (--values-file)
UPDATE_ALL=false  # Update channels in all values files, not just scanned ones

# Temp file for operator mappings (portable alternative to associative arrays)
MAPPINGS_FILE=""
# Temp file for catalog dir lookups (source -> catalog_dir)
CATALOG_DIRS_FILE=""

cleanup() {
    [[ -n "$MAPPINGS_FILE" ]] && rm -f "$MAPPINGS_FILE"
    [[ -n "$CATALOG_DIRS_FILE" ]] && rm -f "$CATALOG_DIRS_FILE"
}
trap cleanup EXIT

usage() {
    cat << EOF
Usage: $0 --pull-secret FILE [OPTIONS]

Update operator channels to the latest stable version-specific channels.

This script auto-discovers operators from your AutoShift values files and
updates them to the latest channels from the Red Hat operator catalog.

Required:
  --pull-secret FILE  Path to pull secret JSON file for registry.redhat.io

Options:
  --values-file FILE  Only scan this values file (can be repeated for multiple files)
  --update-all        Update channels in all values files, not just scanned ones
  --catalog CATALOG   Operator catalog image (overrides auto-detection from openshift-version)
  --dry-run           Show what would be updated without making changes
  --check             Check for updates and exit with code 1 if updates available
  --no-cache          Force re-download of catalog
  -h, --help          Show this help message

The catalog version is auto-detected from the 'openshift-version' label in your
values files (e.g., openshift-version: '4.20.29' -> v4.20 catalog). Use --catalog
to override this.

Examples:
  $0 --pull-secret pull-secret.json              # Update all (auto-detects catalog version)
  $0 --pull-secret pull-secret.json --values-file autoshift/values/clustersets/hub.yaml
  $0 --pull-secret pull-secret.json --values-file autoshift/values/clustersets/hub.yaml --update-all
  $0 --pull-secret pull-secret.json --dry-run   # Preview changes without applying
  $0 --pull-secret pull-secret.json --check     # Check if updates are available (for CI)
  $0 --pull-secret pull-secret.json --catalog registry.redhat.io/redhat/redhat-operator-index:v4.18

EOF
    exit 0
}

# Parse arguments
NO_CACHE=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --pull-secret)
            PULL_SECRET="$2"
            shift 2
            ;;
        --catalog)
            CATALOG="$2"
            CATALOG_OVERRIDE=true
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --check)
            CHECK_ONLY=true
            DRY_RUN=true
            shift
            ;;
        --values-file)
            VALUES_FILES+=("$2")
            shift 2
            ;;
        --update-all)
            UPDATE_ALL=true
            shift
            ;;
        --no-cache)
            NO_CACHE=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            error "Unknown option: $1"
            usage
            ;;
    esac
done

# Auto-detect pull secret from repo root if not specified
if [[ -z "$PULL_SECRET" ]]; then
    for ps_file in "$PROJECT_ROOT/pull-secret.json" "$PROJECT_ROOT/pull-secret.txt"; do
        if [[ -f "$ps_file" ]]; then
            PULL_SECRET="$ps_file"
            break
        fi
    done
fi

if [[ -z "$PULL_SECRET" ]]; then
    error "No pull secret found. Place pull-secret.json in the repo root or use --pull-secret PATH"
    echo "" >&2
    usage
fi

if [[ ! -f "$PULL_SECRET" ]]; then
    error "Pull secret file not found: $PULL_SECRET"
    exit 1
fi

# Validate and resolve --values-file paths
for i in "${!VALUES_FILES[@]}"; do
    vf="${VALUES_FILES[$i]}"
    # Resolve relative paths against PROJECT_ROOT
    if [[ "$vf" != /* ]]; then
        vf="$PROJECT_ROOT/$vf"
    fi
    if [[ ! -f "$vf" ]]; then
        error "Values file not found: ${VALUES_FILES[$i]}"
        exit 1
    fi
    VALUES_FILES[$i]="$vf"
done

# Helper: returns the list of values files to scan
# Uses --values-file entries if specified, otherwise discovers all clustersets
get_values_files() {
    if [[ ${#VALUES_FILES[@]} -gt 0 ]]; then
        printf '%s\n' "${VALUES_FILES[@]}"
    else
        for f in "$PROJECT_ROOT"/autoshift/values/clustersets/*.yaml; do
            [[ -f "$f" ]] || continue
            [[ "$(basename "$f")" == _* ]] && continue
            echo "$f"
        done
    fi
}

# Helper: returns the list of values files to write updates to
# With --update-all, writes to all clustersets + example files regardless of --values-file
get_update_files() {
    if [[ "$UPDATE_ALL" == "true" ]]; then
        for f in "$PROJECT_ROOT"/autoshift/values/clustersets/*.yaml "$PROJECT_ROOT"/autoshift/values/clusters/_example*.yaml; do
            [[ -f "$f" ]] || continue
            echo "$f"
        done
    else
        get_values_files
    fi
}

# Export for oc image extract
export REGISTRY_AUTH_FILE="$PULL_SECRET"

# Auto-detect catalog version from openshift-version in values files
if [[ "$CATALOG_OVERRIDE" == "false" ]]; then
    OCP_VERSION=""
    while IFS= read -r values_file; do
        ver=$(grep -E "^[[:space:]]*openshift-version:" "$values_file" 2>/dev/null | head -1 | \
              sed "s/.*:[[:space:]]*//" | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
        if [[ -n "$ver" ]]; then
            # Use the highest version found across all files
            if [[ -z "$OCP_VERSION" ]]; then
                OCP_VERSION="$ver"
            else
                OCP_VERSION=$(printf '%s\n%s\n' "$OCP_VERSION" "$ver" | sort -V | tail -1)
            fi
        fi
    done < <(get_values_files)

    if [[ -z "$OCP_VERSION" ]]; then
        error "No openshift-version found in values files"
        error "Set 'openshift-version' in your clusterset values file or use --catalog to specify the catalog image"
        exit 1
    fi

    # Extract major.minor (e.g., 4.20.29 -> 4.20)
    CATALOG_VERSION=$(echo "$OCP_VERSION" | grep -oE '^[0-9]+\.[0-9]+')
    if [[ -z "$CATALOG_VERSION" ]]; then
        error "Could not parse major.minor from openshift-version: $OCP_VERSION"
        exit 1
    fi

    log "Auto-detected OpenShift version $OCP_VERSION -> catalog v${CATALOG_VERSION}"
else
    # Extract version from --catalog override (e.g., .../redhat-operator-index:v4.18 -> 4.18)
    CATALOG_VERSION=$(echo "$CATALOG" | grep -oE 'v[0-9]+\.[0-9]+' | sed 's/^v//')
fi

# Check requirements
check_requirements() {
    local missing=()
    command -v oc >/dev/null 2>&1 || missing+=("oc")
    command -v jq >/dev/null 2>&1 || missing+=("jq")

    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing required tools: ${missing[*]}"
        exit 1
    fi
}

# ============================================================================
# DYNAMIC OPERATOR MAPPINGS
# Uses subscription-name as the canonical key - no hardcoded mappings!
# Mappings stored in temp file for bash 3.x compatibility
# Format: label|package|policy_dir|source
# ============================================================================

# Map a CatalogSource name to a registry catalog index image
# Strips mirror suffixes (e.g., redhat-operators-mirror -> redhat-operators)
# Returns the full catalog image URL
source_to_catalog_image() {
    local source="$1"
    local version="$2"

    # Strip common mirror suffixes (e.g., redhat-operators-mirror -> redhat-operators)
    local base_source
    base_source=$(echo "$source" | sed 's/-mirror$//')

    case "$base_source" in
        redhat-operators)
            echo "registry.redhat.io/redhat/redhat-operator-index:v${version}"
            ;;
        certified-operators)
            echo "registry.redhat.io/redhat/certified-operator-index:v${version}"
            ;;
        community-operators)
            echo "registry.redhat.io/redhat/community-operator-index:v${version}"
            ;;
        *)
            # Unknown source - return empty (caller should warn)
            return 1
            ;;
    esac
}

# Build operator mappings dynamically from values files
build_operator_mappings() {
    LOCAL_TMP="$PROJECT_ROOT/.tmp"
    mkdir -p "$LOCAL_TMP"
    MAPPINGS_FILE="$LOCAL_TMP/update-mappings.$$"

    while IFS= read -r values_file; do
        # Find all *-subscription-name: entries (skip commented lines)
        grep -v '^\s*#' "$values_file" 2>/dev/null | \
        grep -oE '[a-z][-a-z0-9]*-subscription-name:[[:space:]]*[^[:space:]]+' 2>/dev/null | \
        while IFS= read -r line; do
            # Extract label and package
            local label package policy_dir="" source=""
            label=$(echo "$line" | sed 's/-subscription-name:.*//')
            package=$(echo "$line" | sed 's/.*-subscription-name:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r')

            [[ -z "$label" || -z "$package" ]] && continue

            # Extract source for this operator (e.g., redhat-operators)
            # Match only uncommented lines, strip inline comments and quotes
            source=$(grep -E "^[[:space:]]+${label}-source:" "$values_file" 2>/dev/null | grep -v '^\s*#' | head -1 | \
                     sed 's/.*:[[:space:]]*//' | sed 's/#.*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
            # Default to redhat-operators if not specified
            [[ -z "$source" ]] && source="redhat-operators"

            # Find policy directory by searching for name: {package} in policies values files
            for policy_values in "$PROJECT_ROOT"/policies/stable/*/values.yaml "$PROJECT_ROOT"/policies/certified/*/values.yaml "$PROJECT_ROOT"/policies/community/*/values.yaml; do
                [[ -f "$policy_values" ]] || continue
                if grep -qE "^[[:space:]]+name:[[:space:]]*['\"]?${package}['\"]?" "$policy_values" 2>/dev/null; then
                    policy_dir=$(dirname "$policy_values")
                    break
                fi
            done

            # Store mapping: label|package|policy_dir|source
            echo "${label}|${package}|${policy_dir}|${source}" >> "$MAPPINGS_FILE"
        done
    done < <(get_values_files)

    # Deduplicate
    if [[ -f "$MAPPINGS_FILE" ]]; then
        sort -u "$MAPPINGS_FILE" -o "$MAPPINGS_FILE"
    fi

    # Warn about operators with -channel but no -subscription-name
    local discovered_labels_list
    discovered_labels_list=$(cut -d'|' -f1 "$MAPPINGS_FILE" 2>/dev/null | sort -u)

    while IFS= read -r values_file; do
        # Find all *-channel: entries (skip comments, skip gitops-dev which isn't an operator)
        grep -v '^\s*#' "$values_file" 2>/dev/null | \
        grep -oE '[a-z][-a-z0-9]*-channel:' 2>/dev/null | \
        sed 's/-channel://' | sort -u | \
        while IFS= read -r label; do
            [[ -z "$label" ]] && continue
            # Skip known non-operator labels
            [[ "$label" == "gitops-dev" ]] && continue
            if ! echo "$discovered_labels_list" | grep -qx "$label"; then
                warn "Operator '$label' has ${label}-channel but no ${label}-subscription-name in $(basename "$values_file")"
            fi
        done
    done < <(get_values_files)
}

# Get all discovered operator labels
get_discovered_labels() {
    [[ -f "$MAPPINGS_FILE" ]] || return
    cut -d'|' -f1 "$MAPPINGS_FILE" | sort -u | tr '\n' ' '
}

# Get package name for a label (dynamic lookup)
get_package_for_label() {
    local label="$1"
    [[ -f "$MAPPINGS_FILE" ]] || return
    grep "^${label}|" "$MAPPINGS_FILE" 2>/dev/null | head -1 | cut -d'|' -f2
}

# Get label for a package (dynamic lookup)
get_label_for_package() {
    local package="$1"
    [[ -f "$MAPPINGS_FILE" ]] || return
    grep "|${package}|" "$MAPPINGS_FILE" 2>/dev/null | head -1 | cut -d'|' -f1
}

# Get policy values.yaml file for a label (dynamic lookup)
get_policy_file_for_label() {
    local label="$1"
    [[ -f "$MAPPINGS_FILE" ]] || return
    local policy_dir
    policy_dir=$(grep "^${label}|" "$MAPPINGS_FILE" 2>/dev/null | head -1 | cut -d'|' -f3)
    if [[ -n "$policy_dir" ]]; then
        echo "$policy_dir/values.yaml"
    fi
}

# Get source for a label (dynamic lookup)
get_source_for_label() {
    local label="$1"
    [[ -f "$MAPPINGS_FILE" ]] || return
    grep "^${label}|" "$MAPPINGS_FILE" 2>/dev/null | head -1 | cut -d'|' -f4
}

# Get all unique sources across all operators
get_unique_sources() {
    [[ -f "$MAPPINGS_FILE" ]] || return
    cut -d'|' -f4 "$MAPPINGS_FILE" | sort -u
}

# ============================================================================
# CATALOG FUNCTIONS
# ============================================================================

# Extract catalog if not cached
# Usage: ensure_catalog <catalog_image>
ensure_catalog() {
    local catalog_image="$1"
    local catalog_hash

    if command -v md5sum &> /dev/null; then
        catalog_hash=$(echo "$catalog_image" | md5sum | cut -d' ' -f1)
    elif command -v md5 &> /dev/null; then
        catalog_hash=$(echo "$catalog_image" | md5)
    else
        catalog_hash=$(echo "$catalog_image" | cksum | cut -d' ' -f1)
    fi

    local catalog_dir="$CACHE_DIR/$catalog_hash"

    if [[ "$NO_CACHE" == "true" ]] && [[ -d "$catalog_dir" ]]; then
        log "Removing cached catalog..."
        rm -rf "$catalog_dir"
    fi

    if [[ -d "$catalog_dir/configs" ]]; then
        log "Using cached catalog from $catalog_dir"
        echo "$catalog_dir"
        return 0
    fi

    log "Extracting catalog $catalog_image..."
    mkdir -p "$catalog_dir"

    local extract_output
    # Convert path for Windows compatibility (Git Bash uses /c/... but oc.exe needs C:\...)
    local extract_dest="$catalog_dir"
    if [[ "$OSTYPE" == "msys" || "$OSTYPE" == "cygwin" ]]; then
        extract_dest=$(cygpath -w "$catalog_dir")
    fi
    # MSYS_NO_PATHCONV prevents Git Bash from converting /: path syntax
    extract_output=$(MSYS_NO_PATHCONV=1 oc image extract "$catalog_image" --path "/":"$extract_dest" --confirm --filter-by-os=linux/amd64 2>&1)
    local extract_rc=$?

    if [[ $extract_rc -ne 0 ]]; then
        extract_output=$(MSYS_NO_PATHCONV=1 oc image extract "$catalog_image" --path "/":"$extract_dest" --confirm 2>&1)
        extract_rc=$?
    fi

    if [[ $extract_rc -ne 0 ]]; then
        error "Failed to extract catalog: $catalog_image"
        echo "$extract_output" >&2
        rm -rf "$catalog_dir"
        return 1
    fi

    local extracted_count
    extracted_count=$(find "$catalog_dir/configs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
    if [[ $extracted_count -eq 0 ]]; then
        error "Catalog extraction produced no operator packages"
        echo "Extract output: $extract_output" >&2
        rm -rf "$catalog_dir"
        return 1
    fi

    success "Catalog extracted to $catalog_dir ($(echo $extracted_count | xargs) operators)"
    echo "$catalog_dir"
}

# Ensure all needed catalogs are extracted based on operator sources
# Populates CATALOG_DIRS_FILE with source|catalog_dir mappings
ensure_all_catalogs() {
    CATALOG_DIRS_FILE="$LOCAL_TMP/catalog-dirs.$$"

    if [[ "$CATALOG_OVERRIDE" == "true" ]]; then
        # User specified a single catalog - use it for everything
        local catalog_dir
        catalog_dir=$(ensure_catalog "$CATALOG")
        if [[ -z "$catalog_dir" ]]; then
            error "Failed to extract catalog: $CATALOG"
            exit 1
        fi
        # Map all sources to this single catalog
        for source in $(get_unique_sources); do
            echo "${source}|${catalog_dir}" >> "$CATALOG_DIRS_FILE"
        done
        return 0
    fi

    # Auto mode: extract the right catalog for each unique source
    local unique_sources
    unique_sources=$(get_unique_sources)

    for source in $unique_sources; do
        local catalog_image
        catalog_image=$(source_to_catalog_image "$source" "$CATALOG_VERSION" 2>/dev/null) || true
        if [[ -z "$catalog_image" ]]; then
            warn "Unknown operator source '$source' - cannot map to a catalog index. Skipping operators from this source."
            continue
        fi

        local catalog_dir
        catalog_dir=$(ensure_catalog "$catalog_image") || true
        if [[ -z "$catalog_dir" ]]; then
            warn "Failed to extract catalog for source '$source' ($catalog_image). Skipping."
            continue
        fi

        echo "${source}|${catalog_dir}" >> "$CATALOG_DIRS_FILE"
    done
}

# Get the catalog directory for a given source
get_catalog_dir_for_source() {
    local source="$1"
    [[ -f "$CATALOG_DIRS_FILE" ]] || return
    grep "^${source}|" "$CATALOG_DIRS_FILE" 2>/dev/null | head -1 | cut -d'|' -f2
}

# Get all channels for an operator package
get_channels() {
    local catalog_dir="$1"
    local package="$2"
    local package_dir="$catalog_dir/configs/$package"

    if [[ ! -d "$package_dir" ]]; then
        return 1
    fi

    local channels=""

    # Method 1a: catalog.json with olm.channel entries
    if [[ -f "$package_dir/catalog.json" ]]; then
        channels=$(jq -r 'select(.schema == "olm.channel") | .name' "$package_dir/catalog.json" 2>/dev/null)
    fi

    # Method 1b: catalog.yaml with olm.channel entries (newer catalog format)
    # Multi-document YAML: name appears before schema in each --- delimited doc
    if [[ -f "$package_dir/catalog.yaml" && -z "$channels" ]]; then
        channels=$(awk '/^---$/{name=""} /^name:/{name=$2} /^schema: olm.channel/{if(name) print name}' \
            "$package_dir/catalog.yaml" 2>/dev/null | tr -d '"' || true)
    fi

    # Method 2: Standalone channel JSON files (stable-3.16.json, etc.)
    # These may contain newer channels not in catalog.json
    local standalone_channels
    standalone_channels=$(ls "$package_dir"/*.json 2>/dev/null | xargs -n1 basename 2>/dev/null | \
        grep -E '^(stable|fast|latest|release)-' | sed 's/\.json$//' || true)
    if [[ -n "$standalone_channels" ]]; then
        channels=$(printf '%s\n%s' "$channels" "$standalone_channels")
    fi

    # Method 3: channel.json or channels.json file (concatenated JSON objects)
    local channel_file=""
    if [[ -f "$package_dir/channel.json" ]]; then
        channel_file="$package_dir/channel.json"
    elif [[ -f "$package_dir/channels.json" ]]; then
        channel_file="$package_dir/channels.json"
    fi
    if [[ -n "$channel_file" ]]; then
        local json_channels
        json_channels=$(sed 's/}{/}\n{/g' "$channel_file" | jq -r '.name' 2>/dev/null)
        channels=$(printf '%s\n%s' "$channels" "$json_channels")
    fi

    # Method 4: channels/ subdirectory
    if [[ -d "$package_dir/channels" ]]; then
        local dir_channels
        dir_channels=$(ls "$package_dir/channels"/*.json 2>/dev/null | xargs -n1 basename | sed 's/\.json$//' || true)
        channels=$(printf '%s\n%s' "$channels" "$dir_channels")
    fi

    # Dedupe and return
    echo "$channels" | grep -v '^$' | sort -u
}

# Determine the best channel for an operator
# Uses heuristics based on channel naming patterns
get_best_channel() {
    local channels="$1"
    local package="$2"
    local current="$3"
    local best=""

    # Prefer the newest channel in the SAME family as the one already configured. The channel
    # name carries deliberate intent (loki runs stable-6.x although the catalog's defaultChannel
    # is alpha), so the family is preserved and only the version advances.
    #
    # Derived from the current channel rather than matched against a list of known prefixes: the
    # old case list had no pattern for a "v"-prefixed version (mtv's release-v2.11), so five of
    # 32 operators fell through to "first channel in the list" and were reported up to date
    # without any comparison happening.
    if [[ -n "$current" && "$current" != "-" ]]; then
        local fam="" ver_re=""
        if [[ "$current" =~ ^(.+)-v[0-9]+(\.[0-9]+)*$ ]]; then
            fam="${BASH_REMATCH[1]}"; ver_re="v[0-9]+(\.[0-9]+)*"
        elif [[ "$current" =~ ^(.+)-[0-9]+(\.[0-9]+)*$ ]]; then
            fam="${BASH_REMATCH[1]}"; ver_re="[0-9]+(\.[0-9]+)*"
        fi
        if [[ -n "$fam" ]]; then
            # sort -V ignores a leading "v" per component, so release-v2.12 > release-v2.11.
            best=$(echo "$channels" | grep -E "^${fam}-${ver_re}$" | sort -Vr | head -1)
            [[ -n "$best" ]] && { echo "$best"; return 0; }
        fi
    fi


    # If no specific pattern matched, try generic patterns
    # The configured channel is still offered and nothing newer exists in its family, so it is
    # the answer. Checked before the generic patterns below because those prefer a versioned
    # channel over a rolling one: servicemeshoperator3 sits on `stable` deliberately, and
    # stable-X.Y matching first proposed stable-3.4 every run — a "latest" that
    # is_newer_channel then discards, so the report showed churn that never happened.
    if [[ -n "$current" && "$current" != "-" ]] && echo "$channels" | grep -qxF "$current"; then
        echo "$current"; return 0
    fi

    # Below here the configured channel is gone from the catalog, so a migration is needed.

    # Migration ladder, most- to least-specific. Only reached when the configured channel is no
    # longer offered, so there is no same-family answer and no current channel to keep.
    local pattern
    for pattern in '^stable-[0-9]+\.[0-9]+$' '^stable$' '^latest$'; do
        best=$(echo "$channels" | grep -E "$pattern" | sort -Vr | head -1)
        [[ -n "$best" ]] && break
    done

    # Deliberately no "first available channel" fallback. Returning an arbitrary channel made
    # the report claim a comparison that never happened — jfrog on `alpha` was printed as
    # "up to date" against itself. An empty result makes the caller print "no suitable channel",
    # which is the honest answer for a package whose channels match no known shape.

    echo "$best"
}

# The CSV at the head of a channel: the entry no other entry `replaces`. That is what a
# <label>-version pin must name — OLM resolves startingCSV within the subscribed channel, so a
# pin from a different channel cannot resolve at all.
#
# Looks in catalog.json and in a standalone <channel>.json, because packages use both layouts:
# quay-operator ships stable-3.18.json separately while most packages inline every channel.
get_channel_head() {
    local catalog_dir="$1" package="$2" channel="$3"
    local dir="$catalog_dir/configs/$package" f head
    [[ -d "$dir" ]] || return 1
    # Three layouts in the wild: a standalone <channel>.json (quay-operator), a channels/
    # subdirectory (odf-operator), and everything inlined in catalog.json (most packages).
    # Four layouts in the wild: a standalone <channel>.json (quay-operator), a channels/
    # subdirectory (odf-operator), a single channels.json holding every channel
    # (advanced-cluster-management), and everything inlined in catalog.json (most packages).
    for f in "$dir/$channel.json" "$dir/channels/$channel.json" "$dir/channels.json" \
             "$dir/channel.json" "$dir/catalog.json"; do
        [[ -f "$f" ]] || continue
        # A channel is an upgrade graph, not a list. The head is the entry that no other entry
        # supersedes — via `replaces` OR `skips`. Subtracting only `replaces` finds the chain's
        # ROOT instead: tempo-product's stable channel starts at v0.1.0-6, which nothing replaces
        # (the next entry skips it), so the pin would have been moved backwards from v0.19.0-3.
        # Version-sort what remains, because a channel can legitimately have several heads.
        head=$(jq -s -r --arg ch "$channel" '
            [.[] | select(.schema == "olm.channel" and .name == $ch)] | .[0] // empty
            | (.entries // []) as $e
            | ($e | map(.name))
              - ($e | map(.replaces) | map(select(. != null)))
              - ($e | map(.skips // []) | flatten)
            | .[]' "$f" 2>/dev/null | sort -Vr | head -1)
        [[ -n "$head" ]] && { echo "$head"; return 0; }
    done

    # catalog.yaml: same olm.channel documents, YAML-encoded (local-storage, metallb, loki,
    # cluster-logging, nmstate, nfd). jq cannot read it and the repo does not require yq, so parse
    # the one document we need with awk. `entries` precede `name` within a document, so the whole
    # document is buffered before it can be matched to the requested channel.
    if [[ -f "$dir/catalog.yaml" ]]; then
        head=$(awk -v ch="$channel" '
            /^---$/ { doc=""; next }
            { doc = doc $0 "\n" }
            /^schema: olm.channel$/ {
                if (doc ~ ("\nname: " ch "\n") || doc ~ ("^name: " ch "\n")) { print doc; exit }
            }' "$dir/catalog.yaml" 2>/dev/null | awk '
            /^- name: / { n=$3; order[++i]=n }
            /^ +replaces: / { gsub(/^ +replaces: /,""); repl[$0]=1 }
            /^ +skips:/ { insk=1; next }
            insk && /^ +- / { gsub(/^ +- /,""); repl[$0]=1; next }
            insk { insk=0 }
            END { for (k=1; k<=i; k++) if (!(order[k] in repl)) print order[k] }' | sort -Vr | head -1)
        [[ -n "$head" ]] && { echo "$head"; return 0; }
    fi
    return 1
}

# The `below` version of a hold on <label> in versions.yaml, or nothing when the label is not held.
get_version_hold() {
    local label="$1"
    awk -v label="$label" '
        /^[^[:space:]#]/ { inholds = ($0 ~ /^holds:/); held = 0; next }
        inholds && /^  - label:/ { v = $0; sub(/^  - label:[[:space:]]*/, "", v); gsub(/["'"'"']/, "", v); held = (v == label); next }
        inholds && held && /^    below:/ { v = $0; sub(/^    below:[[:space:]]*/, "", v); gsub(/["'"'"']/, "", v); print v; exit }
    ' "$PROJECT_ROOT/versions.yaml" 2>/dev/null
}

# Every CSV name in a channel, one per line, from the same catalog layouts get_channel_head reads.
get_channel_entries() {
    local catalog_dir="$1" package="$2" channel="$3"
    local dir="$catalog_dir/configs/$package" f names
    [[ -d "$dir" ]] || return 1
    for f in "$dir/$channel.json" "$dir/channels/$channel.json" "$dir/channels.json" \
             "$dir/channel.json" "$dir/catalog.json"; do
        [[ -f "$f" ]] || continue
        names=$(jq -s -r --arg ch "$channel" '
            [.[] | select(.schema == "olm.channel" and .name == $ch)] | .[0] // empty
            | (.entries // [])[] | .name' "$f" 2>/dev/null)
        [[ -n "$names" ]] && { echo "$names"; return 0; }
    done
    if [[ -f "$dir/catalog.yaml" ]]; then
        names=$(awk -v ch="$channel" '
            /^---$/ { doc=""; next }
            { doc = doc $0 "\n" }
            /^schema: olm.channel$/ {
                if (doc ~ ("\nname: " ch "\n") || doc ~ ("^name: " ch "\n")) { print doc; exit }
            }' "$dir/catalog.yaml" 2>/dev/null | awk '/^- name: / { print $3 }')
        [[ -n "$names" ]] && { echo "$names"; return 0; }
    fi
    return 1
}

# The newest CSV in a channel whose version is below a hold. A CSV name carries its version after
# the last ".v", as in cloudnative-pg.v1.31.2.
get_newest_below() {
    local catalog_dir="$1" package="$2" channel="$3" below="$4" name ver best="" best_ver=""
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        ver="${name##*.v}"
        [[ "$ver" == "$name" ]] && continue
        # Below the hold: different from it and sorting first.
        [[ "$ver" == "$below" ]] && continue
        [[ "$(printf '%s\n%s\n' "$ver" "$below" | sort -V | head -1)" == "$ver" ]] || continue
        if [[ -z "$best_ver" || "$(printf '%s\n%s\n' "$ver" "$best_ver" | sort -V | tail -1)" == "$ver" ]]; then
            best="$name"; best_ver="$ver"
        fi
    done < <(get_channel_entries "$catalog_dir" "$package" "$channel" || true)
    [[ -n "$best" ]] && { echo "$best"; return 0; }
    return 1
}

# Read the configured <label>-version pin, if any, from the same files get_current_channel scans.
get_current_version() {
    local label="$1" file cur
    while IFS= read -r file; do
        cur=$(grep -E "^[[:space:]]*${label}-version:" "$file" 2>/dev/null | head -1 | \
              sed 's/#.*$//' | sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
        if [[ -n "$cur" ]]; then echo "$cur"; return 0; fi
    done <<< "$(get_values_files)"
    # Fall back to the example files. get_values_files() skips _example*.yaml by design, but the
    # live pins live there — the curated profiles keep theirs commented out as illustrations. Only
    # mtv was caught without this, because two baremetal profiles happen to set it uncommented.
    for file in "$PROJECT_ROOT"/autoshift/values/clustersets/_example*.yaml; do
        [[ -f "$file" ]] || continue
        cur=$(grep -E "^[[:space:]]*${label}-version:" "$file" 2>/dev/null | head -1 | \
              sed 's/#.*$//' | sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
        if [[ -n "$cur" ]]; then echo "$cur"; return 0; fi
    done
    return 0
}

# Compare two channels and determine if the second is newer
# Returns 0 if channel2 > channel1, 1 otherwise
is_newer_channel() {
    local channel1="$1"
    local channel2="$2"

    # If they're the same, not newer
    [[ "$channel1" == "$channel2" ]] && return 1

    # Extract version numbers from channels like "stable-3.15" or "release-2.14"
    local ver1="" ver2=""

    # Try to extract version from channel name
    if [[ "$channel1" =~ -v?([0-9]+\.[0-9]+)$ ]]; then
        ver1="${BASH_REMATCH[1]}"
    fi
    if [[ "$channel2" =~ -v?([0-9]+\.[0-9]+)$ ]]; then
        ver2="${BASH_REMATCH[1]}"
    fi

    # If both have versions, compare them
    if [[ -n "$ver1" && -n "$ver2" ]]; then
        # Use sort -V to compare versions
        local newer
        newer=$(printf '%s\n%s\n' "$ver1" "$ver2" | sort -V | tail -1)
        if [[ "$newer" == "$ver2" && "$ver1" != "$ver2" ]]; then
            return 0  # channel2 is newer
        else
            return 1  # channel1 is newer or same
        fi
    fi

    # If only one has a version, can't reliably compare
    # If neither has version (e.g., "stable" vs "latest"), can't compare
    return 1
}

# ============================================================================
# UPDATE FUNCTIONS
# ============================================================================

# Keep versions.yaml in step with a key this script writes. A pin named like the key
# (acm-version, gitops-channel) records the value TestVersionPins expects in _example.yaml, so
# bumping the values without the pin fails CI. Keys with no pin are left alone.
sync_version_pin() {
    local pin="$1" new_value="$2" file="$PROJECT_ROOT/versions.yaml" current
    grep -qE "^  - name: ${pin}$" "$file" 2>/dev/null || return 0
    current=$(sed -n -E "/^  - name: ${pin}$/,/^  - name: /s/^    value: (.*)$/\1/p" "$file" | \
              head -1 | tr -d "'" | tr -d '"')
    [[ "$current" == "$new_value" ]] && return 0
    if $DRY_RUN; then
        echo "  Would update versions.yaml: ${pin}: $current -> $new_value"
    else
        sed -i.bak -E "/^  - name: ${pin}$/,/^  - name: /s|^    value: .*$|    value: ${new_value}|" "$file"
        rm -f "$file.bak"
    fi
    sync_pin_locations "$pin" "$new_value"
}

# Rewrite every location a pin lists, so a file the values-file updates never reach, such as the
# advanced-cluster-management bootstrap chart, moves with the pin. Each location's pattern is a
# regular expression whose first group holds the value. versions.yaml is read with awk, because
# the repo does not require yq; the rewrite needs perl, as awk has no portable capture groups.
sync_pin_locations() {
    local pin="$1" new_value="$2" file="$PROJECT_ROOT/versions.yaml" loc_file pattern
    if ! command -v perl >/dev/null 2>&1; then
        echo "  perl not found: update the locations of ${pin} in versions.yaml by hand" >&2
        return 0
    fi
    while IFS=$'\t' read -r loc_file pattern; do
        [[ -f "$PROJECT_ROOT/$loc_file" ]] || continue
        if $DRY_RUN; then
            echo "  Would update $loc_file: ${pin} -> $new_value"
            continue
        fi
        PIN_PATTERN="$pattern" PIN_VALUE="$new_value" perl -i -pe \
            'if (/$ENV{PIN_PATTERN}/) { substr($_, $-[1], $+[1] - $-[1]) = $ENV{PIN_VALUE} }' \
            "$PROJECT_ROOT/$loc_file"
    done < <(awk -v pin="$pin" '
        /^  - name: / { inpin = ($0 == "  - name: " pin); next }
        inpin && /^      - file: / { f = $0; sub(/^      - file: /, "", f); next }
        inpin && /^        pattern: / {
            p = $0; sub(/^        pattern: /, "", p)
            if (p ~ /^".*"$/) { p = substr(p, 2, length(p) - 2); gsub(/\\\\/, "\\", p) }
            else if (p ~ /^'"'"'.*'"'"'$/) { p = substr(p, 2, length(p) - 2) }
            print f "\t" p
        }' "$file")
}

# Update a channel in autoshift values files
update_autoshift_channel() {
    local label="$1"
    local new_channel="$2"
    local updated=0

    while IFS= read -r file; do
        if grep -q "${label}-channel:" "$file" 2>/dev/null; then
            if $DRY_RUN; then
                local current
                current=$(grep -E "^[[:space:]]*${label}-channel:" "$file" | head -1 | \
                          sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
                if [[ -n "$current" ]] && [[ "$current" != "$new_channel" ]]; then
                    echo "  Would update $file: ${label}-channel: $current -> $new_channel"
                    updated=1
                fi
            else
                sed -i.bak "s/\(${label}-channel:\)[[:space:]]*.*/\1 ${new_channel}/" "$file"
                rm -f "$file.bak"
                updated=1
            fi
        fi
    done < <(get_update_files)
    sync_version_pin "${label}-channel" "$new_channel"
    sync_channel_default "$label" "$new_channel"

    return $updated
}

# Move the built-in channel of the operator-install caller that reads autoshift.io/<label>-channel.
# A cluster without the label installs that default, and TestOperatorChannelDefaults fails when it
# disagrees with _example.yaml.
sync_channel_default() {
    local label="$1" new_channel="$2" caller current
    for caller in "$PROJECT_ROOT"/policies/*/*/manifests/operator-install/kustomization.yaml; do
        grep -q "autoshift.io/${label}-channel\" | default \"" "$caller" 2>/dev/null || continue
        current=$(sed -n "s@.*autoshift.io/${label}-channel\" | default \"\([^\"]*\)\".*@\1@p" "$caller" | head -1)
        [[ "$current" == "$new_channel" ]] && continue
        if $DRY_RUN; then
            echo "  Would update ${caller#"$PROJECT_ROOT"/}: default ${label}-channel: $current -> $new_channel"
        else
            sed -i.bak "s@\(autoshift.io/${label}-channel\" | default \"\)[^\"]*\"@\1${new_channel}\"@" "$caller"
            rm -f "$caller.bak"
        fi
    done
}

# Report values files whose <label>-channel disagrees with the channel we settled on.
#
# get_current_channel() returns the FIRST match from get_values_files(), which deliberately skips
# _example*.yaml. A stale example therefore never surfaced: mtv-channel sat at release-v2.9 in
# _example.yaml while every curated profile said release-v2.11, and the script reported "up to
# date" for months. _example*.yaml is the reference users copy from and the file the label
# contract checks, so drift there matters more than in any single profile.
channels_out_of_sync() {
    local label="$1" want="$2" f cur
    for f in "$PROJECT_ROOT"/autoshift/values/clustersets/*.yaml \
             "$PROJECT_ROOT"/autoshift/values/clusters/*.yaml; do
        [[ -f "$f" ]] || continue
        # Strip any trailing comment before reading the value: several profiles park a channel
        # as `dev-spaces-channel: '' #stable`, i.e. deliberately unset with the intended value
        # noted alongside. Without this the comment is read as the value and reported as drift.
        cur=$(grep -E "^[[:space:]]*${label}-channel:" "$f" 2>/dev/null | head -1 | \
              sed 's/#.*$//' | sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
        [[ -n "$cur" && "$cur" != "$want" ]] && echo "${f#$PROJECT_ROOT/}|$cur"
    done
    return 0
}

# Write <label>-version across the same files update_autoshift_channel writes. The pin documents
# the starting CSV for the channel it sits beside, so it moves with the channel; consumers keep
# their own values files and are unaffected.
update_autoshift_version() {
    local label="$1" new_version="$2" file current updated=0
    while IFS= read -r file; do
        grep -qE "^[[:space:]]*#?[[:space:]]*${label}-version:" "$file" 2>/dev/null || continue
        current=$(grep -E "^[[:space:]]*#?[[:space:]]*${label}-version:" "$file" | head -1 | \
                  sed 's/#.*$//' | sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | xargs)
        if $DRY_RUN; then
            [[ -n "$current" && "$current" != "$new_version" ]] && {
                echo "  Would update $file: ${label}-version: $current -> $new_version"; updated=1; }
        else
            # Keep a commented pin commented: hub.yaml parks examples as `# quay-version: ...`.
            sed -i.bak -E "s|^([[:space:]]*#?[[:space:]]*${label}-version:)[[:space:]]*.*|\1 '${new_version}'|" "$file"
            rm -f "$file.bak"; updated=1
            # A config.<key>.versions allow-list or startingCSV that named the old label value
            # moves with it, or the allow-list pins the operator behind its own channel.
            # TestConfigVersionPinsMatchLabels checks the result.
            if [[ -n "$current" && "$current" != "$new_version" ]]; then
                local old_re
                old_re=$(printf '%s' "$current" | sed -e 's/[.+]/\\&/g')
                sed -i.bak -E "s#^([[:space:]]*(- |startingCSV:[[:space:]]*))'${old_re}'#\1'${new_version}'#" "$file"
                rm -f "$file.bak"
            fi
        fi
    done < <(get_update_files)
    sync_version_pin "${label}-version" "$new_version"
    return $updated
}

# Update policy helm chart values.yaml
update_policy_channel() {
    local label="$1"
    local new_channel="$2"
    local updated=0

    local file
    file=$(get_policy_file_for_label "$label")

    if [[ -n "$file" ]] && [[ -f "$file" ]] && grep -qE "^[[:space:]]+channel:" "$file" 2>/dev/null; then
        if $DRY_RUN; then
            local current
            current=$(grep -E "^[[:space:]]+channel:" "$file" | head -1 | \
                      sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
            if [[ -n "$current" ]] && [[ "$current" != "$new_channel" ]]; then
                echo "  Would update $file: channel: $current -> $new_channel"
                updated=1
            fi
        else
            sed -i.bak "s/^\([[:space:]]*channel:\)[[:space:]]*.*/\1 ${new_channel}/" "$file"
            rm -f "$file.bak"
            updated=1
        fi
    fi

    return $updated
}

# Get current channel for a label
get_current_channel() {
    local label="$1"
    local current=""

    # Check autoshift values files first
    while IFS= read -r file; do
        current=$(grep -E "^[[:space:]]*${label}-channel:" "$file" 2>/dev/null | head -1 | \
                  sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
        if [[ -n "$current" ]]; then
            echo "$current"
            return 0
        fi
    # here-string (not process substitution) so the early `return 0` above doesn't abandon a
    # still-writing producer — that leaves a closed pipe and emits "echo: write error: Broken pipe".
    done <<< "$(get_values_files)"

    # Check policy values file
    local policy_file
    policy_file=$(get_policy_file_for_label "$label")
    if [[ -n "$policy_file" ]] && [[ -f "$policy_file" ]]; then
        current=$(grep -E "^[[:space:]]+channel:" "$policy_file" 2>/dev/null | head -1 | \
                  sed 's/.*:[[:space:]]*//' | tr -d "'" | tr -d '"' | tr -d '\r' | xargs)
        if [[ -n "$current" ]]; then
            echo "$current"
            return 0
        fi
    fi

    echo ""
}

# ============================================================================
# MAIN
# ============================================================================

main() {
    check_requirements

    log "AutoShift Operator Channel Updater (Dynamic Discovery)"
    echo ""

    # Build operator mappings from values files (no hardcoding!)
    log "Building operator mappings from subscription-name entries..."
    build_operator_mappings

    local discovered_labels
    discovered_labels=$(get_discovered_labels)
    local label_count
    label_count=$(echo "$discovered_labels" | wc -w | tr -d ' ')
    success "Found $label_count operators: $discovered_labels"
    echo ""

    # Extract or use cached catalogs (one per unique source)
    ensure_all_catalogs
    echo ""

    # Track updates
    local updates_available=0
    local updates_made=0

    log "Checking operator channels..."
    echo ""

    printf "%-35s %-20s %-20s %s\n" "OPERATOR" "CURRENT" "LATEST" "STATUS"
    printf "%s\n" "$(printf '=%.0s' {1..90})"

    for label in $discovered_labels; do
        # Get package name for this label
        local package
        package=$(get_package_for_label "$label")

        if [[ -z "$package" ]]; then
            printf "%-35s %-20s %-20s %s\n" "$label" "-" "-" "${YELLOW}no package mapping${NC}"
            continue
        fi

        # Get the correct catalog for this operator's source
        local source catalog_dir
        source=$(get_source_for_label "$label")
        catalog_dir=$(get_catalog_dir_for_source "$source")

        if [[ -z "$catalog_dir" ]]; then
            printf "%-35s %-20s %-20s %s\n" "$package" "-" "-" "${YELLOW}no catalog for source: ${source}${NC}"
            continue
        fi

        # Get channels for this package from catalog
        local channels
        channels=$(get_channels "$catalog_dir" "$package" || true)
        if [[ -z "$channels" ]]; then
            printf "%-35s %-20s %-20s %s\n" "$package" "-" "-" "${YELLOW}not in catalog${NC}"
            continue
        fi

        # Current channel first: get_best_channel uses it to stay in the same channel family.
        local current_channel
        current_channel=$(get_current_channel "$label")
        [[ -z "$current_channel" ]] && current_channel="-"

        # Get the best channel
        local best_channel
        best_channel=$(get_best_channel "$channels" "$package" "$current_channel")
        if [[ -z "$best_channel" ]]; then
            printf "%-35s %-20s %-20s %s\n" "$package" "-" "-" "${YELLOW}no suitable channel${NC}"
            continue
        fi

        # Compare and update
        if [[ "$current_channel" == "$best_channel" ]]; then
            # Matching the first curated profile is not enough — check every values file.
            local drift
            drift=$(channels_out_of_sync "$label" "$best_channel")
            if [[ -n "$drift" ]]; then
                printf "%-35s %-20s %-20s %s\n" "$package" "$current_channel" "$best_channel" "${YELLOW}drift${NC}"
                while IFS='|' read -r dfile dchan; do
                    [[ -z "$dfile" ]] && continue
                    echo "    $dfile has ${label}-channel: $dchan"
                done <<< "$drift"
                updates_available=1
                if ! $CHECK_ONLY; then
                    update_autoshift_channel "$label" "$best_channel" || true
                    if ! $DRY_RUN; then
                        ((updates_made++)) || true
                    fi
                fi
            else
                printf "%-35s %-20s %-20s %s\n" "$package" "$current_channel" "$best_channel" "${GREEN}up to date${NC}"
            fi
        elif [[ "$current_channel" == "-" ]]; then
            printf "%-35s %-20s %-20s %s\n" "$package" "$current_channel" "$best_channel" "${CYAN}not configured${NC}"
        elif is_newer_channel "$current_channel" "$best_channel"; then
            printf "%-35s %-20s %-20s %s\n" "$package" "$current_channel" "$best_channel" "${YELLOW}update available${NC}"
            updates_available=1

            if ! $CHECK_ONLY; then
                # || true prevents set -e from exiting (return 1 means "updated")
                update_autoshift_channel "$label" "$best_channel" || true
                update_policy_channel "$label" "$best_channel" || true
                if ! $DRY_RUN; then
                    ((updates_made++)) || true
                fi
            fi
        else
            # best_channel differs but is not newer - current channel is preferred, don't downgrade
            printf "%-35s %-20s %-20s %s\n" "$package" "$current_channel" "$best_channel" "${GREEN}up to date${NC} (keeping current channel)"
        fi

        # Reconcile the <label>-version pin to the head of whatever channel is now configured.
        # The pin documents the starting CSV for the channel beside it, so it is always the
        # channel head — not merely "not contradictory". Checking only for a major.minor
        # contradiction missed 27 of 33 operators, because a bare `stable` channel has no version
        # to contradict and a rolling stable-v1 matches v1.15.1 on its first component.
        # Consumers keep their own values files and are unaffected.
        local eff_channel="$current_channel" pin head hold
        [[ "$current_channel" == "-" ]] && eff_channel="$best_channel"
        if is_newer_channel "$current_channel" "$best_channel"; then eff_channel="$best_channel"; fi
        pin=$(get_current_version "$label")
        hold=$(get_version_hold "$label")
        if [[ -n "$pin" ]]; then
            # A held operator moves to the newest CSV below the hold in versions.yaml instead.
            if [[ -n "$hold" ]]; then
                head=$(get_newest_below "$catalog_dir" "$package" "$eff_channel" "$hold" || true)
            else
                head=$(get_channel_head "$catalog_dir" "$package" "$eff_channel" || true)
            fi
            if [[ -z "$head" ]]; then
                printf "  %-33s %-20s %-20s %s\n" "  version pin" "${pin:0:20}" "-" "${YELLOW}head unresolved for ${eff_channel}${hold:+ below $hold}${NC}"
            elif [[ "$head" != "$pin" ]]; then
                local target="channel head"
                [[ -n "$hold" ]] && target="newest below $hold"
                printf "  %-33s %-20s %-20s %s\n" "  version pin" "${pin:0:20}" "${head:0:20}" "${YELLOW}-> ${target}${NC}"
                updates_available=1
                if ! $CHECK_ONLY; then
                    update_autoshift_version "$label" "$head" || true
                    if ! $DRY_RUN; then ((updates_made++)) || true; fi
                fi
            fi
        fi

    done

    echo ""

    if $CHECK_ONLY; then
        if [[ $updates_available -eq 1 ]]; then
            warn "Updates are available. Run without --check to apply."
            exit 1
        else
            success "All operator channels are up to date."
            exit 0
        fi
    elif $DRY_RUN; then
        if [[ $updates_available -eq 1 ]]; then
            echo ""
            warn "Dry run mode - no changes made. Run without --dry-run to apply updates."
        else
            success "All operator channels are up to date."
        fi
    else
        if [[ $updates_made -gt 0 ]]; then
            success "Updated $updates_made operator channel(s)."
        else
            success "All operator channels are up to date."
        fi
    fi
}

main "$@"
