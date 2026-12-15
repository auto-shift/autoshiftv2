#!/bin/bash
# AutoShift Operator Policy Generator
# Generates standardized operator installation policies for AutoShift
#
# Usage: ./scripts/generate-operator-policy.sh <component-name> <operator-name> [options]
# Example: ./scripts/generate-operator-policy.sh cert-manager cert-manager
# Example: ./scripts/generate-operator-policy.sh metallb metallb-operator --source community-operators

set -e

# Colors for output (enabled if stdout or stderr is a terminal)
if [[ -t 1 ]] || [[ -t 2 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    NC=''
fi

# Default values
DEFAULT_SOURCE="redhat-operators"
DEFAULT_SOURCE_NAMESPACE="openshift-marketplace"
DEFAULT_CHANNEL="stable"
DEFAULT_VERSION=""  # Optional version pinning

# Parse arguments
COMPONENT_NAME=""
SUBSCRIPTION_NAME=""  # Required field
SOURCE="$DEFAULT_SOURCE"
SOURCE_NAMESPACE="$DEFAULT_SOURCE_NAMESPACE"
CHANNEL=""  # Required field (no default)
VERSION="$DEFAULT_VERSION"
TARGET_NAMESPACE=""  # Required field (no default)
NAMESPACE_SCOPED=false
ADD_TO_AUTOSHIFT=false
SHOW_INTEGRATION=false
VALUES_FILES=""  # Empty means all values files
SHORT_NAME=""  # Optional abbreviation used in the policy name instead of the component name
UNINSTALL=true  # Scaffold the teardown policies (autoshift.io/<component>: uninstall | uninstall-operands)
UNINSTALL_ONLY_DIR=""  # Add the teardown policies to this existing operator policy directory
LABEL_PREFIX=""  # autoshift.io/<prefix> label key; the component name unless read from an existing policy
# Label prefixes whose operator runs the policies themselves. Their teardown would remove the
# controller carrying it out, or the hub every other cluster is managed from.
NO_UNINSTALL_PREFIXES="acm global-hub gitops"

# Longest Policy name the validation suite accepts (tools/internal/resolver/policy_name_test.go).
# With a 20-character policy namespace it reaches ACM's 62-character limit for the replicated
# policy name on a managed cluster.
MAX_POLICY_NAME_LEN=40

usage() {
    echo "Usage: $0 <component-name> <subscription-name> --channel <channel> --namespace <namespace> [options]"
    echo "       $0 --uninstall-only <policy-dir>"
    echo ""
    echo "Arguments:"
    echo "  component-name     Kebab-case name for the AutoShift policy (e.g., cert-manager)"
    echo "  subscription-name  Operator subscription name (e.g., cert-manager-operator)"
    echo ""
    echo "Required Options:"
    echo "  --channel CHANNEL         Operator channel (e.g., stable, fast, candidate)"
    echo "  --namespace NAMESPACE     Target namespace for operator installation"
    echo ""
    echo "Optional:"
    echo "  --source SOURCE           Operator catalog source (default: $DEFAULT_SOURCE)"
    echo "  --source-namespace NS     Source namespace (default: $DEFAULT_SOURCE_NAMESPACE)"
    echo "  --version VERSION         Pin to specific operator version (CSV name, optional)"
    echo "  --namespace-scoped        Add targetNamespaces for namespace-scoped operators"
    echo "  --short-name NAME         Abbreviation used in the policy name, policy-NAME-operator-install,"
    echo "                            in place of the component name (e.g., acs, virt, nfd, rhtas). The"
    echo "                            directory and labels keep the component name. Needed when the policy"
    echo "                            name would exceed $MAX_POLICY_NAME_LEN characters"
    echo "  --no-uninstall            Skip the teardown policies that run on autoshift.io/<component>:"
    echo "                            uninstall or uninstall-operands. Use for operators that must never be"
    echo "                            torn down this way, such as OpenShift GitOps"
    echo "  --uninstall-only DIR      Add the teardown policies to an existing operator policy directory,"
    echo "                            reading every parameter from its manifests/operator-install caller."
    echo "                            Takes no other arguments"
    echo "  --add-to-autoshift        Add labels to AutoShift values files (default: all files)"
    echo "  --values-files FILES      Comma-separated list of values files to update; bare name (e.g., 'hub,sbx')
                            looks in autoshift/values/clustersets/; or pass a relative path
                            (e.g., 'autoshift/values/mysite.yaml') for non-standard layouts"
    echo "  --show-integration        Show manual integration instructions"
    echo "  --help                    Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0 cert-manager cert-manager-operator --channel stable --namespace cert-manager"
    echo "  $0 metallb metallb-operator --channel stable --namespace metallb-system --source community-operators --version metallb-operator.v0.14.8"
    echo "  $0 compliance compliance-operator --channel stable --namespace openshift-compliance --namespace-scoped"
    echo "  $0 node-feature-discovery nfd --channel stable --namespace openshift-nfd --short-name nfd"
    echo "  $0 sealed-secrets sealed-secrets-operator --channel stable --namespace sealed-secrets --add-to-autoshift"
    echo "  $0 cert-manager cert-manager-operator --channel stable --namespace cert-manager --version cert-manager.v1.14.4 --add-to-autoshift"
    echo "  $0 --uninstall-only policies/stable/node-feature-discovery"
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --source)
            SOURCE="$2"
            shift 2
            ;;
        --source-namespace)
            SOURCE_NAMESPACE="$2"
            shift 2
            ;;
        --channel)
            CHANNEL="$2"
            shift 2
            ;;
        --version)
            VERSION="$2"
            shift 2
            ;;
        --namespace)
            TARGET_NAMESPACE="$2"
            shift 2
            ;;
        --namespace-scoped)
            NAMESPACE_SCOPED=true
            shift
            ;;
        --short-name)
            SHORT_NAME="$2"
            shift 2
            ;;
        --no-uninstall)
            UNINSTALL=false
            shift
            ;;
        --uninstall-only)
            UNINSTALL_ONLY_DIR="${2%/}"
            shift 2
            ;;
        --add-to-autoshift)
            ADD_TO_AUTOSHIFT=true
            shift
            ;;
        --values-files)
            VALUES_FILES="$2"
            ADD_TO_AUTOSHIFT=true  # --values-files implies --add-to-autoshift
            shift 2
            ;;
        --show-integration)
            SHOW_INTEGRATION=true
            shift
            ;;
        --help)
            usage
            exit 0
            ;;
        -*)
            echo -e "${RED}Error: Unknown option $1${NC}"
            usage
            exit 1
            ;;
        *)
            if [[ -z "$COMPONENT_NAME" ]]; then
                COMPONENT_NAME="$1"
            elif [[ -z "$SUBSCRIPTION_NAME" ]]; then
                SUBSCRIPTION_NAME="$1"
            else
                echo -e "${RED}Error: Too many positional arguments${NC}"
                usage
                exit 1
            fi
            shift
            ;;
    esac
done

# --uninstall-only: read the parameters from the existing operator-install caller, so the checks
# below and the templates see the same values a scaffold of this policy would have used.
if [[ -n "$UNINSTALL_ONLY_DIR" ]]; then
    if [[ -n "$COMPONENT_NAME" || "$UNINSTALL" != "true" || "$ADD_TO_AUTOSHIFT" == "true" ]]; then
        echo -e "${RED}Error: --uninstall-only takes a policy directory and no other arguments${NC}"
        exit 1
    fi
    caller="$UNINSTALL_ONLY_DIR/manifests/operator-install/kustomization.yaml"
    if [[ ! -f "$caller" || ! -f "$UNINSTALL_ONLY_DIR/policy-generator-config.yaml" ]]; then
        echo -e "${RED}Error: $UNINSTALL_ONLY_DIR is not an operator policy: no $caller or policy-generator-config.yaml${NC}"
        exit 1
    fi
    # The default of the hub-template lookup for autoshift.io/<prefix>-<suffix>.
    caller_default() {
        sed -n -e "s@.*autoshift.io/[a-z0-9-]*-$1\" | default \"\([^\"]*\)\".*@\1@p" "$caller" | head -1
    }
    COMPONENT_NAME=$(basename "$UNINSTALL_ONLY_DIR")
    LABEL_PREFIX=$(sed -n -e 's@.*autoshift.io/\([a-z0-9-]*\)-subscription-name".*@\1@p' "$caller" | head -1)
    SUBSCRIPTION_NAME=$(caller_default subscription-name)
    CHANNEL=$(caller_default channel)
    SOURCE=$(caller_default source)
    SOURCE_NAMESPACE=$(caller_default source-namespace)
    TARGET_NAMESPACE=$(awk '/^    valuesInline:/ { v=1 } v && /^      namespace:/ { print $2; exit }' "$caller")
    SHORT_NAME=$(sed -n -e 's/.*name: policy-\([a-z0-9-]*\)-operator-install$/\1/p' "$UNINSTALL_ONLY_DIR/policy-generator-config.yaml" | head -1)
    missing=""
    for v in LABEL_PREFIX SUBSCRIPTION_NAME CHANNEL SOURCE SOURCE_NAMESPACE TARGET_NAMESPACE SHORT_NAME; do
        [[ -z "${!v}" ]] && missing="$missing $v"
    done
    if [[ -n "$missing" ]]; then
        echo -e "${RED}Error: could not read$missing from $caller or the policy-generator-config.yaml${NC}"
        echo "Add the teardown by hand, copying policies/stable/quay."
        exit 1
    fi
    for p in $NO_UNINSTALL_PREFIXES; do
        if [[ "$LABEL_PREFIX" == "$p" ]]; then
            echo -e "${RED}Error: autoshift.io/$LABEL_PREFIX must never be torn down through its own label${NC}"
            echo "Its operator runs the policies, or the hub, that the teardown depends on."
            exit 1
        fi
    done
    if grep -q "name: policy-$SHORT_NAME-remove-operands" "$UNINSTALL_ONLY_DIR/policy-generator-config.yaml"; then
        echo -e "${RED}Error: $UNINSTALL_ONLY_DIR already has its teardown policies${NC}"
        exit 1
    fi
fi
LABEL_PREFIX="${LABEL_PREFIX:-$COMPONENT_NAME}"

# Validate required arguments
if [[ -z "$COMPONENT_NAME" || -z "$SUBSCRIPTION_NAME" ]]; then
    echo -e "${RED}Error: Component name and subscription name are required${NC}"
    usage
    exit 1
fi

if [[ -z "$CHANNEL" ]]; then
    echo -e "${RED}Error: Channel is required. Use --channel <channel-name>${NC}"
    usage
    exit 1
fi

if [[ -z "$TARGET_NAMESPACE" ]]; then
    echo -e "${RED}Error: Namespace is required. Use --namespace <namespace-name>${NC}"
    usage
    exit 1
fi

# Validate component name format
if [[ ! "$COMPONENT_NAME" =~ ^[a-z0-9-]+$ ]]; then
    echo -e "${RED}Error: Component name must be lowercase alphanumeric with hyphens only${NC}"
    echo "Examples: cert-manager, metallb, sealed-secrets"
    exit 1
fi

# The component as it appears in the policy (and placement) name. Defaults to the component name
# without a trailing "-operator", which the "-operator-install" suffix would otherwise repeat.
if [[ -n "$SHORT_NAME" ]]; then
    if [[ ! "$SHORT_NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        echo -e "${RED}Error: --short-name must be lowercase alphanumeric with hyphens only${NC}"
        echo "Examples: acs, virt, nfd, rhtas"
        exit 1
    fi
    POLICY_COMPONENT="$SHORT_NAME"
else
    POLICY_COMPONENT="${COMPONENT_NAME%-operator}"
fi
POLICY_NAME="policy-${POLICY_COMPONENT}-operator-install"

if (( ${#POLICY_NAME} > MAX_POLICY_NAME_LEN )); then
    max_component=$(( MAX_POLICY_NAME_LEN - ${#POLICY_NAME} + ${#POLICY_COMPONENT} ))
    echo -e "${RED}Error: Policy name '$POLICY_NAME' is ${#POLICY_NAME} characters; the limit is $MAX_POLICY_NAME_LEN${NC}"
    echo "ACM replicates each policy to managed clusters as <policy-namespace>.<policy-name>, which must"
    echo "fit in 62 characters, and the validation suite (make test) rejects longer names."
    echo "Pass --short-name with an abbreviation of at most $max_component characters. The directory and"
    echo "labels keep the name '$COMPONENT_NAME'; only the policy name changes. Existing policies abbreviate"
    echo "the same way: policy-acs-, policy-virt-, policy-nfd- and policy-rhtas-operator-install."
    exit 1
fi

# Set derived values
NAMESPACE="$TARGET_NAMESPACE"  # Use required TARGET_NAMESPACE

# Place policy in subdirectory based on catalog source
case "$SOURCE" in
    certified-operators) POLICY_SUBDIR="policies/certified" ;;
    community-operators) POLICY_SUBDIR="policies/community" ;;
    *)                   POLICY_SUBDIR="policies/stable" ;;
esac
POLICY_DIR="${POLICY_SUBDIR}/${COMPONENT_NAME}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TEMPLATE_DIR="$SCRIPT_DIR/templates"

# Convert kebab-case to camelCase for values.yaml
COMPONENT_CAMEL=$(echo "$COMPONENT_NAME" | awk -F'-' '{for(i=1;i<=NF;i++){if(i==1){printf "%s",$i}else{printf "%s%s",toupper(substr($i,1,1)),substr($i,2)}}}')

if [[ -n "$UNINSTALL_ONLY_DIR" ]]; then
    POLICY_DIR="$UNINSTALL_ONLY_DIR"
fi

# Validation checks
if [[ -z "$UNINSTALL_ONLY_DIR" && -d "$POLICY_DIR" ]]; then
    echo -e "${RED}Error: Policy directory $POLICY_DIR already exists${NC}"
    echo "Remove it first or choose a different component name"
    exit 1
fi

if [[ ! -d "$TEMPLATE_DIR" ]]; then
    echo -e "${RED}Error: Template directory $TEMPLATE_DIR not found${NC}"
    echo "Run this script from the AutoShift repository root"
    exit 1
fi

# Helper functions
log_step() {
    echo -e "${BLUE}🔧 $1${NC}"
}

log_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

log_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

log_error() {
    echo -e "${RED}❌ $1${NC}"
}

# Portable in-place sed (works on both macOS and Linux)
sed_inplace() {
    local pattern="$1"
    local file="$2"
    if [[ "$OSTYPE" == "darwin"* ]]; then
        sed -i '' "$pattern" "$file"
    else
        sed -i "$pattern" "$file"
    fi
}

# Template substitution function
substitute_template() {
    local template_file="$1"
    local output_file="$2"
    
    sed -e "s/{{COMPONENT_NAME}}/$COMPONENT_NAME/g" \
        -e "s/{{SUBSCRIPTION_NAME}}/$SUBSCRIPTION_NAME/g" \
        -e "s/{{NAMESPACE}}/$NAMESPACE/g" \
        -e "s/{{SOURCE}}/$SOURCE/g" \
        -e "s/{{SOURCE_NAMESPACE}}/$SOURCE_NAMESPACE/g" \
        -e "s/{{CHANNEL}}/$CHANNEL/g" \
        -e "s/{{VERSION}}/$VERSION/g" \
        -e "s/{{COMPONENT_CAMEL}}/$COMPONENT_CAMEL/g" \
        -e "s/{{POLICY_COMPONENT}}/$POLICY_COMPONENT/g" \
        -e "s/{{LABEL_PREFIX}}/$LABEL_PREFIX/g" \
        "$template_file" > "$output_file"
}

# Render a PolicyGenerator dir the same way the repo-server CMP / CI does: substitute ONLY the
# per-deployment ${...} tokens into a throwaway copy (never mutate the source), then run
# kustomize + the PolicyGenerator plugin. Returns 0 on success, 1 on render failure, 2 if the
# toolchain is not installed.
# Shared with the other generators and runnable on its own as `scripts/pg-render.sh <dir>`.
# Defines pg_render(); see that script for why a bare `kustomize build` cannot work here.
source "$SCRIPT_DIR/pg-render.sh"

# Validation function
validate_generated_policy() {
    log_step "Validating generated policy (PolicyGenerator render)..."

    pg_render "$POLICY_DIR"
    local rc=$?
    if [[ $rc -eq 0 ]]; then
        log_success "Policy validation passed (kustomize + PolicyGenerator)"
        return 0
    elif [[ $rc -eq 2 ]]; then
        log_warning "kustomize/PolicyGenerator not found in .tools/ — skipping render validation."
        log_warning "Install it with: make install-policy-generator"
        return 0
    else
        log_error "Generated policy fails PolicyGenerator render"
        echo "The raw kustomize command cannot be run as-is: the manifests still contain"
        echo "\${REMEDIATION}/\${EVAL_COMPLIANT} tokens that PolicyGenerator rejects. Re-run this"
        echo "script (it substitutes them internally), or validate with:"
        echo "  cd tools && go test -tags integration -count=1 ./internal/resolver/..."
        return 1
    fi
}

# Main generation function
generate_policy() {
    echo -e "${GREEN}🚀 Generating AutoShift PolicyGenerator policy for $COMPONENT_NAME...${NC}"
    echo ""
    if [[ "$POLICY_COMPONENT" != "$COMPONENT_NAME" ]]; then
        log_step "Policy name: $POLICY_NAME (directory and labels stay '$COMPONENT_NAME')"
    fi

    # Create directory structure
    log_step "Creating directory structure"
    mkdir -p "$POLICY_DIR/manifests/operator-install"
    log_success "Created $POLICY_DIR/"

    # Generate kustomization.yaml (static entrypoint)
    log_step "Generating kustomization.yaml"
    cp "$TEMPLATE_DIR/kustomization.yaml.template" "$POLICY_DIR/kustomization.yaml"
    log_success "Created kustomization.yaml"

    # Generate policy-generator-config.yaml
    log_step "Generating policy-generator-config.yaml"
    substitute_template "$TEMPLATE_DIR/pg-config-operator.yaml.template" "$POLICY_DIR/policy-generator-config.yaml"
    log_success "Created policy-generator-config.yaml"

    # Generate placement.yaml (hand-authored, referenced by the config)
    log_step "Generating placement.yaml"
    substitute_template "$TEMPLATE_DIR/placement-operator.yaml.template" "$POLICY_DIR/placement.yaml"
    log_success "Created placement.yaml"

    # Generate the operator-install caller: a nested kustomization that renders the shared
    # components/operator-install chart (which owns the OperatorPolicy + creates the namespace).
    log_step "Generating manifests/operator-install/kustomization.yaml"
    substitute_template "$TEMPLATE_DIR/manifest-operator-install-kustomization.yaml.template" "$POLICY_DIR/manifests/operator-install/kustomization.yaml"
    if [[ "$NAMESPACE_SCOPED" == "true" ]]; then
        # Own/SingleNamespace install mode: scope the OperatorGroup to the install namespace via the
        # shared component's targetNamespaces passthrough (inserted after the valuesInline namespace).
        local kfile="$POLICY_DIR/manifests/operator-install/kustomization.yaml"
        awk -v ns="$NAMESPACE" '
            { print }
            /^      namespace: / && !ins { print "      targetNamespaces:"; print "        - " ns; ins=1 }
        ' "$kfile" > "$kfile.tmp" && mv "$kfile.tmp" "$kfile"
        log_success "Created manifests/operator-install/kustomization.yaml (namespace-scoped: targetNamespaces [$NAMESPACE])"
    else
        log_success "Created manifests/operator-install/kustomization.yaml"
    fi

    if [[ "$UNINSTALL" == "true" ]]; then
        generate_uninstall
    else
        # Drop the teardown entries the config template carries, from its marker comment to the end.
        local cfg="$POLICY_DIR/policy-generator-config.yaml"
        awk '/^  # ---- Teardown\./ { exit } { print }' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
        log_step "Skipped the teardown policies (--no-uninstall)"
    fi

    # Generate README.md
    log_step "Generating README.md with configuration guidance"
    substitute_template "$TEMPLATE_DIR/README.md.template" "$POLICY_DIR/README.md"
    if [[ "$UNINSTALL" != "true" ]]; then
        # Drop the teardown section and its layout lines.
        local readme="$POLICY_DIR/README.md"
        awk '
            /^## Removing the operator/ { skip=1; next }
            skip && /^## / { skip=0 }
            skip { next }
            /placement-remove-operands|placement-operands-gone|placement-remove-operator/ { next }
            /^    (remove-operands|operands-gone|remove-operator)\// { next }
            { print }
        ' "$readme" > "$readme.tmp" && mv "$readme.tmp" "$readme"
    fi
    log_success "Created README.md"

    echo ""
}

# Teardown: three policies rendering the shared components/operator-uninstall chart, two
# placements, and a testdata stub so the operand discovery renders something in the validation suite.
generate_uninstall() {
    local part step
    log_step "Generating teardown policies (remove-operands, operands-gone, remove-operator)"
    for step in remove-operands:operands operands-gone:gone remove-operator:operator; do
        part="${step#*:}"
        step="${step%%:*}"
        mkdir -p "$POLICY_DIR/manifests/$step"
        substitute_template "$TEMPLATE_DIR/manifest-operator-uninstall-kustomization.yaml.template" \
            "$POLICY_DIR/manifests/$step/kustomization.yaml.tmp"
        sed -e "s/{{PART}}/$part/g" "$POLICY_DIR/manifests/$step/kustomization.yaml.tmp" \
            > "$POLICY_DIR/manifests/$step/kustomization.yaml"
        rm -f "$POLICY_DIR/manifests/$step/kustomization.yaml.tmp"
    done
    for step in remove-operands operands-gone; do
        substitute_template "$TEMPLATE_DIR/placement-remove-operands.yaml.template" "$POLICY_DIR/placement-$step.yaml.tmp"
        sed -e "s/{{STEP}}/$step/g" "$POLICY_DIR/placement-$step.yaml.tmp" > "$POLICY_DIR/placement-$step.yaml"
        rm -f "$POLICY_DIR/placement-$step.yaml.tmp"
    done
    substitute_template "$TEMPLATE_DIR/placement-remove-operator.yaml.template" "$POLICY_DIR/placement-remove-operator.yaml"
    log_success "Created manifests/{remove-operands,operands-gone,remove-operator}/ and their placements"

    # OLM labels each CSV-owned CRD operators.coreos.com/<package>.<namespace>, cut to 63 characters
    # with any trailing separator dropped. The stub must carry the same label to be found.
    local olm_label="${SUBSCRIPTION_NAME}.${NAMESPACE}"
    olm_label=$(printf '%s' "${olm_label:0:63}" | sed -e 's/[^a-zA-Z0-9]*$//')
    local stub="$PROJECT_ROOT/tools/testdata/${COMPONENT_NAME}-uninstall.yaml"
    if [[ -e "$stub" ]]; then
        log_warning "tools/testdata/${COMPONENT_NAME}-uninstall.yaml already exists, left as is"
    else
        substitute_template "$TEMPLATE_DIR/testdata-operator-uninstall.yaml.template" "$stub.tmp"
        sed -e "s/{{OLM_LABEL}}/$olm_label/g" "$stub.tmp" > "$stub"
        rm -f "$stub.tmp"
        log_success "Created tools/testdata/${COMPONENT_NAME}-uninstall.yaml (placeholder CRD: replace with one the CSV owns)"
    fi
}

# --uninstall-only: the teardown files, plus the teardown entries and README section a scaffold of
# this policy would carry, appended to the existing ones.
add_uninstall_to_existing() {
    echo -e "${GREEN}🚀 Adding teardown policies to $POLICY_DIR (autoshift.io/$LABEL_PREFIX)...${NC}"
    echo "   package $SUBSCRIPTION_NAME in $NAMESPACE, policies policy-$POLICY_COMPONENT-*"
    echo ""
    generate_uninstall

    local cfg="$POLICY_DIR/policy-generator-config.yaml"
    local rendered="$POLICY_DIR/.uninstall.tmp"
    substitute_template "$TEMPLATE_DIR/pg-config-operator.yaml.template" "$rendered"
    [[ -n "$(tail -c 1 "$cfg")" ]] && echo >> "$cfg"
    awk '/^  # ---- Teardown\./ { t=1 } t { print }' "$rendered" >> "$cfg"
    log_success "Appended the teardown policies to policy-generator-config.yaml"

    local readme="$POLICY_DIR/README.md"
    if [[ -f "$readme" ]] && ! grep -q "^## Removing the operator" "$readme"; then
        substitute_template "$TEMPLATE_DIR/README.md.template" "$rendered"
        [[ -n "$(tail -c 1 "$readme")" ]] && echo >> "$readme"
        echo >> "$readme"
        awk '/^## Removing the operator/ { t=1 } t && /^## / && !/^## Removing the operator/ { exit } t { print }' "$rendered" \
            | sed -e '$ { /^$/d; }' >> "$readme"
        log_success "Appended a Removing the operator section to README.md"
    fi
    rm -f "$rendered"
    echo ""
}

# Show integration instructions
show_integration_instructions() {
    echo -e "${BLUE}📋 AutoShift Integration Instructions:${NC}"
    echo ""
    echo "The policy has been created in policies/stable/$COMPONENT_NAME/."
    echo "The ApplicationSet auto-discovers policies under policies/stable/*, so no"
    echo "manual registration is needed. Commit and push to deploy."
    echo ""
}

# Add labels to AutoShift values files
add_to_autoshift_values() {
    log_step "Adding labels to AutoShift values files..."

    # Determine which values files to update
    local values_files_to_update=()
    if [[ -n "$VALUES_FILES" ]]; then
        # CLI flag: accepts bare names (looked up in clustersets/) or relative paths
        # Examples: 'hub,sbx'  OR  'autoshift/values/mysite.yaml'
        IFS=',' read -ra file_list <<< "$VALUES_FILES"
        for entry in "${file_list[@]}"; do
            entry=$(echo "$entry" | xargs)  # trim whitespace
            local resolved=""
            if [[ "$entry" == *.yaml || "$entry" == */* ]]; then
                # Treat as a path (relative to repo root)
                [[ "$entry" != autoshift/* ]] && entry="autoshift/$entry"
                resolved="$entry"
            else
                # Treat as a bare name under clustersets/
                resolved="autoshift/values/clustersets/$entry.yaml"
            fi
            if [[ -f "$resolved" ]]; then
                values_files_to_update+=("${resolved#autoshift/}")
            else
                log_warning "Values file $resolved not found, skipping"
            fi
        done
    else
        # Non-interactive (CI, scripted runs, no TTY): skip the profile picker and fall through
        # to the _example*.yaml files, which are always included below. Those are the files the
        # label contract checks, so a scaffold validates cleanly without a human at the prompt.
        if [[ ! -t 0 ]]; then
            log_step "Non-interactive run: declaring labels in _example*.yaml only"
        else
        # Interactive: let user select which values files to update
        # Search clustersets/ AND the parent values/ directory for single-file setups
        # Use newline-based find (no -print0/-z) for Git Bash compatibility
        local available_files=()
        while IFS= read -r file; do
            [[ -z "$file" ]] && continue
            # hub-minimal.yaml is intentionally restricted to gitops + acm only
            [[ "$file" == *"hub-minimal.yaml" ]] && continue
            available_files+=("${file#autoshift/}")
        done < <(find autoshift/values -name "*.yaml" -not -name "_*" 2>/dev/null | sort)

        if [[ ${#available_files[@]} -gt 0 ]]; then
            echo ""
            echo -e "${BLUE}Select values files to update (example files are always included):${NC}"
            local idx=1
            for f in "${available_files[@]}"; do
                echo "  $idx) $f"
                idx=$((idx + 1))
            done
            echo "  $idx) All of the above"
            echo ""
            read -rp "Choice (comma-separated, e.g. 1,3) [${idx}]: " files_choice
            files_choice="${files_choice:-$idx}"

            if [[ "$files_choice" -eq "$idx" ]] 2>/dev/null; then
                values_files_to_update=("${available_files[@]}")
            else
                IFS=',' read -ra chosen <<< "$files_choice"
                for c in "${chosen[@]}"; do
                    c=$(echo "$c" | xargs)
                    if [[ "$c" -ge 1 && "$c" -lt "$idx" ]] 2>/dev/null; then
                        values_files_to_update+=("${available_files[$((c - 1))]}")
                    else
                        log_warning "Invalid choice '$c', skipping"
                    fi
                done
            fi
        fi
    fi
        fi

    # Always include example files that have a labels: section
    while IFS= read -r file; do
        [[ -z "$file" ]] && continue
        grep -q "^    labels:" "$file" || continue
        values_files_to_update+=("${file#autoshift/}")
    done < <(find autoshift/values -name "_example*.yaml" 2>/dev/null | sort)

    if [[ ${#values_files_to_update[@]} -eq 0 ]]; then
        log_error "No valid values files found to update"
        return 1
    fi

    # Add labels to each values file
    local updated_count=0
    for values_file in "${values_files_to_update[@]}"; do
        local file_path="autoshift/$values_file"

        if [[ ! -f "$file_path" ]]; then
            log_warning "File $file_path not found, skipping"
            continue
        fi

        log_step "Adding labels to $values_file..."
        if add_labels_to_all_sections "$file_path"; then
            log_success "Updated $values_file"
            updated_count=$((updated_count + 1))
        else
            log_warning "No changes made to $values_file"
        fi
    done

    log_success "Labels added to $updated_count of ${#values_files_to_update[@]} values file(s)"
}


# Add labels to all sections in the values file
# Captures all section names BEFORE modifying the file to avoid read/write races
add_labels_to_all_sections() {
    local file_path="$1"
    local sections_found=""

    # Pre-capture all section names before any file modifications
    local hub_clustersets=() managed_clustersets=() active_clusters=() commented_clusters=()

    if grep -q "^hubClusterSets:" "$file_path"; then
        while IFS= read -r cs; do
            [[ -n "$cs" ]] && hub_clustersets+=("$cs")
        done < <(awk '/^hubClusterSets:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^  [a-zA-Z][^:]*:/{gsub(/:.*$/,""); gsub(/^  /,""); print}' "$file_path")
    fi

    if grep -q "^managedClusterSets:" "$file_path"; then
        while IFS= read -r cs; do
            [[ -n "$cs" ]] && managed_clustersets+=("$cs")
        done < <(awk '/^managedClusterSets:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^  [a-zA-Z][^:]*:/{gsub(/:.*$/,""); gsub(/^  /,""); print}' "$file_path")
    fi

    if grep -q "^clusters:" "$file_path"; then
        while IFS= read -r cl; do
            [[ -n "$cl" ]] && active_clusters+=("$cl")
        done < <(awk '/^clusters:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^  [a-zA-Z][^:]*:/{gsub(/:.*$/,""); gsub(/^  /,""); print}' "$file_path")
    fi

    if grep -q "^# clusters:" "$file_path"; then
        while IFS= read -r cl; do
            [[ -n "$cl" ]] && commented_clusters+=("$cl")
        done < <(awk '/^# clusters:/{f=1;next} /^[a-zA-Z]/{f=0} f && /^#   [a-zA-Z][^:]*:/{gsub(/:.*$/,""); gsub(/^#   /,""); print}' "$file_path")
    fi

    # Now apply modifications using pre-captured arrays.
    # Only count sections that were actually updated (add_labels_to_section
    # returns non-zero when it skipped, e.g. labels-line not found or duplicate).
    for cs in "${hub_clustersets[@]}"; do
        if add_labels_to_section "$file_path" "hubClusterSets" "$cs" false; then
            sections_found="$sections_found hubClusterSets/$cs"
        fi
    done
    for cs in "${managed_clustersets[@]}"; do
        if add_labels_to_section "$file_path" "managedClusterSets" "$cs" false; then
            sections_found="$sections_found managedClusterSets/$cs"
        fi
    done
    for cl in "${active_clusters[@]}"; do
        if add_labels_to_section "$file_path" "clusters" "$cl" false; then
            sections_found="$sections_found clusters/$cl"
        fi
    done
    for cl in "${commented_clusters[@]}"; do
        if add_labels_to_section "$file_path" "clusters" "$cl" true; then
            sections_found="$sections_found clusters/$cl(commented)"
        fi
    done

    if [[ -z "$sections_found" ]]; then
        log_warning "No suitable sections found in $(basename "$file_path")"
        return 1
    fi
    log_step "Added $COMPONENT_NAME labels to:$sections_found"
    return 0
}

# Add labels to a specific section/clusterset combination
add_labels_to_section() {
    local file_path="$1"
    local section_type="$2"  # hubClusterSets, managedClusterSets, clusters
    local clusterset="$3"    # hub, managed, nonprod, etc.
    local is_commented="$4"  # true/false
    
    # Check if component already exists in this section
    if check_component_exists "$file_path" "$section_type" "$clusterset" "$is_commented"; then
        log_warning "Labels for $COMPONENT_NAME already exist in $section_type/$clusterset $([ "$is_commented" == "true" ] && echo "(commented)"), skipping"
        return 1
    fi
    
    # Determine comment style: example files use banner, others use ###
    local basename_file
    basename_file=$(basename "$file_path")
    local is_example=false
    if [[ "$basename_file" == _example* ]]; then
        is_example=true
    fi

    # Convert component name to title case for banner header
    local component_title
    component_title=$(echo "$COMPONENT_NAME" | sed 's/-/ /g' | awk '{for(i=1;i<=NF;i++) $i=toupper(substr($i,1,1)) substr($i,2)}1')

    # Create labels with proper indentation and commenting
    local labels_content
    local version_line=""
    if [[ -n "$VERSION" ]]; then
        version_line="      $COMPONENT_NAME-version: '$VERSION'"
        if [[ "$is_commented" == "true" ]]; then
            version_line="#       $COMPONENT_NAME-version: '$VERSION'"
        fi
    elif [[ "$is_example" == "true" ]]; then
        # The generated OperatorPolicy always reads autoshift.io/<component>-version
        # (index .ManagedClusterLabels ... | default ""), so the key has to be declared in
        # _example*.yaml or the label contract fails with "consumed but missing". Emitted
        # empty, which the template treats as "no pin — let OLM pick". Curated profiles are
        # left alone: an empty pin there would be noise, and they are not what the
        # contract checks.
        version_line="      $COMPONENT_NAME-version: ''"
    fi

    if [[ "$is_commented" == "true" ]]; then
        labels_content="#       ### $COMPONENT_NAME
#       $COMPONENT_NAME: 'true'
#       $COMPONENT_NAME-subscription-name: $SUBSCRIPTION_NAME
#       $COMPONENT_NAME-channel: $CHANNEL
#       $COMPONENT_NAME-source: $SOURCE
#       $COMPONENT_NAME-source-namespace: $SOURCE_NAMESPACE"
        if [[ -n "$version_line" ]]; then
            labels_content="$labels_content
$version_line"
        fi
    elif [[ "$is_example" == "true" ]]; then
        labels_content="
      # =======================================================================
      # $component_title
      # =======================================================================
      $COMPONENT_NAME: 'false'
      $COMPONENT_NAME-subscription-name: $SUBSCRIPTION_NAME
      $COMPONENT_NAME-channel: $CHANNEL
      $COMPONENT_NAME-source: $SOURCE
      $COMPONENT_NAME-source-namespace: $SOURCE_NAMESPACE"
        if [[ -n "$version_line" ]]; then
            labels_content="$labels_content
$version_line"
        fi
    else
        labels_content="      ### $COMPONENT_NAME
      $COMPONENT_NAME: 'true'
      $COMPONENT_NAME-subscription-name: $SUBSCRIPTION_NAME
      $COMPONENT_NAME-channel: $CHANNEL
      $COMPONENT_NAME-source: $SOURCE
      $COMPONENT_NAME-source-namespace: $SOURCE_NAMESPACE"
        if [[ -n "$version_line" ]]; then
            labels_content="$labels_content
$version_line"
        fi
    fi
    
    # Find the labels line for this section
    local labels_line
    labels_line=$(find_labels_line "$file_path" "$section_type" "$clusterset" "$is_commented")

    if [[ -n "$labels_line" ]]; then
        # Insert the labels after the labels: line
        local temp_file
        mkdir -p "$PROJECT_ROOT/.tmp"
        temp_file="$PROJECT_ROOT/.tmp/policy-gen.$$.tmp"

        # Copy everything up to the labels line
        head -n "$labels_line" "$file_path" > "$temp_file"

        # Add the new labels
        echo "$labels_content" >> "$temp_file"

        # Add everything after the labels line
        tail -n +$((labels_line + 1)) "$file_path" >> "$temp_file"

        # Replace the original file
        mv "$temp_file" "$file_path"
        return 0
    else
        log_warning "Could not find labels: line for $section_type/$clusterset, skipping"
        return 1
    fi
}

# Check if component already exists in a section.
# Uses awk for proper section tracking — previous grep-based approach with
# fixed -A windows broke on large values files where the labels block spans
# hundreds of lines past the clusterset key.
check_component_exists() {
    local file_path="$1"
    local section_type="$2"
    local clusterset="$3"
    local is_commented="$4"

    if [[ "$is_commented" == "true" ]]; then
        awk -v sec="$section_type" -v cs="$clusterset" -v comp="$COMPONENT_NAME" '
            {
                stripped = $0
                sub(/[[:space:]]+#.*$/, "", stripped)
                sub(/[[:space:]]+$/, "", stripped)
            }
            stripped == "# " sec ":" { found_section=1; next }
            found_section && stripped == "#   " cs ":" { found_clusterset=1; next }
            found_clusterset && /^#     labels:/ { in_labels=1; next }
            in_labels && $0 ~ ("^#       " comp ":") { found=1; exit }
            /^[a-zA-Z]/ { if (in_labels) exit; found_section=0; found_clusterset=0 }
            END { if (found) exit 0; exit 1 }
        ' "$file_path"
    else
        awk -v sec="$section_type" -v cs="$clusterset" -v comp="$COMPONENT_NAME" '
            {
                stripped = $0
                sub(/[[:space:]]+#.*$/, "", stripped)
                sub(/[[:space:]]+$/, "", stripped)
            }
            stripped == sec ":" { found_section=1; next }
            found_section && stripped == "  " cs ":" { found_clusterset=1; next }
            found_clusterset && /^    labels:/ { in_labels=1; next }
            in_labels && $0 ~ ("^      " comp ":") { found=1; exit }
            /^[a-zA-Z]/ { if (in_labels) exit; found_section=0; found_clusterset=0 }
            END { if (found) exit 0; exit 1 }
        ' "$file_path"
    fi
}

# Find the last label line number in a section/clusterset (to append at bottom)
# Passes section/clusterset as awk variables (-v) to avoid regex metacharacter issues.
# Strips trailing comments/whitespace from section-header lines before matching so
# keys like `  hub:    # <-- change me` still match.
find_labels_line() {
    local file_path="$1"
    local section_type="$2"
    local clusterset="$3"
    local is_commented="$4"

    if [[ "$is_commented" == "true" ]]; then
        awk -v sec="$section_type" -v cs="$clusterset" '
            {
                stripped = $0
                sub(/[[:space:]]+#.*$/, "", stripped)
                sub(/[[:space:]]+$/, "", stripped)
            }
            stripped == "# " sec ":" { found_section=1; next }
            found_section && stripped == "#   " cs ":" { found_clusterset=1; next }
            found_clusterset && /^#     labels:/ { in_labels=1; last=NR; next }
            in_labels && /^#       / { last=NR; next }
            in_labels && /^#$/ { last=NR; next }
            in_labels { print last; in_labels=0; exit }
            /^[a-zA-Z]/ { if (in_labels) { print last; exit } found_section=0; found_clusterset=0 }
            END { if (in_labels) print last }
        ' "$file_path"
    else
        awk -v sec="$section_type" -v cs="$clusterset" '
            {
                stripped = $0
                sub(/[[:space:]]+#.*$/, "", stripped)
                sub(/[[:space:]]+$/, "", stripped)
            }
            stripped == sec ":" { found_section=1; next }
            found_section && stripped == "  " cs ":" { found_clusterset=1; next }
            found_clusterset && /^    labels:/ { in_labels=1; last=NR; next }
            in_labels && /^      / { last=NR; next }
            in_labels && /^$/ { last=NR; next }
            in_labels { print last; in_labels=0; exit }
            /^[a-zA-Z]/ { if (in_labels) { print last; exit } found_section=0; found_clusterset=0 }
            END { if (in_labels) print last }
        ' "$file_path"
    fi
}

# Main execution
main() {
    if [[ -n "$UNINSTALL_ONLY_DIR" ]]; then
        add_uninstall_to_existing
        if ! validate_generated_policy; then
            log_error "The policy no longer renders"
            exit 1
        fi
        echo -e "${BLUE}📋 Next Steps:${NC}"
        echo "1. Replace the placeholder CRD in tools/testdata/${COMPONENT_NAME}-uninstall.yaml with one the operator's CSV owns"
        echo "2. Note in README.md what deleting this operator's custom resources deletes"
        echo "3. Validate: make test"
        return
    fi
    generate_policy
    
    # Validate the generated policy
    if validate_generated_policy; then
        echo -e "${GREEN}🎉 Policy generation completed successfully!${NC}"
        echo ""
        
        # Show next steps
        echo -e "${BLUE}📋 Next Steps:${NC}"
        echo "1. Review generated files in $POLICY_DIR/"
        echo -e "2. Validate: ${YELLOW}cd tools && go test -tags integration -count=1 ./internal/resolver/...${NC}"
        echo "3. Add operator CRs as bare manifests under $POLICY_DIR/manifests/ (PG wraps them — no ConfigurationPolicy boilerplate)"
        echo "4. Validate everything: cd tools && go test -tags integration -count=1 ./internal/resolver/..."
        if [[ "$UNINSTALL" == "true" ]]; then
            echo "   Replace the placeholder CRD in tools/testdata/${COMPONENT_NAME}-uninstall.yaml with one the operator's CSV owns"
        fi
        echo "5. Commit and push — ApplicationSet auto-discovers $POLICY_SUBDIR/*"
        echo ""
        echo -e "${BLUE}📖 See $POLICY_DIR/README.md for detailed configuration guidance${NC}"
        echo ""
        
        # Add to AutoShift values files if requested
        if [[ "$ADD_TO_AUTOSHIFT" == "true" ]]; then
            echo ""
            if add_to_autoshift_values; then
                log_success "Policy integrated with AutoShift values files"
                echo ""
                echo -e "${BLUE}🚀 Integration Complete!${NC}"
                echo "Your policy is now enabled in AutoShift. Deploy AutoShift to apply changes."
            else
                log_warning "Failed to add labels to values files"
                echo ""
                echo -e "${BLUE}📋 Manual Integration Required:${NC}"
                show_integration_instructions
            fi
        fi
        
        # Show integration instructions
        if [[ "$SHOW_INTEGRATION" == "true" ]]; then
            show_integration_instructions
        fi
        
    else
        log_error "Policy generation failed validation"
        exit 1
    fi
}

# Run main function
main "$@"