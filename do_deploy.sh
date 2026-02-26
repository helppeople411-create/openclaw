#!/usr/bin/env bash
# do_deploy.sh — Deploy or update OpenClaw on Digital Ocean App Platform
#
# Prerequisites:
#   1. Install doctl:  https://docs.digitalocean.com/reference/doctl/how-to/install/
#   2. Authenticate:   doctl auth init   (paste your DO personal access token)
#   3. Set secrets:    export DO_GATEWAY_TOKEN="$(openssl rand -hex 32)"
#                      export DO_SETUP_PASSWORD="openclaw-setup-$(date +%Y)"
#
# Usage:
#   ./do_deploy.sh create          # First-time deploy
#   ./do_deploy.sh update          # Re-deploy after spec/env changes
#   ./do_deploy.sh status          # Show app URL + deployment status
#   ./do_deploy.sh logs            # Tail runtime logs
#   ./do_deploy.sh open            # Open the Control UI in a browser
#   ./do_deploy.sh destroy         # Delete the app (irreversible)
#
# The app ID is saved to .do-app-id after first deploy.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

APP_SPEC="do-app.yaml"
APP_ID_FILE=".do-app-id"
APP_NAME="openclaw"

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { echo -e "${CYAN}[do_deploy]${NC} $*"; }
success() { echo -e "${GREEN}[do_deploy]${NC} $*"; }
warn()    { echo -e "${YELLOW}[do_deploy]${NC} $*"; }
die()     { echo -e "${RED}[do_deploy] ERROR:${NC} $*" >&2; exit 1; }

# ── Helpers ───────────────────────────────────────────────────────────────────
require_doctl() {
    command -v doctl &>/dev/null || die "doctl not found. Install: https://docs.digitalocean.com/reference/doctl/how-to/install/"
    doctl account get &>/dev/null 2>&1 || die "doctl not authenticated. Run: doctl auth init"
}

get_app_id() {
    if [ -f "$APP_ID_FILE" ]; then
        cat "$APP_ID_FILE"
        return
    fi
    # Try to find by name
    local id
    id=$(doctl apps list --format ID,Spec.Name --no-header 2>/dev/null | awk -v name="$APP_NAME" '$2 == name {print $1}' | head -1)
    if [ -n "$id" ]; then
        echo "$id" > "$APP_ID_FILE"
        echo "$id"
    fi
}

patch_spec_secrets() {
    # Inject real secret values from environment before deploying
    local spec_out="$1"
    cp "$APP_SPEC" "$spec_out"

    if [ -n "${DO_GATEWAY_TOKEN:-}" ]; then
        sed -i "s/change-me-to-a-long-random-token/${DO_GATEWAY_TOKEN}/g" "$spec_out"
        info "Injected DO_GATEWAY_TOKEN into spec"
    else
        warn "DO_GATEWAY_TOKEN not set — using placeholder. Set a real token before deploying to production."
    fi

    if [ -n "${DO_SETUP_PASSWORD:-}" ]; then
        sed -i "s/change-me-to-a-strong-password/${DO_SETUP_PASSWORD}/g" "$spec_out"
        info "Injected DO_SETUP_PASSWORD into spec"
    else
        warn "DO_SETUP_PASSWORD not set — using placeholder."
    fi
}

wait_for_deploy() {
    local app_id="$1"
    info "Waiting for deployment to complete (this can take 5-10 minutes for a Chromium build)..."
    local attempts=0
    local max=60   # 60 × 10s = 10 minutes
    while [ $attempts -lt $max ]; do
        local phase
        phase=$(doctl apps get "$app_id" --format ActiveDeployment.Phase --no-header 2>/dev/null || echo "UNKNOWN")
        case "$phase" in
            ACTIVE)
                success "Deployment active!"
                return 0
                ;;
            ERROR|FAILED|SUPERSEDED)
                die "Deployment failed with phase: $phase. Run: ./do_deploy.sh logs"
                ;;
            *)
                echo -ne "\r  Phase: ${phase} (${attempts}/${max})   "
                sleep 10
                ((attempts++))
                ;;
        esac
    done
    warn "Timed out waiting for deployment. Check status with: ./do_deploy.sh status"
}

# ── Commands ──────────────────────────────────────────────────────────────────
cmd_create() {
    require_doctl
    local tmp_spec
    tmp_spec=$(mktemp /tmp/do-spec-XXXXXX.yaml)
    trap "rm -f $tmp_spec" EXIT
    patch_spec_secrets "$tmp_spec"

    info "Creating app from spec: $APP_SPEC"
    local app_id
    app_id=$(doctl apps create --spec "$tmp_spec" --format ID --no-header)
    echo "$app_id" > "$APP_ID_FILE"
    success "App created! ID: $app_id"
    wait_for_deploy "$app_id"
    cmd_status
}

cmd_update() {
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found. Run: ./do_deploy.sh create"
    [ -z "$app_id" ] && die "App not found. Run: ./do_deploy.sh create"

    local tmp_spec
    tmp_spec=$(mktemp /tmp/do-spec-XXXXXX.yaml)
    trap "rm -f $tmp_spec" EXIT
    patch_spec_secrets "$tmp_spec"

    info "Updating app $app_id with spec: $APP_SPEC"
    doctl apps update "$app_id" --spec "$tmp_spec"
    success "Spec updated. Triggering redeploy..."
    doctl apps create-deployment "$app_id"
    wait_for_deploy "$app_id"
    cmd_status
}

cmd_status() {
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found."
    [ -z "$app_id" ] && die "App not found."

    echo ""
    info "App status:"
    doctl apps get "$app_id" --format ID,DefaultIngress,ActiveDeployment.Phase,UpdatedAt
    echo ""
    local url
    url=$(doctl apps get "$app_id" --format DefaultIngress --no-header 2>/dev/null)
    if [ -n "$url" ]; then
        success "Control UI: https://${url}"
        success "Health check: https://${url}/health"
    fi
}

cmd_logs() {
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found."
    [ -z "$app_id" ] && die "App not found."
    info "Streaming logs for app $app_id (Ctrl+C to stop)..."
    doctl apps logs "$app_id" --type=run --follow
}

cmd_build_logs() {
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found."
    [ -z "$app_id" ] && die "App not found."
    info "Build logs for app $app_id..."
    doctl apps logs "$app_id" --type=build
}

cmd_open() {
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found."
    [ -z "$app_id" ] && die "App not found."
    local url
    url=$(doctl apps get "$app_id" --format DefaultIngress --no-header 2>/dev/null)
    [ -z "$url" ] && die "No URL found — app may not be deployed yet."
    info "Opening https://${url} ..."
    if command -v xdg-open &>/dev/null; then
        xdg-open "https://${url}"
    elif command -v open &>/dev/null; then
        open "https://${url}"
    else
        echo "Open this URL in your browser: https://${url}"
    fi
}

cmd_destroy() {
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found."
    [ -z "$app_id" ] && die "App not found."
    warn "This will permanently delete app $app_id and its volume. Type 'yes' to confirm:"
    read -r confirm
    [ "$confirm" = "yes" ] || die "Aborted."
    doctl apps delete "$app_id" --force
    rm -f "$APP_ID_FILE"
    success "App $app_id deleted."
}

cmd_set_env() {
    # Quick helper: set individual env vars without full spec update
    require_doctl
    local app_id
    app_id=$(get_app_id) || die "App not found."
    [ -z "$app_id" ] && die "App not found."
    [ $# -lt 2 ] && die "Usage: ./do_deploy.sh set-env KEY VALUE"
    local key="$1" val="$2"
    info "Setting $key on app $app_id..."
    doctl apps update "$app_id" --spec <(
        doctl apps spec get "$app_id" | \
        python3 -c "
import sys, yaml
spec = yaml.safe_load(sys.stdin)
svc = spec['services'][0]
envs = svc.get('envs', [])
found = False
for e in envs:
    if e['key'] == '${key}':
        e['value'] = '${val}'
        found = True
        break
if not found:
    envs.append({'key': '${key}', 'value': '${val}'})
svc['envs'] = envs
print(yaml.dump(spec, default_flow_style=False))
"
    )
    success "Env var set. Triggering redeploy..."
    doctl apps create-deployment "$app_id"
}

# ── Entry point ───────────────────────────────────────────────────────────────
CMD="${1:-help}"
shift || true

case "$CMD" in
    create)      cmd_create ;;
    update)      cmd_update ;;
    status)      cmd_status ;;
    logs)        cmd_logs ;;
    build-logs)  cmd_build_logs ;;
    open)        cmd_open ;;
    destroy)     cmd_destroy ;;
    set-env)     cmd_set_env "$@" ;;
    help|--help|-h)
        echo ""
        echo "Usage: ./do_deploy.sh <command>"
        echo ""
        echo "Commands:"
        echo "  create       First-time deploy (reads do-app.yaml)"
        echo "  update       Re-deploy after spec/env changes"
        echo "  status       Show app URL and deployment phase"
        echo "  logs         Stream runtime logs"
        echo "  build-logs   Show build logs"
        echo "  open         Open Control UI in browser"
        echo "  destroy      Delete the app (irreversible)"
        echo "  set-env      Set a single env var: ./do_deploy.sh set-env KEY VALUE"
        echo ""
        echo "Environment variables (optional, injected into spec before deploy):"
        echo "  DO_GATEWAY_TOKEN    Long random token for gateway API auth"
        echo "  DO_SETUP_PASSWORD   Password for the /setup wizard"
        echo ""
        ;;
    *)
        die "Unknown command: $CMD. Run ./do_deploy.sh --help"
        ;;
esac
