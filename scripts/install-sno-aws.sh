#!/bin/bash
# Manually install a single-node OpenShift (SNO) cluster on AWS via IPI.
#
# Cluster: skaufman-sno, OCP 4.22 latest stable, x86 SNO (CNV development).
#   - Installer is auto-downloaded from the mirror's stable-4.22 client channel.
#   - Release payload: quay.io/openshift-release-dev/ocp-release:<version>-x86_64.
#   - m6i.2xlarge control plane, no GPU; OpenShift Virtualization (CNV) will be
#     installed on the cluster for VM-based testing.
#
# Based on the testjose2 install-config with SNO fixes:
#   1. compute replicas 0 (the installer rejects 1 control-plane replica +
#      compute replicas; a single control plane requires zero compute at install)
#   2. no GPU instance type - the SNO is control-plane only; all GPU workloads
#     run on the bare-metal worker that joins later
#
# Usage:
#   scripts/install-sno-aws.sh                # create the cluster (default)
#   scripts/install-sno-aws.sh install        # same as above
#   scripts/install-sno-aws.sh destroy        # tear the cluster down
#   scripts/install-sno-aws.sh label-worker   # label SNO node with worker role (post-install)
#   scripts/install-sno-aws.sh info           # print kubeconfig path, API URL, credentials
#   scripts/install-sno-aws.sh download       # (re)fetch the latest stable installer only
#
# Settings can be overridden via environment variables, e.g.:
#   CLUSTER_NAME=my-sno INSTANCE_TYPE=m6i.xlarge scripts/install-sno-aws.sh
#
# NOTE: no secrets are stored in this script; the pull secret and SSH public key
# are read from local files at runtime. The install directory (default
# <script dir>/<cluster-name>) contains the kubeconfig and pull secret copy -
# keep this whole directory out of any git repo.

set -euo pipefail

# --- Configuration -----------------------------------------------------------

CLUSTER_NAME="${CLUSTER_NAME:-skaufman-sno}"
BASE_DOMAIN="${BASE_DOMAIN:-ecoeng-nvidia.devcluster.openshift.com}"
REGION="${REGION:-us-west-2}"
# SNO is control-plane only. x86_64 cluster end-to-end: amd64 control plane
# with no GPU; the x86_64 BM GPU worker joins later as a day-2 worker (from
# @enothen), keeping the cluster single-architecture. All GPU workloads and
# CNV VMs with GPU passthrough run on that worker.
INSTANCE_TYPE="${INSTANCE_TYPE:-m6i.2xlarge}"          # x86, SNO minimum: 8 vCPU
ARCHITECTURE="${ARCHITECTURE:-amd64}"                  # control-plane pool arch

# OpenShift version: latest stable of the 4.22.z line, amd64 payload.
# CNV development target: OCP 4.22 latest stable, x86 SNO.
OCP_CHANNEL="${OCP_CHANNEL:-stable-4.22}"              # mirror client channel alias
PAYLOAD_FLAVOR="${PAYLOAD_FLAVOR:-x86_64}"             # e.g. ocp-release:4.22.22-x86_64

# Linux platform derived from the cluster architecture (used for oc release
# extraction filters and podman --platform when running the ccoctl container).
case "$ARCHITECTURE" in
    amd64) PLATFORM_OS="linux/amd64" ;;
    arm64) PLATFORM_OS="linux/arm64" ;;
    *) echo "ERROR: unsupported ARCHITECTURE '$ARCHITECTURE'" >&2; exit 1 ;;
esac
RELEASE_IMAGE="${RELEASE_IMAGE:-}"                     # explicit payload; default resolved from channel

# Credentials: the Red Hat 'aws login' console session (login_session) provides
# only temporary STS credentials, which openshift-install rejects for the CCO's
# default (mint) credentials mode. Therefore the cluster is installed with
# credentialsMode: Manual and the required IAM users/policies are pre-created
# with ccoctl (run via podman using the same session credentials) - the same
# pattern the other clusters in this account were installed with.
CREDENTIALS_MODE="${CREDENTIALS_MODE:-Manual}"

# Installer binary and cluster directories. Defaults to a "clusters" dir next to
# the script; if the script lives inside a git checkout, falls back to
# ~/clusters so kubeconfig/secrets/installers never land in a repo work tree.
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if git -C "$_script_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _default_root="$HOME/clusters"
else
    _default_root="$_script_dir"
fi
TOOLS_ROOT="${TOOLS_ROOT:-$_default_root/tools}"
OPENSHIFT_INSTALL="${OPENSHIFT_INSTALL:-}"

# Your own credentials (NOT the ones from jose's config)
PULL_SECRET_FILE="${PULL_SECRET_FILE:-$HOME/.kube/skaufman-pull-secret.txt}"
SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/.ssh/id_rsa.pub}"

# Install directory - never inside a git repo (contains kubeconfig etc.)
INSTALL_ROOT="${INSTALL_ROOT:-$_default_root}"
INSTALL_DIR="$INSTALL_ROOT/$CLUSTER_NAME"

MIRROR_BASE="https://mirror.openshift.com/pub/openshift-v4/clients/ocp"
RELEASE_REGISTRY="quay.io/openshift-release-dev/ocp-release"

# IAM prep (ccoctl) work lives here; the x86_64 payload variant ($PAYLOAD_FLAVOR)
# is used to fetch credentials-requests and the CCO image (arch-independent
# content, run as a linux/amd64 container on this arm64 Mac via qemu emulation).
IAM_ROOT="$_default_root/iam"
IAM_DIR="$IAM_ROOT/$CLUSTER_NAME"

# --- Helpers --------------------------------------------------------------------

resolve_latest_stable() {
    local version
    version="$(curl -sf "$MIRROR_BASE/$OCP_CHANNEL/release.txt" | awk '/^Name:/ {print $2}')"
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "ERROR: could not resolve latest stable version from $OCP_CHANNEL" >&2
        return 1
    fi
    echo "$version"
}

resolve_installer() {
    if [[ -n "$OPENSHIFT_INSTALL" ]]; then
        return 0
    fi

    local version
    version="$(resolve_latest_stable)"

    if [[ ! -x "$TOOLS_ROOT/$version/openshift-install" ]]; then
        echo "Downloading openshift-install $version ($OCP_CHANNEL, mac-arm64)..."
        mkdir -p "$TOOLS_ROOT/$version"
        local tmp
        tmp="$(mktemp -d)"
        curl -fL "$MIRROR_BASE/$OCP_CHANNEL/openshift-install-mac-arm64.tar.gz" -o "$tmp/installer.tar.gz"
        tar -xzf "$tmp/installer.tar.gz" -C "$TOOLS_ROOT/$version"
        rm -rf "$tmp"
    fi

    OPENSHIFT_INSTALL="$TOOLS_ROOT/$version/openshift-install"
    echo "Using installer: $OPENSHIFT_INSTALL"
}

resolve_release_image() {
    # Explicit RELEASE_IMAGE wins; otherwise use the multi-arch payload matching
    # the channel's latest stable version.
    if [[ -n "$RELEASE_IMAGE" ]]; then
        echo "$RELEASE_IMAGE"
        return 0
    fi

    local version
    version="$(resolve_latest_stable)"

    if [[ -z "$PAYLOAD_FLAVOR" ]]; then
        echo "$RELEASE_REGISTRY:$version"
    else
        echo "$RELEASE_REGISTRY:$version-$PAYLOAD_FLAVOR"
    fi
}

# Export the aws login console session credentials into the environment as
# regular STS env vars, so the installer/ccoctl pick them up via EnvProvider.
# If static AWS_* env vars are already set (e.g. an installer access key),
# they win. An empty AWS_SESSION_TOKEN is dropped - it confuses the AWS SDKs
# when static keys are used.
export_session_creds() {
    if [[ -z "${AWS_SESSION_TOKEN:-}" ]]; then
        unset AWS_SESSION_TOKEN 2>/dev/null || true
    fi

    if [[ -n "${AWS_ACCESS_KEY_ID:-}" ]]; then
        return 0
    fi
    eval "$(aws configure export-credentials --format env)"
}

# Authenticate podman to quay.io using the quay.io entry of the pull secret
# (needed because component images in ocp-v4.0-art-dev require authentication).
podman_login_quay() {
    local auth user pass
    auth="$(jq -r '.auths["quay.io"].auth // empty' "$PULL_SECRET_FILE" | base64 -d)" || true
    if [[ -z "${auth:-}" ]]; then
        echo "WARNING: no quay.io entry in pull secret - podman may fail to pull component images" >&2
        return 0
    fi
    user="${auth%%:*}"
    pass="${auth#*:}"
    echo "$pass" | podman login quay.io -u "$user" --password-stdin >/dev/null
}

# Prepare IAM for Manual credentials mode:
#   1. extract the AWS CredentialsRequests from the release payload (filtered to
#      what this cluster actually needs via --included + the install config)
#   2. run 'ccoctl aws create-all' in a container (ccoctl is a linux binary),
#      creating the per-component IAM users/policies and the Secret manifests
prepare_iam() {
    local version
    version="$(resolve_latest_stable)"

    local extract_payload="$RELEASE_REGISTRY:$version-$PAYLOAD_FLAVOR"
    local payload_tag="$version-$PAYLOAD_FLAVOR"

    # --included filtering needs the install config
    if [[ ! -f "$INSTALL_DIR/install-config.yaml" ]]; then
        generate_install_config
    fi

    # IAM cache is version/arch-specific: wipe it when the payload tag changes
    # (a missing stamp also counts as a mismatch - the cache predates stamping)
    local cache_stamp="$IAM_DIR/credrequests/.payload-version"
    if [[ "$(cat "$cache_stamp" 2>/dev/null)" != "$payload_tag" ]]; then
        echo "IAM cache stale or unstamped for $payload_tag; refreshing"
        rm -rf "$IAM_DIR/credrequests" "$IAM_DIR/ccoctl-out"
        mkdir -p "$IAM_DIR/ccoctl-out"
    fi

    if [[ ! -d "$IAM_DIR/credrequests" ]] || ! ls "$IAM_DIR/credrequests"/*.yaml >/dev/null 2>&1; then
        echo "Extracting AWS credentials requests from $extract_payload..."
        mkdir -p "$IAM_DIR/credrequests"
        oc adm release extract \
            --credentials-requests --cloud=aws --included \
            --install-config="$INSTALL_DIR/install-config.yaml" \
            --filter-by-os="$PLATFORM_OS" \
            --to="$IAM_DIR/credrequests" "$extract_payload"
        echo "$payload_tag" > "$cache_stamp"
    fi

    if ls "$IAM_DIR/ccoctl-out/manifests"/*.yaml >/dev/null 2>&1; then
        echo "ccoctl output already present in $IAM_DIR/ccoctl-out - skipping IAM creation"
        return 0
    fi

    echo "Resolving cloud-credential-operator image..."
    local cco_image
    cco_image="$(oc adm release info --image-for cloud-credential-operator "$extract_payload")"

    echo "Running ccoctl aws create-all (cluster name prefix: $CLUSTER_NAME)..."
    mkdir -p "$IAM_DIR/ccoctl-out"
    export_session_creds
    podman_login_quay
    podman run --rm \
        --platform "$PLATFORM_OS" \
        -v "$IAM_DIR:/work" -w /work \
        --entrypoint /usr/bin/ccoctl \
        --env AWS_ACCESS_KEY_ID --env AWS_SECRET_ACCESS_KEY ${AWS_SESSION_TOKEN:+--env AWS_SESSION_TOKEN} \
        "$cco_image" aws create-all \
        --name="$CLUSTER_NAME" \
        --region="$REGION" \
        --credentials-requests-dir=/work/credrequests \
        --output-dir=/work/ccoctl-out

    echo "IAM users/policies created; secret manifests in $IAM_DIR/ccoctl-out/manifests"
}

# Best-effort IAM teardown (run after destroying the cluster).
delete_iam() {
    local version
    version="$(resolve_latest_stable)"
    local extract_payload="$RELEASE_REGISTRY:$version-$PAYLOAD_FLAVOR"

    local cco_image
    cco_image="$(oc adm release info --image-for cloud-credential-operator "$extract_payload")"

    export_session_creds
    podman_login_quay
    podman run --rm \
        --platform "$PLATFORM_OS" \
        -v "$IAM_DIR:/work" -w /work \
        --entrypoint /usr/bin/ccoctl \
        --env AWS_ACCESS_KEY_ID --env AWS_SECRET_ACCESS_KEY ${AWS_SESSION_TOKEN:+--env AWS_SESSION_TOKEN} \
        "$cco_image" aws delete \
        --name="$CLUSTER_NAME" \
        --region="$REGION"
}

preflight() {
    local failed=0

    if [[ ! -r "$PULL_SECRET_FILE" ]] || ! jq -e . "$PULL_SECRET_FILE" >/dev/null 2>&1; then
        echo "ERROR: pull secret file missing or not valid JSON: $PULL_SECRET_FILE" >&2
        failed=1
    fi

    if [[ ! -r "$SSH_KEY_FILE" ]]; then
        echo "ERROR: SSH public key file not readable: $SSH_KEY_FILE" >&2
        failed=1
    fi

    if ! command -v aws >/dev/null 2>&1; then
        echo "ERROR: aws CLI not found in PATH" >&2
        failed=1
    fi

    if [[ $failed -ne 0 ]]; then
        exit 1
    fi
}

# --- Install config generation ------------------------------------------------

generate_install_config() {
    local pull_secret ssh_key
    pull_secret="$(jq -c . "$PULL_SECRET_FILE")"
    ssh_key="$(cat "$SSH_KEY_FILE")"

    mkdir -p "$INSTALL_DIR"

    # openshift-install consumes (deletes) install-config.yaml; keep a backup copy
    if [[ -f "$INSTALL_DIR/install-config.yaml" ]]; then
        cp "$INSTALL_DIR/install-config.yaml" "$INSTALL_DIR/install-config.yaml.bak"
    fi

    cat > "$INSTALL_DIR/install-config.yaml" << EOF
apiVersion: v1
baseDomain: ${BASE_DOMAIN}
credentialsMode: ${CREDENTIALS_MODE}
compute:
- architecture: ${ARCHITECTURE}
  hyperthreading: Enabled
  name: worker
  platform: {}
  replicas: 0
controlPlane:
  architecture: ${ARCHITECTURE}
  hyperthreading: Enabled
  name: master
  platform:
    aws:
      type: ${INSTANCE_TYPE}
  replicas: 1
metadata:
  name: ${CLUSTER_NAME}
networking:
  clusterNetwork:
  - cidr: 10.128.0.0/14
    hostPrefix: 23
  machineNetwork:
  - cidr: 10.0.0.0/16
  networkType: OVNKubernetes
  serviceNetwork:
  - 172.30.0.0/16
platform:
  aws:
    region: ${REGION}
    vpc: {}
publish: External
pullSecret: '${pull_secret}'
sshKey: |
  ${ssh_key}
EOF

    echo "Generated $INSTALL_DIR/install-config.yaml (backup: install-config.yaml.bak)"
}

# --- Commands ------------------------------------------------------------------

cmd_download() {
    resolve_installer
    "$OPENSHIFT_INSTALL" version
}

cmd_install() {
    preflight
    resolve_installer

    if [[ -f "$INSTALL_DIR/metadata.json" ]]; then
        if [[ -d "$INSTALL_DIR/manifests" ]]; then
            # metadata + manifests exist but install never completed: resume.
            echo "Found existing install state in $INSTALL_DIR - resuming cluster creation."
            run_create_cluster
            return
        fi
        echo "ERROR: cluster metadata already exists in $INSTALL_DIR - an install may be in progress or complete." >&2
        echo "       Use '$0 destroy' first, or set CLUSTER_NAME to a new name." >&2
        exit 1
    fi

    # Fail fast on AWS credentials before touching the config
    echo "Checking AWS credentials (region $REGION)..."
    aws sts get-caller-identity --region "$REGION" >/dev/null || {
        echo "ERROR: AWS credentials not valid for region $REGION" >&2; exit 1;
    }

    local release_image
    release_image="$(resolve_release_image)"
    echo "Release payload: $release_image"

    # Install config first: prepare_iam uses it for --included filtering
    generate_install_config

    # credentialsMode: Manual requires pre-created IAM (ccoctl)
    if [[ "$CREDENTIALS_MODE" == "Manual" ]]; then
        prepare_iam
    fi

    echo ""
    echo "Generating cluster manifests..."
    OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="$release_image" \
        "$OPENSHIFT_INSTALL" create manifests --dir "$INSTALL_DIR" --log-level=info

    if [[ "$CREDENTIALS_MODE" == "Manual" ]]; then
        echo "Copying ccoctl secret manifests into $INSTALL_DIR/manifests/"
        cp "$IAM_DIR"/ccoctl-out/manifests/*.yaml "$INSTALL_DIR/manifests/"
    fi

    run_create_cluster
}

# OCP Manual(CloudToken) credentials-mode pitfall (observed on 5.0.1): the OIDC
# bucket keeps ccoctl's bootstrap signing key while the API server signs
# service-account tokens with its own keys, and the token audience (the issuer
# URL) is not in the provider's client ID list. Every operator's
# AssumeRoleWithWebIdentity then fails with InvalidIdentityToken and cluster
# initialization times out. Fix: publish the cluster's live JWKS to the bucket
# and register the audience; operators self-heal within minutes.
fix_oidc_jwks() {
    local kubeconfig="$INSTALL_DIR/auth/kubeconfig"
    [[ -f "$kubeconfig" ]] || return 0

    local jwks="/tmp/${CLUSTER_NAME}-jwks.json"
    if ! KUBECONFIG="$kubeconfig" oc get --raw /openid/v1/jwks > "$jwks" 2>/dev/null; then
        echo "WARNING: could not fetch cluster JWKS - skipping OIDC fix" >&2
        return 0
    fi

    local account
    account="$(aws sts get-caller-identity --query Account --output text)"

    echo "Publishing live cluster JWKS to the OIDC bucket and registering the audience..."
    aws s3 cp "$jwks" "s3://${CLUSTER_NAME}-oidc/keys.json" \
        --content-type application/json --cache-control no-cache
    aws iam add-client-id-to-open-id-connect-provider \
        --open-id-connect-provider-arn "arn:aws:iam::${account}:oidc-provider/${CLUSTER_NAME}-oidc.s3.${REGION}.amazonaws.com" \
        --client-id "https://${CLUSTER_NAME}-oidc.s3.${REGION}.amazonaws.com" 2>/dev/null || true
}

run_create_cluster() {
    local release_image
    release_image="$(resolve_release_image)"

    echo ""
    echo "Installing SNO cluster '$CLUSTER_NAME' (this takes ~30-45 minutes)..."
    echo "Log: $INSTALL_DIR/.openshift_install.log"
    echo ""

    export_session_creds
    if ! OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="$release_image" \
        "$OPENSHIFT_INSTALL" create cluster --dir "$INSTALL_DIR" --log-level=info; then
        echo "WARNING: create cluster reported an error - applying OIDC fix and attempting recovery" >&2
    fi

    fix_oidc_jwks || true

    OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="$release_image" \
        "$OPENSHIFT_INSTALL" wait-for install-complete --dir "$INSTALL_DIR" --log-level=info

    echo ""
    echo "Install complete."
    cmd_info
    echo ""
    echo "Next steps:"
    echo "  export KUBECONFIG=$INSTALL_DIR/auth/kubeconfig"
    echo "  $0 label-worker    # so GPU-operator test suites' node selectors match"
}

cmd_destroy() {
    resolve_installer

    if [[ ! -f "$INSTALL_DIR/metadata.json" ]]; then
        echo "No cluster metadata found in $INSTALL_DIR - nothing to destroy." >&2
        exit 0
    fi

    echo "Destroying cluster '$CLUSTER_NAME'..."
    export_session_creds
    "$OPENSHIFT_INSTALL" destroy cluster --dir "$INSTALL_DIR" --log-level=info
    echo "Cluster destroyed."

    echo "Deleting ccoctl-created IAM (best effort)..."
    delete_iam || echo "WARNING: IAM cleanup failed - remove manually or rerun '$0 delete-iam'"
    echo "Done."
}

cmd_delete_iam() {
    delete_iam
}

cmd_label_worker() {
    export KUBECONFIG="$INSTALL_DIR/auth/kubeconfig"
    for node in $(oc get nodes -l node-role.kubernetes.io/master -o name); do
        echo "Labeling $node with node-role.kubernetes.io/worker= ..."
        oc label "$node" node-role.kubernetes.io/worker=
    done
}

cmd_info() {
    echo "Install dir:  $INSTALL_DIR"
    echo "Kubeconfig:   $INSTALL_DIR/auth/kubeconfig"
    if [[ -f "$INSTALL_DIR/.openshift_install_state.json" ]]; then
        "$OPENSHIFT_INSTALL" cluster-info --dir "$INSTALL_DIR" 2>/dev/null || true
    fi
    echo "kubeadmin password: $INSTALL_DIR/auth/kubeadmin-password (if install completed)"
}

# --- Main -----------------------------------------------------------------------

case "${1:-install}" in
    install)       cmd_install ;;
    destroy)       cmd_destroy ;;
    label-worker)  cmd_label_worker ;;
    info)          resolve_installer >/dev/null; cmd_info ;;
    download)      cmd_download ;;
    prepare-iam)   preflight; prepare_iam ;;
    delete-iam)    cmd_delete_iam ;;
    *) echo "Usage: $0 [install|destroy|label-worker|info|download|prepare-iam|delete-iam]" >&2; exit 1 ;;
esac
