#!/usr/bin/env bash
# shellcheck disable=SC2016 # Fixtures deliberately preserve shell expressions and tmux IDs.
set -euo pipefail

# Without this, a failed assertion under `set -e` exits 1 with no output at all.
trap 'printf "check failed at line %s\n" "$LINENO" >&2' ERR

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
source "${ROOT_DIR}/defaults.sh"

shellcheck select_pane.sh select_pane.tmux defaults.sh
bash -n select_pane.sh select_pane.tmux defaults.sh
grep -q -- '--action' select_pane.sh

test "$(./select_pane.sh --version)" = "$(cat VERSION)"

if command -v fzf >/dev/null 2>&1; then
    fzf_version="$(fzf --version | awk '{print $1}')"
    highest_version="$(printf '%s\n%s\n' "0.53.0" "${fzf_version}" | sort -V | tail -1)"
    test "${highest_version}" = "${fzf_version}"
else
    printf "fzf not found\n" >&2
    exit 1
fi

if ./select_pane.sh --action >/dev/null 2>&1; then
    printf "--action without arguments should fail\n" >&2
    exit 1
fi

if ./select_pane.sh true center >/dev/null 2>&1; then
    printf "partial picker arguments should fail\n" >&2
    exit 1
fi

if ./select_pane.sh --view unknown --test >/dev/null 2>&1; then
    printf "unknown picker view should fail\n" >&2
    exit 1
fi

view_state="$(mktemp)"
printf 'all\n' > "${view_state}"
toggle_output="$(./select_pane.sh --toggle-view "${view_state}" true)"
test "$(<"${view_state}")" = "attention"
grep -q '^change-header(.*+reload(bash -c _fzj_list)$' <<< "${toggle_output}"
grep -q 'change-list-label( Needs attention )' <<< "${toggle_output}"
toggle_output="$(./select_pane.sh --toggle-view "${view_state}" false)"
test "$(<"${view_state}")" = "all"
if grep -q 'change-list-label' <<< "${toggle_output}"; then
    printf "legacy fzf toggle should not emit a list-label action\n" >&2
    exit 1
fi
for label in Pending Active Snoozed Recent Pending; do
    toggle_output="$(./select_pane.sh --toggle-view "$view_state" true inbox)"
    grep -Fq $'\033[1;7m '"$label 0"$' \033[0m' <<< "$toggle_output"
done
compact="$(_FZJ_NARROW=true ./select_pane.sh --toggle-view "$view_state" false inbox)"
grep -Fq ' Active ' <<< "$compact"
rm -f "$view_state"

fixture_output="$(./select_pane.sh --fixture)"
# shellcheck disable=SC2016  # matching a literal $1 session id, not expanding
grep -q '^\$1 ' <<< "${fixture_output}"
grep -q '^@1 ' <<< "${fixture_output}"
grep -q '^%1 ' <<< "${fixture_output}"
grep -q 'workspace' <<< "${fixture_output}"
grep -q 'archive' <<< "${fixture_output}"
# A single-window session ($2 'archive') still lists its window row (@4), so a
# window's activity/attention marker is never hidden by single-window collapse.
# shellcheck disable=SC2016  # matching a literal $2 session id, not expanding
grep -q '^\$2 ' <<< "${fixture_output}"
grep -q '^@4 ' <<< "${fixture_output}"
# When tmux-attention records a reason, the picker surfaces it dimmed alongside
# the attention marker on the relevant window/pane row.
grep -q 'approval_required' <<< "${fixture_output}"
grep -q 'task_running' <<< "${fixture_output}"
grep -q 'active-agent' <<< "${fixture_output}"
if grep -Eq '[0-9]+ (panes?|windows?)' <<< "${fixture_output}"; then
    printf "session and window rows should not expose child counts to fzf search\n" >&2
    exit 1
fi
first_pane_line="$(grep '^%1 ' <<< "${fixture_output}")"
grep -q 'workspace / ' <<< "${first_pane_line}"
grep -q 'api-agent' <<< "${first_pane_line}"
grep -Fq "${default_attention_icon_input}" <<< "${first_pane_line}"
if grep -Fq "${default_pane_icon}" <<< "${first_pane_line}"; then
    printf "attention pane should replace the pane icon with its state icon\n" >&2
    exit 1
fi
second_pane_line="$(grep '^%2 ' <<< "${fixture_output}")"
grep -q 'workspace / ' <<< "${second_pane_line}"
grep -q 'codex' <<< "${second_pane_line}"
grep -Fq "${default_attention_icon_working}" <<< "${second_pane_line}"
if grep -Fq "${default_pane_icon}" <<< "${second_pane_line}"; then
    printf "working pane should replace the pane icon with the working icon\n" >&2
    exit 1
fi
third_pane_line="$(grep '^%3 ' <<< "${fixture_output}")"
grep -q 'workspace / ' <<< "${third_pane_line}"
grep -q 'fish' <<< "${third_pane_line}"
grep -Fq "${default_pane_icon}" <<< "${third_pane_line}"
active_agent_line="$(grep '^@5 ' <<< "${fixture_output}")"
grep -Fq "${default_attention_icon_working}" <<< "${active_agent_line}"
if grep -Fq "${default_window_icon}" <<< "${active_agent_line}"; then
    printf "active-agent window should replace the window icon with the working icon\n" >&2
    exit 1
fi

if command -v tmux >/dev/null 2>&1; then
    real_tmux="$(command -v tmux)"
    socket_path="/tmp/tmux-fzj-check-$$"
    shim_dir="$(mktemp -d)"
    cleanup() {
        tmux -S "${socket_path}" kill-server >/dev/null 2>&1 || true
        rm -f "${socket_path}"
        rm -rf "${shim_dir}"
    }
    trap cleanup EXIT

    printf '#!/usr/bin/env bash\nif [[ -n "${FZJ_TEST_CLIENT_WIDTH:-}" && "${1:-}" == "display-message" && "${*: -1}" == "#{client_width}" ]]; then\n    printf "%%s\\n" "${FZJ_TEST_CLIENT_WIDTH}"\n    exit 0\nfi\nexec %q -S %q "$@"\n' "${real_tmux}" "${socket_path}" > "${shim_dir}/tmux"
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        'if [[ "${1:-}" == "--version" ]]; then printf "${FZJ_TEST_VERSION:-0.74.2}\\n"; exit; fi' \
        'if [[ -n "${FZJ_TEST_FZF_ARGS:-}" ]]; then printf "%s\\n" "$@" > "${FZJ_TEST_FZF_ARGS}"; fi' \
        'if [[ -n "${FZJ_ARGS_CAPTURE:-}" ]]; then printf "%s\\n" "$@" > "${FZJ_ARGS_CAPTURE}"; fi' \
        'if [[ -n "${FZJ_LIST_CAPTURE:-}" ]]; then cat > "${FZJ_LIST_CAPTURE}"; else cat >/dev/null; fi' > "${shim_dir}/fzf"
    chmod +x "${shim_dir}/tmux"
    chmod +x "${shim_dir}/fzf"

    tmux -S "${socket_path}" -f /dev/null new-session -d -s fzj-check || true

    if tmux -S "${socket_path}" has-session -t fzj-check >/dev/null 2>&1; then
        tmux -S "${socket_path}" run-shell "${ROOT_DIR}/select_pane.tmux"

        # tmux >= 3.7 prints nothing for `list-keys -T prefix j` (trailing key
        # filter), so grep the full table for the j binding instead.
        binding="$(tmux -S "${socket_path}" list-keys -T prefix | awk '$4 == "j"')"
        grep -q 'select_pane.sh' <<< "${binding}"
        grep -q "'100'" <<< "${binding}"
        grep -q 'center,70%,80%' <<< "${binding}"

        # An option explicitly set to empty must override the default, not fall
        # back to it. The separator arg sits immediately before the highlight
        # color, so an empty separator renders as "'' '166;227;161'".
        tmux -S "${socket_path}" set-option -g @fzf_pane_switch_separator ""
        tmux -S "${socket_path}" set-option -g @fzf_pane_switch_preview-min-width "72"
        tmux -S "${socket_path}" run-shell "${ROOT_DIR}/select_pane.tmux"
        empty_binding="$(tmux -S "${socket_path}" list-keys -T prefix | awk '$4 == "j"')"
        grep -q "'72'" <<< "${empty_binding}"
        grep -q "'' '166;227;161'" <<< "${empty_binding}"

        # The no-argument path must resolve the same options the binding does,
        # so running this script directly matches pressing the bound key.
        # Asserts on the session icon: this server still has a single-pane
        # window, so only session and window rows render here.
        option_list_capture="$(mktemp)"
        tmux -S "${socket_path}" set-option -g @fzf_pane_switch_session-icon "ZZ"
        FZJ_LIST_CAPTURE="${option_list_capture}" PATH="${shim_dir}:${PATH}" \
            ./select_pane.sh >/dev/null
        grep -Fq "ZZ" "${option_list_capture}"
        if grep -Fq "${default_session_icon}" "${option_list_capture}"; then
            printf "no-argument path ignored @fzf_pane_switch_session-icon\n" >&2
            exit 1
        fi

        # Restore defaults: the assertions below render through the no-argument
        # path, which now reads these options rather than ignoring them.
        tmux -S "${socket_path}" set-option -gu @fzf_pane_switch_session-icon
        tmux -S "${socket_path}" set-option -gu @fzf_pane_switch_separator
        tmux -S "${socket_path}" set-option -gu @fzf_pane_switch_preview-min-width

        mobile_fzf_args="${shim_dir}/mobile-fzf-args"
        FZJ_TEST_CLIENT_WIDTH=80 FZJ_TEST_FZF_ARGS="${mobile_fzf_args}" PATH="${shim_dir}:${PATH}" \
            ./select_pane.sh true 100 center,70%,80% right,,,nowrap S W P '  ' / '166;227;161' '249;226;175' >/dev/null
        grep -Fxq -- '--no-input' "${mobile_fzf_args}"
        grep -Fxq -- '--preview-window=right,,,nowrap,hidden' "${mobile_fzf_args}"
        if grep -Fxq -- '--input-border' "${mobile_fzf_args}"; then
            printf "narrow picker should not render the search input border\n" >&2
            exit 1
        fi
        if grep -Fxq -- '--ghost' "${mobile_fzf_args}"; then
            printf "narrow picker should not configure hidden search ghost text\n" >&2
            exit 1
        fi

        hidden_args="$shim_dir/hidden-args"
        FZJ_TEST_CLIENT_WIDTH=170 FZJ_TEST_FZF_ARGS="$hidden_args" PATH="$shim_dir:$PATH" \
            ./select_pane.sh false 100 center,70%,80% right,,,nowrap S W P '  ' / '166;227;161' '249;226;175' >/dev/null
        grep -Fxq -- '--preview' "$hidden_args"
        grep -Fxq -- '--preview-window=right,,,nowrap,hidden' "$hidden_args"
        grep -Fxq 'ctrl-p:toggle-preview' "$hidden_args"
        grep -Fxq 'f2:toggle-preview' "$hidden_args"

        desktop_fzf_args="${shim_dir}/desktop-fzf-args"
        FZJ_TEST_CLIENT_WIDTH=120 FZJ_TEST_FZF_ARGS="${desktop_fzf_args}" PATH="${shim_dir}:${PATH}" \
            ./select_pane.sh true 100 center,70%,80% right,,,nowrap S W P '  ' / '166;227;161' '249;226;175' >/dev/null
        grep -Fxq -- '--input-border' "${desktop_fzf_args}"
        grep -Fxq -- '--ghost' "${desktop_fzf_args}"
        grep -Fxq -- '--preview-window=right,,,nowrap' "${desktop_fzf_args}"
        if grep -Fxq -- '--no-input' "${desktop_fzf_args}"; then
            printf "desktop picker should retain its search input\n" >&2
            exit 1
        fi

        session_id="$(tmux -S "${socket_path}" display-message -p -t fzj-check '#{session_id}')"
        window_id="$(tmux -S "${socket_path}" display-message -p -t fzj-check:0 '#{window_id}')"
        pane_id="$(tmux -S "${socket_path}" display-message -p -t fzj-check:0.0 '#{pane_id}')"

        all_list_capture="$(mktemp)"
        all_args_capture="$(mktemp)"
        FZJ_LIST_CAPTURE="${all_list_capture}" FZJ_ARGS_CAPTURE="${all_args_capture}" \
            PATH="${shim_dir}:${PATH}" ./select_pane.sh --test >/dev/null
        # shellcheck disable=SC2016  # matching literal tmux target prefixes
        grep -Eq '^[$@%]' "${all_list_capture}"
        grep -q 'ctrl-a:transform' "${all_args_capture}"
        grep -q -- '--list-label= Tmux ' "${all_args_capture}"

        printf 'named-pane\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action rename "${pane_id}" >/dev/null
        test "$(tmux -S "${socket_path}" show-options -pqv -t "${pane_id}" @pane_name)" = "named-pane"

        printf 'renamed-session\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action rename "${session_id}" >/dev/null
        tmux -S "${socket_path}" has-session -t renamed-session

        printf 'renamed-window\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action rename "${window_id}" >/dev/null
        test "$(tmux -S "${socket_path}" display-message -p -t renamed-session:0 '#{window_name}')" = "renamed-window"

        tmux -S "${socket_path}" set-option -pq -t "${pane_id}" @agent_pane_attention "done"
        tmux -S "${socket_path}" set-option -pq -t "${pane_id}" @agent_pane_attention_reason task_complete
        tmux -S "${socket_path}" set-option -pq -t "${pane_id}" @agent_pane_attention_updated_at "$(date +%s)"
        attention_list_capture="$(mktemp)"
        attention_args_capture="$(mktemp)"
        FZJ_LIST_CAPTURE="${attention_list_capture}" FZJ_ARGS_CAPTURE="${attention_args_capture}" \
            PATH="${shim_dir}:${PATH}" ./select_pane.sh --view attention --test >/dev/null
        grep -Fq "${pane_id} " "${attention_list_capture}"
        mirror_id="$(tmux -S "${socket_path}" new-session -d -P -F '#{session_id}' -s mirror -t renamed-session)"
        FZJ_LIST_CAPTURE="${attention_list_capture}" PATH="${shim_dir}:${PATH}" ./select_pane.sh --view attention --test >/dev/null
        for sid in "${session_id}" "${mirror_id}"; do
            qualified="${sid}:0.${pane_id}"
            grep -Fq "${qualified} " "${attention_list_capture}"
            test "$(tmux -S "${socket_path}" display-message -p -t "${qualified}" '#{session_id}')" = "${sid}"
        done
        tmux -S "${socket_path}" kill-session -t mirror
        grep -Fq "${default_attention_icon_done}" "${attention_list_capture}"
        grep -Fq '[done]' "${attention_list_capture}"
        grep -q 'renamed-session / renamed-window / named-pane' "${attention_list_capture}"
        grep -q 'task_complete' "${attention_list_capture}"
        if grep -Evq '^\$[0-9]+:[0-9]+\.%[0-9]+ ' "${attention_list_capture}"; then
            printf "attention view should contain pane targets only\n" >&2
            exit 1
        fi
        grep -q 'ctrl-a:transform' "${attention_args_capture}"
        grep -q -- '--list-label= Needs attention ' "${attention_args_capture}"

        grep -q 'ctrl-g:execute-silent' "$attention_args_capture"
        grep -q 'ctrl-s:execute' "$attention_args_capture"
        tmux -S "$socket_path" set-option -g @tmux_attention_icon_done custom-done
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_attention_id aabb
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_snooze_until 2000000000
        FZJ_LIST_CAPTURE="$attention_list_capture" PATH="$shim_dir:$PATH" ./select_pane.sh --view attention
        test ! -s "$attention_list_capture"
        FZJ_LIST_CAPTURE="$attention_list_capture" PATH="$shim_dir:$PATH" ./select_pane.sh --view snoozed
        grep -Fq "$pane_id aabb " "$attention_list_capture"
        grep -Fq custom-done "$attention_list_capture"
        # A three-line card is a single selectable record with a hidden action target.
        FZJ_TEST_VERSION=0.75.0 FZJ_TEST_CLIENT_WIDTH=170 FZJ_LIST_CAPTURE="$attention_list_capture" \
            FZJ_ARGS_CAPTURE="$attention_args_capture" PATH="$shim_dir:$PATH" ./select_pane.sh --view snoozed
        grep -Fq -- '--read0' "$attention_args_capture"
        grep -Fq 'list-bg:#1e1e2e' "$attention_args_capture"
        grep -Fq 'preview-bg:#11111b' "$attention_args_capture"
        grep -Fq -- '--input-border=left' "$attention_args_capture"
        grep -Fq 'input-bg:#313244' "$attention_args_capture"
        grep -Fq 'Snoozed 1' "$attention_args_capture"
        grep -Fq '^O resume' "$attention_args_capture"
        tr '\000' '\n' < "$attention_list_capture" | grep -F "$pane_id aabb " | grep Snoozed >/dev/null
        test "$(tr -cd '\000' < "$attention_list_capture" | wc -c)" -eq 1

        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_history_0 \
            "$(date '+%Y-%m-%d %H:%M:%S')  marked  done  source=test  reason=-  id=aabb"
        printf 'snoozed\n' > "$attention_args_capture"
        details="$(_FZJ_CARDS=true _FZJ_VIEW_FILE="$attention_args_capture" PATH="$shim_dir:$PATH" \
            ./select_pane.sh --preview-row "$pane_id" '')"
        [[ "$details" == *Timeline* && "$details" == *"Task completed"* && "$details" != *"id=aabb"* ]]
        # Recent describes the cleared event, even while a different marker is live.
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_owner codex-123-private
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_context_project "DEMO-7 · build-search"
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_last_clear $'1700000000\tblocked\tcommand_failed'
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_history_1 \
            "$(date '+%Y-%m-%d %H:%M:%S')  view timer cleared  blocked  source=test  reason=command_failed  id=dead"
        printf 'recent\n' > "$attention_args_capture"
        details="$(_FZJ_FOOTER=true _FZJ_CARDS=true _FZJ_VIEW_FILE="$attention_args_capture" PATH="$shim_dir:$PATH" \
            ./select_pane.sh --preview-row "$pane_id" '')"
        [[ "$details" == *Codex* && "$details" == *"DEMO-7 · Build search"* && "$details" != *private* ]]
        [[ "$details" == *"Command failed"* && "$details" == *"Automatically cleared"* && "$details" != *"Enter jump"* ]]
        FZJ_TEST_VERSION=0.75.0 FZJ_TEST_CLIENT_WIDTH=170 FZJ_LIST_CAPTURE="$attention_list_capture" \
            PATH="$shim_dir:$PATH" ./select_pane.sh --view recent
        card="$(tr '\000' '\n' < "$attention_list_capture")"
        [[ "$card" == *Codex*"Cleared · Blocked"*"DEMO-7 · Build search"*"Command failed"* ]]
        [[ "$card" != *private* && "$card" != *command_failed* ]]
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_history_1
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_pane_owner
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_pane_context_project
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_history_0
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_last_clear $'1700000000\treview\told-review'
        FZJ_LIST_CAPTURE="$attention_list_capture" PATH="$shim_dir:$PATH" ./select_pane.sh --view recent
        grep -Fq "$pane_id - " "$attention_list_capture"
        grep -Fq old-review "$attention_list_capture"
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_pane_snooze_until
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_pane_attention
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_context_active 1
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_context_project agent-project
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_summary "test task"
        tmux -S "$socket_path" set-option -g @tmux_attention_icon_working custom-working
        FZJ_LIST_CAPTURE="$attention_list_capture" FZJ_ARGS_CAPTURE="$attention_args_capture" \
            PATH="$shim_dir:$PATH" ./select_pane.sh --view attention
        grep -Fq -- '--list-label= Live agents ' "$attention_args_capture"
        grep -Fq 'custom-working working' "$attention_list_capture"
        grep -Fq 'agent-project  test task' "$attention_list_capture"
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_pane_context_active
        tmux -S "$socket_path" set-option -p -t "$pane_id" @agent_pane_owner demo
        FZJ_LIST_CAPTURE="$attention_list_capture" PATH="$shim_dir:$PATH" ./select_pane.sh --view active
        grep -Fq 'idle' "$attention_list_capture"
        tmux -S "$socket_path" set-option -pu -t "$pane_id" @agent_pane_owner
        FZJ_LIST_CAPTURE="$attention_list_capture" PATH="$shim_dir:$PATH" ./select_pane.sh --view active
        test ! -s "$attention_list_capture"

        printf 'created-session\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action new "${session_id}" >/dev/null
        tmux -S "${socket_path}" has-session -t created-session

        printf 'created-window\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action new "${window_id}" >/dev/null
        tmux -S "${socket_path}" list-windows -t renamed-session -F '#{window_name}' | grep '^created-window$' >/dev/null

        inactive="$(tmux -S "$socket_path" split-window -hdP -F '#{pane_id}' -t "$pane_id")"
        original_height="$(tmux -S "$socket_path" display-message -p -t "$inactive" '#{pane_height}')"
        pane_count_before="$(tmux -S "${socket_path}" list-panes -t "${window_id}" | wc -l | tr -d ' ')"
        PATH="${shim_dir}:${PATH}" ./select_pane.sh --action new "$session_id:0.$inactive" >/dev/null
        test "$(tmux -S "$socket_path" display-message -p -t "$inactive" '#{pane_height}')" -lt "$original_height"
        pane_count_after="$(tmux -S "${socket_path}" list-panes -t "${window_id}" | wc -l | tr -d ' ')"
        test "${pane_count_after}" -gt "${pane_count_before}"

        tmux -S "${socket_path}" new-window -t renamed-session: -n kill-cancel -d
        kill_cancel_id="$(tmux -S "${socket_path}" display-message -p -t renamed-session:kill-cancel '#{window_id}')"
        printf 'n\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action kill "${kill_cancel_id}" >/dev/null
        tmux -S "${socket_path}" list-windows -t renamed-session -F '#{window_name}' | grep '^kill-cancel$' >/dev/null

        tmux -S "${socket_path}" new-window -t renamed-session: -n kill-confirm -d
        kill_confirm_id="$(tmux -S "${socket_path}" display-message -p -t renamed-session:kill-confirm '#{window_id}')"
        printf 'yes\n' | PATH="${shim_dir}:${PATH}" ./select_pane.sh --action kill "${kill_confirm_id}" >/dev/null
        if tmux -S "${socket_path}" list-windows -t renamed-session -F '#{window_name}' | grep '^kill-confirm$' >/dev/null; then
            printf "confirmed kill should remove selected window\n" >&2
            exit 1
        fi

        rm -f "${all_list_capture}" "${all_args_capture}" "${attention_list_capture}" "${attention_args_capture}"
    else
        printf "skipping tmux smoke check: could not create isolated tmux server\n" >&2
    fi
fi

# Window-row label resolution. The awk program is extracted from select_pane.sh rather than
# retyped, so this cannot drift from the code it checks. Rows are synthetic: the point is the
# field indices and the precedence, not tmux itself.
window_awk="$(mktemp "${TMPDIR:-/tmp}/fzj-window-awk.XXXXXX")"
python3 - "${ROOT_DIR}/select_pane.sh" >"${window_awk}" <<'PYEOF'
import pathlib, re, sys
src = pathlib.Path(sys.argv[1]).read_text()
m = re.search(r"tmux list-windows -a .*?awk -F'\\t'.*?'\{(.*?)\}'", src, re.S)
if not m:
    sys.exit("window awk block not found in select_pane.sh")
helpers = re.search(r"^_FZJ_CMD_AWK_SRC='(.*?)'$", src, re.S | re.M)
if not helpers:
    sys.exit("_FZJ_CMD_AWK_SRC not found in select_pane.sh")
print("{" + m.group(1) + "}" + helpers.group(1))
PYEOF

_fzj_window_row() {
    printf '%s\n' "$1" |
        awk -F'\t' -v indent="" -v window_icon="W" -v sep=">" -v cur_s="" -v cur_w="" \
            -v hc="1;1;1" -v ac="2;2;2" -v ai="I" -v ab="B" -v ar="R" -v ad="D" -v aw="A" \
            -v ec="3;3;3" -v recent=600 -v now=1000 \
            -f "${window_awk}" |
        sed 's/\x1b\[[0-9;]*m//g'
}

# fields: 1 ts, 2 session, 3 window_index, 4 window_id, 5 window_name, 6 window_panes,
#         7 session_windows, 8 activity, 9 attention, 10 session_id, 11 reason,
#         12 context_active. The two trailing synthetic fields represent legacy context labels
#         and verify that they cannot replace the native window name.
idle_row="$(printf '100\tlos\t1\t@1\tflywl-331-worktree\t1\t3\t0\t\t$0\t\t\tFLYWL-331\t')"
grep -q "los > flywl-331-worktree$" <<<"$(_fzj_window_row "${idle_row}")" || {
    printf "window row should use the window name instead of the idle context label\n" >&2
    exit 1
}

active_row="$(printf '100\tlos\t1\t@1\tflywl-331-worktree\t1\t3\t0\t\t$0\t\t1\tFLYWL-331\tFLYWL-999')"
grep -q "los > flywl-331-worktree$" <<<"$(_fzj_window_row "${active_row}")" || {
    printf "window row should use the window name instead of the active context label\n" >&2
    exit 1
}

plain_row="$(printf '100\tlos\t1\t@1\tplainwin\t1\t3\t0\t\t$0\t\t\t\t')"
grep -q "los > plainwin$" <<<"$(_fzj_window_row "${plain_row}")" || {
    printf "window row should fall back to the window name with no context labels\n" >&2
    exit 1
}

# Shell command state on single-pane window rows (tmux 3.8 OSC 133 fields):
#         13 running, 14 status, 15 duration, 16 end time, 17 pane owner.
_cmd_row() {
    printf '100\tlos\t1\t@1\tbuild\t%s\t3\t0\t\t$0\t\t%s\t%s\t%s\t%s\t%s\t%s' "$@"
}
_expect_row() {
    local expected="$1" label="$2" actual
    shift 2
    actual="$(_fzj_window_row "$(_cmd_row "$@")")"
    [[ "${actual}" == *"${expected}" ]] || {
        printf '%s\nexpected suffix: %s\nactual:          %s\n' "${label}" "${expected}" "${actual}" >&2
        exit 1
    }
}
_expect_row "build ⏵ 4m" "running command shows its elapsed time" 1 '' 1 '' 240 '' ''
_expect_row "build ✗ 2" "failed command shows its exit status" 1 '' 0 2 30 900 ''
_expect_row "build ✗ 2" "a failure stays visible after the recent window" 1 '' 0 2 30 1 ''
_expect_row "build ✓" "recent success shows a check" 1 '' 0 0 30 900 ''
_expect_row "build" "old success shows nothing" 1 '' 0 0 30 1 ''
_expect_row "build" "agent panes hide command state" 1 '' 1 '' 240 '' 'claude-1'
_expect_row "build" "agent context hides command state" 1 1 1 '' 240 '' ''
_expect_row "build" "multi-pane windows leave state to pane rows" 2 '' 0 2 30 900 ''

# Agent summary and PR from tmux-attention (fields 18 summary, 19 PR).
summary_row="$(_cmd_row 1 1 0 '' 0 '' 'claude-1')$(printf '\tfix PR cache\t#42 ✓')"
[[ "$(_fzj_window_row "${summary_row}")" == *"build · fix PR cache · #42 ✓" ]] || {
    printf 'window row should carry the agent summary and PR\n%s\n' "$(_fzj_window_row "${summary_row}")" >&2
    exit 1
}

rm -f "${window_awk}"

# Shell command results remain inside the session hierarchy, without duplicate
# command shortcuts above it. Exercise both split and single-pane windows.
if command -v tmux >/dev/null 2>&1 && command -v fish >/dev/null 2>&1; then
    tmux_version="$(tmux -V | awk '{print $2}')"
    tmux_version="${tmux_version#next-}"
    if [[ "${tmux_version%%.*}" -gt 3 || ( "${tmux_version%%.*}" -eq 3 && "${tmux_version#*.}" > "7z" ) ]]; then
        recent_dir="$(mktemp -d "${TMPDIR:-/tmp}/fzj-recent.XXXXXX")"
        recent_sock="${recent_dir}/tmux.sock"
        printf '#!/usr/bin/env bash\nexec %q -S %q "$@"\n' "$(command -v tmux)" "${recent_sock}" > "${recent_dir}/tmux"
        printf '#!/usr/bin/env bash\ncat > "${FZJ_LIST_CAPTURE}"\n' > "${recent_dir}/fzf-body"
        printf '#!/usr/bin/env bash\n[[ "$1" == --version ]] && { echo "0.65.0 (shim)"; exit 0; }\nexec %q\n' "${recent_dir}/fzf-body" > "${recent_dir}/fzf"
        chmod +x "${recent_dir}/tmux" "${recent_dir}/fzf" "${recent_dir}/fzf-body"
        "${recent_dir}/tmux" -f /dev/null new-session -d -s recent -x 120 -y 30 fish --no-config
        "${recent_dir}/tmux" split-window -d -t recent fish --no-config
        sleep 1.5
        "${recent_dir}/tmux" send-keys -t recent:0.0 'false' Enter
        "${recent_dir}/tmux" send-keys -t recent:0.1 'true' Enter
        sleep 1
        recent_list="${recent_dir}/list"
        FZJ_LIST_CAPTURE="${recent_list}" PATH="${recent_dir}:${PATH}" TMUX="${recent_sock},0,0" \
            ./select_pane.sh --test >/dev/null
        plain_list="$(sed 's/\x1b\[[0-9;]*m//g' "${recent_list}")"
        first_line="$(head -1 <<< "${plain_list}")"
        [[ "${first_line}" == '$'* ]] || {
            printf 'session header should precede command results\n%s\n' "${plain_list}" >&2
            exit 1
        }
        test "$(wc -l < "${recent_list}" | tr -d ' ')" = 4
        test "$(grep -Ec '^\$[0-9]+:[0-9]+\.%' "${recent_list}")" = 2
        grep -q '✗ 1$' <<< "${plain_list}" || {
            printf 'the failed pane row should carry its exit status\n%s\n' "${plain_list}" >&2
            exit 1
        }
        grep -q '✓$' <<< "${plain_list}" || {
            printf 'successful pane should carry its check inside the session\n%s\n' "${plain_list}" >&2
            exit 1
        }
        "${recent_dir}/tmux" set-option -g @fzf_pane_switch_recent-seconds 0
        FZJ_LIST_CAPTURE="${recent_list}" PATH="${recent_dir}:${PATH}" TMUX="${recent_sock},0,0" \
            ./select_pane.sh --test >/dev/null
        plain_list="$(sed 's/\x1b\[[0-9;]*m//g' "${recent_list}")"
        if grep -q '✓$' <<< "${plain_list}"; then
            printf 'recent-seconds 0 should hide success checks\n' >&2
            exit 1
        fi
        grep -q '✗ 1$' <<< "${plain_list}"
        test "$(wc -l < "${recent_list}" | tr -d ' ')" = 4
        "${recent_dir}/tmux" kill-pane -t recent:0.1
        FZJ_LIST_CAPTURE="${recent_list}" PATH="${recent_dir}:${PATH}" TMUX="${recent_sock},0,0" \
            ./select_pane.sh --test >/dev/null
        plain_list="$(sed 's/\x1b\[[0-9;]*m//g' "${recent_list}")"
        test "$(wc -l < "${recent_list}" | tr -d ' ')" = 2
        grep -q '^\$[0-9]*:@.*✗ 1$' <<< "${plain_list}"
        "${recent_dir}/tmux" kill-server
        rm -rf "${recent_dir}"
    fi
fi

# Window context still drives the working icon, but project labels belong to pane rows only.
grep -q '@agent_context_active' select_pane.sh
if grep -q '@agent_context_idle_project\|@agent_context_project' select_pane.sh; then
    printf "window rows should not request agent project labels\n" >&2
    exit 1
fi
grep -q '@agent_pane_context_project' select_pane.sh

printf "ok\n"
