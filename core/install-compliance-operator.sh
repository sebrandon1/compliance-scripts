#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

NAMESPACE=$(get_compliance_namespace)
OPERATOR_NAME="compliance-operator"
SUBSCRIPTION_NAME="compliance-operator-sub"

# shellcheck source=../versions.env
source "$SCRIPT_DIR/versions.env"

PINNED_OPERATOR_IMAGE="${RELATED_IMAGE_OPERATOR:-${IMAGE_REGISTRY}/compliance-operator:${CO_IMAGE_TAG}}"
PINNED_OPENSCAP_IMAGE="${RELATED_IMAGE_OPENSCAP:-${IMAGE_REGISTRY}/openscap-ocp:${CO_IMAGE_TAG}}"
PINNED_CONTENT_IMAGE="${RELATED_IMAGE_PROFILE:-${IMAGE_REGISTRY}/k8scontent:${CONTENT_IMAGE_TAG}}"

usage() {
	cat <<USAGE
Usage: $(basename "$0") [options]

Install the Compliance Operator into namespace '${NAMESPACE}' and ensure a usable default StorageClass.

Options:
  --co-ref <ref>                Git ref or release tag for Compliance Operator (default: latest release)
  -h, --help                    Show this help and exit

Notes:
  - The script will check for suitable storage and prompt to deploy HostPath CSI if needed.
  - Set KUBECONFIG to choose a specific cluster context, e.g.:
      KUBECONFIG=/path/to/kubeconfig $(basename "$0")
USAGE
}
while [[ $# -gt 0 ]]; do
	case "$1" in
	--co-ref)
		CO_REF="$2"
		shift 2
		;;
	-h | --help)
		usage
		exit 0
		;;
	-*)
		log_error "Unknown option: $1"
		usage
		exit 1
		;;
	*)
		log_error "Unexpected argument: $1"
		usage
		exit 1
		;;
	esac
done

# ============================================================================
# Storage Provisioner Check
# ============================================================================
log_info "Checking for suitable storage provisioner..."

# Check if hostpath CSI driver is deployed (recommended)
HOSTPATH_CSI_DEPLOYED=false
if oc get csidriver kubevirt.io.hostpath-provisioner &>/dev/null; then
	log_info "✅ KubeVirt HostPath CSI driver detected (recommended)"
	HOSTPATH_CSI_DEPLOYED=true
fi

# Check for usable StorageClass (default > crc-csi-hostpath > first available)
DEFAULT_SC=$(get_default_storage_class)

if [[ -z "$DEFAULT_SC" ]] && [[ "$HOSTPATH_CSI_DEPLOYED" == "false" ]]; then
	echo ""
	echo "════════════════════════════════════════════════════════════════════"
	echo "📦 No StorageClass detected - deploying HostPath CSI driver"
	echo "════════════════════════════════════════════════════════════════════"
	echo ""
	log_info "Deploying KubeVirt HostPath CSI driver (same as CRC uses)"
	log_info "This handles permissions correctly for restricted-v2 SCC"
	echo ""

	if [[ -x "./utilities/deploy-hostpath-csi.sh" ]]; then
		./utilities/deploy-hostpath-csi.sh
		echo ""
		log_success "HostPath CSI driver deployed!"
		log_info "Continuing with Compliance Operator installation..."
		echo ""
	else
		log_error "utilities/deploy-hostpath-csi.sh not found or not executable"
		log_info "Please run: ./utilities/deploy-hostpath-csi.sh"
		exit 1
	fi
elif [[ "$HOSTPATH_CSI_DEPLOYED" == "true" ]]; then
	log_info "✅ HostPath CSI driver already deployed"
elif [[ -n "$DEFAULT_SC" ]]; then
	log_info "Default StorageClass found: $DEFAULT_SC"
	PROVISIONER=$(oc get storageclass "$DEFAULT_SC" -o jsonpath='{.provisioner}' 2>/dev/null || echo "unknown")
	if [[ "$PROVISIONER" == "kubevirt.io.hostpath-provisioner" ]]; then
		log_info "✅ Using recommended KubeVirt HostPath CSI provisioner"
	elif [[ "$PROVISIONER" == "rancher.io/local-path" ]]; then
		log_warn "⚠️  local-path provisioner detected"
		log_warn "This may have permission issues with restricted-v2 SCC"
		log_warn "Consider running: ./utilities/deploy-hostpath-csi.sh"
	else
		log_info "Using provisioner: $PROVISIONER"
	fi
fi
echo ""

# ============================================================================
# Marketplace Health Check
# ============================================================================
log_info "Ensuring 'openshift-marketplace' is healthy before proceeding..."
if ! oc get ns openshift-marketplace &>/dev/null; then
	log_error "Namespace 'openshift-marketplace' not found. Ensure you're connected to an OpenShift cluster."
	exit 1
fi

log_info "Checking for pods in error states in 'openshift-marketplace'..."
# Only the catalog sources this script consumes matter. Other marketplace
# catalogs (e.g. an unrelated index that is restarting) must not block a
# Compliance Operator install.
MARKETPLACE_CATALOGS=("redhat-operators" "compliance-operator")

cat_pods_json() {
	local cs="$1"
	oc -n openshift-marketplace get pods -l "olm.catalogSource=$cs" -o json 2>/dev/null || echo '{"items":[]}'
}

# Pods in a permanent error state belonging to one of our catalog sources are
# fatal; pods in any other catalog only warrant a warning.
ERROR_PODS=""
for cs in "${MARKETPLACE_CATALOGS[@]}"; do
	cs_errors=$(cat_pods_json "$cs" | jq -r '
		.items[] |
		select(.metadata.deletionTimestamp == null) |
		select(.status.phase != "Succeeded" and .status.phase != "Running") |
		select(.status.containerStatuses // [] | any(.state.waiting.reason |
			test("ImagePullBackOff|ErrImagePull|CrashLoopBackOff|CreateContainerConfigError|InvalidImageName"))) |
		.metadata.name' | tr '\n' ' ' || true)
	ERROR_PODS="$ERROR_PODS $cs_errors"
done
ERROR_PODS=$(echo "$ERROR_PODS" | xargs || true)

if [[ -n "$ERROR_PODS" ]]; then
	log_error "Found pods in permanent error states in 'openshift-marketplace':"
	oc -n openshift-marketplace get pods -o wide || true
	echo ""
	echo "Pods in error state: $ERROR_PODS"
	log_error "Please resolve the pod errors above before proceeding."
	exit 1
fi

# Require at least one Ready pod per catalog source we consume, rather than
# every pod in the namespace. Catalog reconciliation briefly runs the old and
# new index pods side by side, so demanding that all of them be Ready fails
# spuriously during that window.
marketplace_catalogs_ready() {
	local cs total ready
	for cs in "${MARKETPLACE_CATALOGS[@]}"; do
		oc -n openshift-marketplace get catalogsource "$cs" &>/dev/null || continue
		total=$(oc -n openshift-marketplace get pods -l "olm.catalogSource=$cs" \
			-o jsonpath='{range .items[?(@.metadata.deletionTimestamp==null)]}{.metadata.name}{"\n"}{end}' 2>/dev/null |
			grep -c . || true)
		# No pod yet for this catalog - it has not been reconciled yet.
		[[ "${total:-0}" -eq 0 ]] && continue
		ready=$(oc -n openshift-marketplace get pods -l "olm.catalogSource=$cs" \
			-o jsonpath='{range .items[?(@.metadata.deletionTimestamp==null)]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null |
			grep -c "^True$" || true)
		if [[ "${ready:-0}" -eq 0 ]]; then
			return 1
		fi
	done
	return 0
}

# 60x10s = 10m. Index pods routinely need more than the old 5m budget on a
# freshly provisioned cluster.
if wait_for 60 10 "Waiting for marketplace catalog pods to be Ready" marketplace_catalogs_ready; then
	log_info "Marketplace catalog pods are Ready"
fi

if ! marketplace_catalogs_ready; then
	log_error "No Ready pod found for one of: ${MARKETPLACE_CATALOGS[*]}"
	log_error "Current pod statuses:"
	oc -n openshift-marketplace get pods -o wide || true
	exit 1
fi

CO_REPO_OWNER="ComplianceAsCode"
CO_REPO_NAME="compliance-operator"
# Allow environment override via COMPLIANCE_OPERATOR_REF
CO_REF="${CO_REF:-${COMPLIANCE_OPERATOR_REF:-}}"
# Allow forcing community operator via USE_COMMUNITY_OPERATOR=true
USE_COMMUNITY="${USE_COMMUNITY_OPERATOR:-false}"

# ============================================================================
# Red Hat Certified Operator Check
# ============================================================================
# Prefer the Red Hat certified operator over the community version when available.
# The certified operator is more stable and doesn't use :latest (dev) images.
USE_REDHAT_OPERATOR=false

if [[ "$USE_COMMUNITY" == "true" ]]; then
	log_info "USE_COMMUNITY_OPERATOR=true - skipping Red Hat certified operator check"
else
	log_info "Checking for Red Hat certified operator availability..."

	# Check if redhat-operators catalog source exists
	if oc get catalogsource redhat-operators -n openshift-marketplace &>/dev/null; then
		log_info "✅ redhat-operators catalog is available"

		# Check if compliance-operator package is available from redhat-operators
		RH_PACKAGE=$(oc get packagemanifests -n openshift-marketplace compliance-operator \
			-o jsonpath='{.status.catalogSource}' 2>/dev/null || true)

		if [[ "$RH_PACKAGE" == "redhat-operators" ]]; then
			log_info "✅ Compliance Operator available from Red Hat certified catalog"
			USE_REDHAT_OPERATOR=true
		elif [[ -n "$RH_PACKAGE" ]]; then
			# Package exists but from different catalog - check if redhat-operators has it too
			RH_CHECK=$(oc get packagemanifests -n openshift-marketplace -o json 2>/dev/null |
				jq -r '.items[] | select(.metadata.name=="compliance-operator" and .status.catalogSource=="redhat-operators") | .metadata.name' || true)
			if [[ -n "$RH_CHECK" ]]; then
				log_info "✅ Compliance Operator available from Red Hat certified catalog"
				USE_REDHAT_OPERATOR=true
			fi
		fi
	else
		# Check if redhat-operators is disabled in OperatorHub config
		RH_DISABLED=$(oc get operatorhub cluster -o jsonpath='{.status.sources[?(@.name=="redhat-operators")].disabled}' 2>/dev/null || true)
		if [[ "$RH_DISABLED" == "true" ]]; then
			log_warn "redhat-operators catalog is disabled in OperatorHub"
			log_info "To enable: oc patch operatorhub cluster --type=merge -p '{\"spec\":{\"sources\":[{\"name\":\"redhat-operators\",\"disabled\":false}]}}'"
			log_info "Falling back to community operator..."
		else
			log_info "redhat-operators catalog not found, using community operator"
		fi
	fi
fi

# ============================================================================
# ARM Architecture Check
# ============================================================================
log_info "Checking cluster architecture..."
ARM_NODES=$(oc get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}' 2>/dev/null | tr ' ' '\n' | grep -c "arm64" || true)
ARM_NODES=${ARM_NODES:-0}

if [[ "$ARM_NODES" -gt 0 ]]; then
	log_info "Detected $ARM_NODES ARM64 node(s) in cluster"
	ARM_CLUSTER=true
else
	log_info "Detected x86_64 cluster"
	ARM_CLUSTER=false
fi

if [[ -z "$CO_REF" ]]; then
	log_info "Resolving latest $CO_REPO_OWNER/$CO_REPO_NAME release tag from GitHub..."
	CO_REF=$("$SCRIPT_DIR/scripts/detect-co-release.sh" || true)
fi

if [[ -z "$CO_REF" ]]; then
	log_warn "Could not detect the latest release (network/rate limit); falling back to 'master'. Pass --co-ref or set CO_REF to pin."
	CO_REF="master"
else
	log_info "Using Compliance Operator ref: $CO_REF"
fi

# ============================================================================
# ARM Compatibility Check
# ============================================================================
if [[ "$ARM_CLUSTER" == "true" ]]; then
	# Check if version is earlier than v1.7.0 (which don't support ARM)
	# v1.7.0+ supports ARM64 (v1.7.0, v1.8.x, etc.)
	if [[ "$CO_REF" =~ ^v1\.[0-6]\..*$ ]]; then
		echo ""
		echo "════════════════════════════════════════════════════════════════════"
		echo "❌ ERROR: ARM64 Incompatibility Detected"
		echo "════════════════════════════════════════════════════════════════════"
		echo ""
		echo "Compliance Operator $CO_REF does not support ARM64 architecture."
		echo ""
		echo "Your cluster has $ARM_NODES ARM64 node(s)."
		echo ""
		echo "Options:"
		echo "  1. Use v1.7.0 or later (ARM64-compatible versions):"
		echo "     CO_REF=v1.7.0 $0"
		echo "     CO_REF=v1.8.2 $0"
		echo ""
		echo "  2. Use an x86_64 cluster"
		echo ""
		exit 1
	else
		log_info "✅ Version $CO_REF is compatible with ARM64"
	fi
fi

BASE_RAW="https://raw.githubusercontent.com/$CO_REPO_OWNER/$CO_REPO_NAME/$CO_REF"

log_info "Creating namespace: $NAMESPACE"
oc apply -f "$BASE_RAW/config/ns/ns.yaml"

log_info "Compliance Operator will use default SCCs (restricted-v2)"
# DO NOT grant anyuid or privileged to compliance service accounts!
# The operator needs restricted-v2 SCC which auto-assigns UIDs from namespace range
# Granting anyuid/privileged breaks pods with runAsNonRoot: true

# ============================================================================
# Install Operator - Red Hat Certified or Community
# ============================================================================
if [[ "$USE_REDHAT_OPERATOR" == "true" ]]; then
	echo ""
	echo "════════════════════════════════════════════════════════════════════"
	echo "📦 Installing Red Hat Certified Compliance Operator"
	echo "════════════════════════════════════════════════════════════════════"
	echo ""
	log_info "Using Red Hat certified operator from redhat-operators catalog"
	log_info "This is more stable than the community version"
	echo ""

	# Create OperatorGroup
	log_info "Creating OperatorGroup"
	cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: compliance-operator
  namespace: $NAMESPACE
spec:
  targetNamespaces:
  - $NAMESPACE
EOF

	# Create Subscription to Red Hat certified operator
	log_info "Creating Subscription to Red Hat certified operator"
	cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: $SUBSCRIPTION_NAME
  namespace: $NAMESPACE
spec:
  channel: stable
  installPlanApproval: Automatic
  name: $OPERATOR_NAME
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

else
	echo ""
	echo "════════════════════════════════════════════════════════════════════"
	echo "📦 Installing Community Compliance Operator"
	echo "════════════════════════════════════════════════════════════════════"
	echo ""
	log_info "Using community operator from upstream catalog"
	log_info "Using catalog image tag: $CO_REF"
	echo ""

	# Determine catalog image: try upstream ghcr.io first, fall back to mirror
	CATALOG_IMAGE="ghcr.io/complianceascode/compliance-operator-catalog:$CO_REF"
	MIRROR_IMAGE="${IMAGE_REGISTRY}/compliance-operator-catalog:$CO_REF"

	log_info "Checking if upstream catalog image is available..."
	if command -v skopeo &>/dev/null && skopeo inspect --raw --no-creds "docker://$CATALOG_IMAGE" &>/dev/null 2>&1; then
		log_info "Using upstream catalog image: $CATALOG_IMAGE"
	elif command -v skopeo &>/dev/null && skopeo inspect --raw --no-creds "docker://$MIRROR_IMAGE" &>/dev/null 2>&1; then
		log_info "Upstream image not found, using mirror: $MIRROR_IMAGE"
		CATALOG_IMAGE="$MIRROR_IMAGE"
	else
		log_warn "skopeo not available to verify images, using mirror: $MIRROR_IMAGE"
		CATALOG_IMAGE="$MIRROR_IMAGE"
	fi

	create_catalogsource() {
		log_info "Creating CatalogSource with master node tolerations"
		cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: compliance-operator
  namespace: openshift-marketplace
spec:
  displayName: Compliance Operator Upstream
  image: $CATALOG_IMAGE
  publisher: github.com/complianceascode/compliance-operator
  sourceType: grpc
  grpcPodConfig:
    tolerations:
    - key: node-role.kubernetes.io/master
      operator: Exists
      effect: NoSchedule
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
EOF
	}

	catalog_is_ready() {
		local state
		state=$(oc get catalogsource compliance-operator -n openshift-marketplace -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || echo "")
		[[ "$state" == "READY" ]]
	}

	CATALOG_READY=false
	for catalog_attempt in 1 2; do
		create_catalogsource

		log_info "Waiting for CatalogSource to be READY (attempt $catalog_attempt/2)..."
		if wait_for 45 10 "Waiting for CatalogSource to be READY" catalog_is_ready; then
			log_info "CatalogSource is READY"
			CATALOG_READY=true
			break
		fi

		if [[ $catalog_attempt -lt 2 ]]; then
			log_warn "CatalogSource not READY after ~7.5 minutes, deleting and recreating..."
			oc delete catalogsource compliance-operator -n openshift-marketplace --ignore-not-found=true 2>/dev/null || true
			sleep 15
		fi
	done

	if [[ "$CATALOG_READY" != "true" ]]; then
		log_error "CatalogSource did not become READY after 2 attempts. Checking status..."
		echo ""
		echo "CatalogSource details:"
		oc describe catalogsource compliance-operator -n openshift-marketplace || true
		echo ""
		echo "CatalogSource pod status:"
		oc get pods -n openshift-marketplace -l olm.catalogSource=compliance-operator || true
		echo ""
		echo "Pod logs (if available):"
		oc logs -n openshift-marketplace -l olm.catalogSource=compliance-operator --tail=50 || true
		exit 1
	fi

	log_info "Creating OperatorGroup"
	oc apply -f "$BASE_RAW/config/catalog/operator-group.yaml"

	log_info "Creating Subscription for Community Compliance Operator"
	oc apply -f "$BASE_RAW/config/catalog/subscription.yaml"

	log_info "Patching Subscription with extended bundle unpack timeout (30m)"
	oc patch subscription "$SUBSCRIPTION_NAME" -n "$NAMESPACE" --type merge \
		-p '{"spec":{"config":{"env":[],"bundleUnpackTimeout":"30m"}}}' 2>/dev/null || true
fi

log_info "Waiting for Subscription to populate installedCSV..."
csv_is_populated() {
	CSV=$(oc get subscription "$SUBSCRIPTION_NAME" -n "$NAMESPACE" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
	[[ -n "$CSV" ]]
}
if wait_for 45 10 "Waiting for installedCSV" csv_is_populated; then
	log_info "Found installedCSV: $CSV"
else
	log_error "installedCSV was not populated. Exiting."
	exit 1
fi

log_info "Waiting for ClusterServiceVersion ($CSV) to be succeeded..."
csv_is_succeeded() {
	PHASE=$(oc get clusterserviceversion "$CSV" -n "$NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)
	[[ "$PHASE" == "Succeeded" ]]
}
if wait_for 45 10 "ClusterServiceVersion phase" csv_is_succeeded; then
	log_info "ClusterServiceVersion $CSV is Succeeded."
else
	log_error "ClusterServiceVersion $CSV did not reach Succeeded phase. Exiting."
	exit 1
fi

log_success "Compliance Operator installed successfully."
oc get pods -n "$NAMESPACE"

# ============================================================================
# RBAC Fix: Ensure compliance-operator can create Jobs
# ============================================================================
# The upstream operator RBAC is missing 'create' permission for Jobs which
# prevents scans from launching. This supplements the missing permissions.
log_info "Applying supplemental RBAC for Job creation..."
cat <<EOF | oc apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: compliance-operator-job-permissions
  namespace: $NAMESPACE
rules:
- apiGroups:
  - batch
  resources:
  - jobs
  verbs:
  - create
  - delete
  - get
  - list
  - watch
  - update
  - patch
EOF

cat <<EOF | oc apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: compliance-operator-job-permissions
  namespace: $NAMESPACE
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: compliance-operator-job-permissions
subjects:
- kind: ServiceAccount
  name: compliance-operator
  namespace: $NAMESPACE
EOF
log_info "✅ Supplemental RBAC applied"

# ============================================================================
# CRD Updates - Ensure CRDs have all required fields
# ============================================================================
# Update ComplianceScan CRD from the same release tag to keep CRD/operator in sync.
# Using 'master' branch CRD can introduce fields the operator binary doesn't recognize.
log_info "Updating ComplianceScan CRD from $CO_REF..."
SCAN_CRD_URL="https://raw.githubusercontent.com/ComplianceAsCode/compliance-operator/$CO_REF/config/crd/bases/compliance.openshift.io_compliancescans.yaml"
if oc apply -f "$SCAN_CRD_URL" 2>/dev/null; then
	log_info "✅ ComplianceScan CRD updated from $CO_REF"
else
	log_warn "Could not update ComplianceScan CRD from $CO_REF - scans may get stuck in PENDING"
fi

# ============================================================================
# CustomRule CRD Check and Installation
# ============================================================================
log_info "Checking for CustomRule CRD..."
if ! oc get crd customrules.compliance.openshift.io &>/dev/null; then
	log_warn "CustomRule CRD not found - attempting to install it..."

	# Try to apply from the same ref we're using for the operator
	CRD_URL="$BASE_RAW/deploy/crds/compliance.openshift.io_customrules.yaml"
	log_info "Attempting to apply CustomRule CRD from: $CRD_URL"

	if oc apply -f "$CRD_URL" 2>/dev/null; then
		log_success "✅ CustomRule CRD installed successfully"
	else
		log_warn "Failed to apply from $CRD_URL, trying fallback locations..."

		# Try alternate paths that might exist
		# Note: The correct path is config/crd/bases/ (not deploy/crds/)
		FALLBACK_URLS=(
			"https://raw.githubusercontent.com/$CO_REPO_OWNER/$CO_REPO_NAME/master/config/crd/bases/compliance.openshift.io_customrules.yaml"
			"https://raw.githubusercontent.com/ComplianceAsCode/compliance-operator/master/config/crd/bases/compliance.openshift.io_customrules.yaml"
			"https://raw.githubusercontent.com/openshift/compliance-operator/master/config/crd/bases/compliance.openshift.io_customrules.yaml"
		)

		CRD_APPLIED=false
		for URL in "${FALLBACK_URLS[@]}"; do
			log_info "Trying: $URL"
			if oc apply -f "$URL" 2>/dev/null; then
				log_success "✅ CustomRule CRD installed from fallback location"
				CRD_APPLIED=true
				break
			fi
		done

		if [[ "$CRD_APPLIED" == "false" ]]; then
			log_warn "⚠️  Could not install CustomRule CRD from any known location"
			log_warn "The operator may restart with cache sync errors"
			log_warn "You can manually apply it later with:"
			echo "  oc apply -f https://raw.githubusercontent.com/ComplianceAsCode/compliance-operator/master/deploy/crds/compliance.openshift.io_customrules.yaml"
		fi
	fi

	# Verify the CRD was installed
	if oc get crd customrules.compliance.openshift.io &>/dev/null; then
		log_info "✅ CustomRule CRD is now present"
	fi
else
	log_info "✅ CustomRule CRD already exists"
fi
echo ""

log_info "Waiting up to 5m for non-completed pods in '$NAMESPACE' to be Ready..."
# Clean up any leftover storage probe pods first
oc -n "$NAMESPACE" delete pod -l app=co-storage-probe --ignore-not-found=true >/dev/null 2>&1 || true

wait_for_compliance_pods_ready() {
	local pods
	pods=$(oc -n "$NAMESPACE" get pods \
		-o jsonpath='{range .items[?(@.status.phase!="Succeeded")]}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' 2>/dev/null |
		grep -v "co-storage-probe" || true)
	[[ -z "$pods" ]] && return 0
	while IFS= read -r line; do
		local pod_name
		pod_name=$(echo "$line" | awk '{print $1}')
		[[ -z "$pod_name" ]] && continue
		if oc -n "$NAMESPACE" get pod "$pod_name" &>/dev/null; then
			if ! oc -n "$NAMESPACE" get pod "$pod_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q "True"; then
				return 1
			fi
		fi
	done <<<"$pods"
	return 0
}
if wait_for 60 10 "Waiting for pods to be Ready" wait_for_compliance_pods_ready; then
	log_info "All pods in '$NAMESPACE' are Ready"
fi

# Final status check
log_info "Final pod status in '$NAMESPACE':"
oc -n "$NAMESPACE" get pods -o wide 2>/dev/null || true

profilebundles_are_valid() {
	local ocp4_status rhcos4_status
	ocp4_status=$(oc get profilebundle ocp4 -n "$NAMESPACE" -o jsonpath='{.status.dataStreamStatus}' 2>/dev/null || echo "")
	rhcos4_status=$(oc get profilebundle rhcos4 -n "$NAMESPACE" -o jsonpath='{.status.dataStreamStatus}' 2>/dev/null || echo "")
	[[ "$ocp4_status" == "VALID" && "$rhcos4_status" == "VALID" ]]
}

# Deleting the parser pods forces a fresh schedule and content-image pull. This
# is what recovers a parser stuck in Init:CrashLoopBackOff after a cold or
# rate-limited anonymous pull, which no amount of waiting will fix.
restart_profile_parsers() {
	local pods
	pods=$(oc -n "$NAMESPACE" get pods --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null |
		grep -- '-openshift-compliance-pp' | awk '{print "pod/"$1}' || true)
	if [[ -z "$pods" ]]; then
		return 0
	fi
	log_warn "Restarting profile parser pods to force a fresh content-image pull..."
	# shellcheck disable=SC2086
	oc -n "$NAMESPACE" delete $pods --ignore-not-found=true --wait=false 2>/dev/null || true
}

# Wait for both ProfileBundles to be VALID, giving the parsers one restart and
# a second full budget before giving up.
wait_for_profilebundles() {
	local description="$1"
	# 60x10s = 10m: a cold content-image pull can outlast the old 5m budget.
	if wait_for 60 10 "$description" profilebundles_are_valid; then
		return 0
	fi
	log_warn "$description timed out; restarting profile parsers and waiting once more"
	restart_profile_parsers
	wait_for 60 10 "$description (after parser restart)" profilebundles_are_valid
}

log_info "Waiting for ProfileBundles to become VALID..."
if wait_for_profilebundles "Waiting for ProfileBundles to be VALID"; then
	log_info "All ProfileBundles are VALID"
else
	log_warn "ProfileBundles are not VALID yet; continuing"
fi

log_info "ProfileBundle status:"
oc get profilebundles -n "$NAMESPACE" -o wide 2>/dev/null || true

# ============================================================================
# Pin All Operator Images
# ============================================================================
# Override the 3 RELATED_IMAGE env vars on the operator deployment to use
# our pinned images instead of upstream :latest rolling tags.
log_info "Pinning operator images for reproducible scanning..."
log_info "  RELATED_IMAGE_OPERATOR=$PINNED_OPERATOR_IMAGE"
log_info "  RELATED_IMAGE_OPENSCAP=$PINNED_OPENSCAP_IMAGE"
log_info "  RELATED_IMAGE_PROFILE=$PINNED_CONTENT_IMAGE"

oc set env deployment/compliance-operator -n "$NAMESPACE" \
	RELATED_IMAGE_OPERATOR="$PINNED_OPERATOR_IMAGE" \
	RELATED_IMAGE_OPENSCAP="$PINNED_OPENSCAP_IMAGE" \
	RELATED_IMAGE_PROFILE="$PINNED_CONTENT_IMAGE" 2>/dev/null || log_warn "Could not set image env vars on deployment"

oc patch profilebundle ocp4 -n "$NAMESPACE" --type merge \
	-p "{\"spec\":{\"contentImage\":\"$PINNED_CONTENT_IMAGE\"}}" 2>/dev/null || true
oc patch profilebundle rhcos4 -n "$NAMESPACE" --type merge \
	-p "{\"spec\":{\"contentImage\":\"$PINNED_CONTENT_IMAGE\"}}" 2>/dev/null || true

log_info "Waiting for operator to restart with pinned images..."
oc rollout status deployment/compliance-operator -n "$NAMESPACE" --timeout=120s 2>/dev/null || true

log_info "Waiting for ProfileBundles to re-parse..."
if wait_for_profilebundles "Waiting for ProfileBundles to re-parse"; then
	log_info "ProfileBundles re-parsed with pinned content"
else
	log_warn "ProfileBundles did not re-parse; continuing"
fi
echo ""

# ============================================================================
# Content Image Tracking
# ============================================================================
# Resolve the content image digest and mirror it to the configured registry with
# a traceable tag so we can reproduce scans with the exact same content later.
log_info "Resolving content image details..."
CONTENT_IMAGE=$(oc get profilebundle ocp4 -n "$NAMESPACE" -o jsonpath='{.spec.contentImage}' 2>/dev/null || echo "")

if [[ -n "$CONTENT_IMAGE" ]] && command -v skopeo &>/dev/null; then
	INSPECT_JSON=$(skopeo inspect --override-arch amd64 --override-os linux "docker://$CONTENT_IMAGE" 2>/dev/null || echo "{}")
	CONTENT_DIGEST=$(echo "$INSPECT_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('Digest',''))" 2>/dev/null || echo "")
	CONTENT_REVISION=$(echo "$INSPECT_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('Labels',{}).get('org.opencontainers.image.revision',''))" 2>/dev/null || echo "")

	if [[ -n "$CONTENT_DIGEST" ]]; then
		DIGEST_TAG="${CONTENT_DIGEST#sha256:}"
		DIGEST_TAG="${DIGEST_TAG:0:12}"
		log_info "Content image: $CONTENT_IMAGE"
		log_info "Content digest: $CONTENT_DIGEST"
		if [[ -n "$CONTENT_REVISION" ]]; then
			log_info "Content revision (source commit): $CONTENT_REVISION"
		fi

		MIRROR_CONTENT_IMAGE="${IMAGE_REGISTRY}/k8scontent:${DIGEST_TAG}"
		log_info "Mirroring content image to $MIRROR_CONTENT_IMAGE for reproducibility..."
		if skopeo copy --all "docker://$CONTENT_IMAGE" "docker://$MIRROR_CONTENT_IMAGE" 2>/dev/null; then
			log_success "Content image mirrored to $MIRROR_CONTENT_IMAGE"
		else
			log_warn "Could not mirror content image (check ${IMAGE_REGISTRY} credentials)"
		fi
	else
		log_warn "Could not resolve content image digest"
	fi
else
	log_warn "Skipping content image tracking (missing skopeo or content image not found)"
fi
echo ""

log_info "Profile parser pods should be using 'restricted-v2' SCC"
log_info "You can verify with: oc get pods -n $NAMESPACE -o custom-columns=NAME:.metadata.name,SCC:.metadata.annotations.'openshift\.io/scc'"

log_info "To schedule a periodic compliance scan, run:"
echo "  ./core/apply-periodic-scan.sh"
