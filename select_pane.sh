#!/usr/bin/env bash

_FZJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Default values and shared helpers (shell_quote, get_tmux_option),
# shared with select_pane.tmux.
# shellcheck source=defaults.sh
source "${_FZJ_DIR}/defaults.sh"

# Shared awk helpers for shell command state, appended after each row program
# (awk allows function definitions anywhere at top level). Every caller passes
# -v now=<epoch>, -v ec=<error rgb> and -v recent=<seconds>.
#
# cmd_state(running, status, dur, end_t, agent) renders the dimmed suffix for a
# row: "⏵ 4m" while an OSC 133 command runs, "✗ <status>" after a failure, and
# "✓" for a success within the recent window. Agent panes get nothing, because
# their agent icon already says more than "a command has run for 3h".
#
# fzj_age(delta) formats a non-negative second count as 42s, 5m, 3h or 2d, and
# agent_details(summary, pr) renders tmux-attention's agent summary phrase
# (dim italic) and branch PR status (dim) after a row label.
# Defined at file scope (not inside select_pane) so tests can extract it.
_FZJ_CMD_AWK_SRC='
function fzj_age(delta) {
    if (delta < 0) delta = 0
    if (delta < 60) return delta "s"
    if (delta < 3600) return int(delta / 60) "m"
    if (delta < 86400) return int(delta / 3600) "h"
    return int(delta / 86400) "d"
}
function agent_details(summary, pr,    out) {
    out = ""
    if (summary != "") out = out " \033[2;3m· " summary "\033[0m"
    if (pr != "") out = out " \033[2m· " pr "\033[0m"
    return out
}
function cmd_state(running, status, dur, end_t, agent) {
    if (agent) return ""
    if (running == "1") return (dur ~ /^[0-9]+$/) ? " \033[2m⏵ " fzj_age(dur) "\033[0m" : ""
    if (status !~ /^[0-9]+$/ || end_t !~ /^[0-9]+$/) return ""
    if (status != 0) return " \033[38;2;" ec "m✗ " status "\033[0m"
    if (recent > 0 && now - end_t <= recent) return " \033[2m✓\033[0m"
    return ""
}'

# Keep card and preview labels consistent. Never display an owner token.
_FZJ_INBOX_AWK_SRC='
function identity(owner, command,    name) {
    name=tolower(command)
    sub(/^.*\//,"",name)
    sub(/\.exe$/,"",name)
    if (owner~/^codex-/) name="codex"
    if (owner~/^claude-/) name="claude"
    if (name=="codex") return "󰚩  Codex"
    if (name=="claude") return "✳  Claude"
    return "󰆍  " toupper(substr(name,1,1)) substr(name,2)
}
function project_label(project,    slug) {
    if (match(project,/^[A-Z]+-[0-9]+ · /)) {
        slug=substr(project,RLENGTH+1)
        gsub(/-/," ",slug)
        return substr(project,1,RLENGTH) toupper(substr(slug,1,1)) substr(slug,2)
    }
    return project
}
function reason_label(reason) {
    if (reason=="command_failed") return "Command failed"
    if (reason=="response_ready") return "Response ready"
    if (reason=="task_complete") return "Task completed"
    if (reason=="input_required") return "Input required"
    return reason
}
function state_label(s) {
    if (s=="input") return "Input required"
    if (s=="review") return "Ready for review"
    return toupper(substr(s,1,1)) substr(s,2)
}
function event_label(action, kind, reason) {
    if (action=="view timer cleared") return "Automatically cleared · " state_label(kind)
    if (action=="turn-start cleared") return "Started working"
    if (action=="ack cleared") return "Acknowledged · " state_label(kind)
    if (action~/cleared$/) return "Cleared · " state_label(kind)
    if (action~/^ignored timer/) return "Kept newer request"
    if (action~/^snoozed /) return "Snoozed for " substr(action,9)
    if (action=="resumed") return "Reminder resumed"
    if (reason=="command_failed") return "Command failed"
    if (kind=="done") return "Task completed"
    if (kind=="input") return "Requested input"
    return state_label(kind)
}'

function view_label() {
    case "$1" in
        attention) printf ' Needs attention ' ;;
        active)    printf ' Live agents ' ;;
        snoozed)   printf ' Reminders ' ;;
        recent)    printf ' Recently cleared ' ;;
        all)       printf ' Tmux ' ;;
    esac
}

function view_header() {
    local view="$1" active tab count icon
    local pending=0 agents=0 snoozed=0 recent=0
    if [[ -n "$_FZJ_PICKER_DIR" && -s "$_FZJ_PICKER_DIR/counts" ]]; then
        read -r pending agents snoozed recent _ < "$_FZJ_PICKER_DIR/counts"
    fi
    case "$view" in
        all) printf 'All sessions  ·  ^A inbox'; return ;;
        attention) active=Pending ;;
        active) active=Active ;;
        snoozed) active=Snoozed ;;
        recent) active=Recent ;;
    esac
    for tab in Pending Active Snoozed Recent; do
        case "$tab" in
            Pending) count=$pending; icon="$_FZJ_AI" ;;
            Active) count=$agents; icon="$_FZJ_AW" ;;
            Snoozed) count=$snoozed; icon="$_FZJ_AS" ;;
            Recent) count=$recent; icon='󰋚' ;;
        esac
        if [[ "$_FZJ_NARROW" == true && "$tab" != "$active" ]]; then continue; fi
        if [[ "$tab" == "$active" ]]; then
            printf '\033[1;7m'
        else
            printf '\033[0m'
        fi
        if [[ "$_FZJ_WIDE" == true && "$icon" != *[\(\)]* ]]; then printf ' %s' "$icon"; fi
        printf ' %s %s \033[0m' "$tab" "$count"
    done
    if [[ "$_FZJ_NARROW" == true ]]; then printf '  Tab ›'; fi
}

function view_footer() {
    if [[ "$_FZJ_NARROW" == true ]]; then
        printf '^P panel  ? help'
        return
    fi
    case "$1" in
        attention) printf 'Enter jump  ^G ack  ^S snooze' ;;
        snoozed) printf 'Enter jump  ^O resume  ^G ack' ;;
        active) printf 'Enter jump  ^Y mode  Tab next' ;;
        recent) printf 'Enter jump  ^Y mode' ;;
        all) printf 'Enter jump  ^A inbox' ;;
    esac
    printf '  ^P panel  ? help'
}

function empty_preview() {
    if [[ -n "$2" ]]; then
        printf '\n  No matches. Clear your search.\n'
        return
    fi
    if [[ "$_FZJ_CARDS" == true && "$1" != all ]]; then
        printf '\n  \033[38;2;88;91;112m───  \033[38;2;127;132;156m󰇮  \033[38;2;88;91;112m───\033[0m\n'
    fi
    case "$1" in
        attention)
            printf '\n  \033[1;38;2;166;227;161m✓  All caught up\033[0m\n\n'
            local snoozed running
            if read -r _ _ snoozed _ running < "$_FZJ_PICKER_DIR/counts"; then
                printf '  Working   %s\n  Snoozed   %s\n\n' "$running" "$snoozed"
            fi
            printf '  Ctrl-T  View active agents\n'
            ;;
        active) printf '\n  No active agents.\n\n  Start a tracked agent in a tmux pane.\n' ;;
        snoozed) printf '\n  No reminders scheduled.\n\n  Press Ctrl-S on a pending request.\n' ;;
        recent) printf '\n  No cleared requests in open panes.\n' ;;
        all) printf '\n  No sessions found.\n' ;;
    esac
}

function agent_details_preview() {
    local target="$1" fmt slot cwd repo="" stamp epoch event
    cwd="$(tmux display-message -p -t "$target" '#{pane_current_path}')"
    if [[ -n "$cwd" ]]; then
        repo="$(git -C "$cwd" rev-parse --show-toplevel --abbrev-ref HEAD 2>/dev/null)" || repo=""
    fi
    fmt=$'#{session_name}\t#{window_name}\t#{pane_id}\t#{pane_current_command}\t#{@agent_pane_context_project}\t#{@agent_pane_summary}\t#{@agent_pane_activity}\t#{@agent_pane_context_active}\t#{@agent_pane_attention}\t#{@agent_pane_attention_reason}\t#{@agent_pane_snooze_until}\t#{@agent_pane_context_updated_at}\t#{@agent_pane_owner}\t#{?pane_active,#{@agent_context_pr},}\t#{@agent_last_clear}'
    for slot in {0..7}; do fmt+=$'\n'"#{@agent_history_$slot}"; done
    tmux display-message -p -t "$target" "$fmt" | {
        IFS= read -r event || return
        printf '%s\n' "$event"
        while IFS= read -r event; do
            [[ "$event" == ????-??-??\ ??:??:??\ * ]] || continue
            stamp="${event:0:19}"
            epoch="$(date -j -f '%Y-%m-%d %H:%M:%S' "$stamp" +%s 2>/dev/null ||
                date -d "$stamp" +%s 2>/dev/null)" || continue
            printf '%s\t%s\n' "$epoch" "${event:21}"
        done
    } | FZJ_REPO="$repo" awk -v view="$view" -F '\t' -v now="$(date +%s)" '
        function heading(title, hue) {
            printf "\n  \033[1;38;2;%sm%s\033[0m  ",hue,title
            printf "\033[38;2;%sm━━\033[38;2;108;112;134m━━\033[38;2;69;71;90m━━\033[0m\n",hue
        }
        BEGIN {
            hues["input"]="250;179;135"
            hues["review"]="203;166;247"
            hues["done"]="166;227;161"
            hues["blocked"]="243;139;168"
        }
        NR==1 {
            for (i=1;i<=NF;i++) gsub(/[[:cntrl:]]/, " ", $i)
            agent=identity($13,$4)
            state=($8=="1" ? "Working" : ($13!="" ? "Idle" : ""))
            if ($8=="1" && $12>0) state=state " · " fzj_age(now-$12)
            printf "\n  \033[1;38;2;137;180;250m%s\033[0m   %s\n",agent,state
            printf "  \033[38;2;186;194;222m%s / %s  %s\033[0m\n",$1,$2,$3
            if (view=="recent" && $15>0) {
                printf "\n  Cleared %s ago · %s\n",fzj_age(now-$15),state_label($16)
                if ($17!="") printf "  %s\n",reason_label($17)
            }
            if ($5!="" || $6!="" || $7!="") heading("Task","137;180;250")
            if ($5!="") printf "  \033[1m%s\033[0m\n",project_label($5)
            if ($6!="") printf "  %s\n",$6
            if ($7!="") printf "  %s\n",$7
            if (view=="recent" && $9 in hues) printf "\n  Current request"
            if ($9 in hues) printf "\n  \033[1;38;2;%sm%s%s\033[0m   %s\n",hues[$9],state_label($9),($11 ? " (snoozed)" : ""),reason_label($10)
            if (split(ENVIRON["FZJ_REPO"],git,"\n")==2) {
                sub(/^.*\//,"",git[1])
                gsub(/[[:cntrl:]]/," ",git[1])
                heading("Git","166;227;161")
                printf "  󰊢  Worktree  %s\n  󰘬  Branch    %s\n",git[1],git[2]
            }
            if ($14!="") printf "  󰡷  PR / CI   %s\n",$14
            next
        }
        {
            if (NR==2) heading("Timeline","203;166;247")
            gsub(/[[:cntrl:]]/," ",$2)
            split($2,part,/  +/)
            action=part[1]
            kind=part[2]
            reason=part[4]
            sub(/^reason=/,"",reason)
            color=(action~/cleared$/ ? hues["done"] : hues[kind])
            if (!color) color="166;173;200"
            events++
            row[events]=sprintf("\033[38;2;186;194;222m%4s ago\033[0m  \033[38;2;%sm●\033[0m  %s",fzj_age(now-$1),color,event_label(action,kind,reason))
        }
        END {
            for (i=1;i<=events;i++) {
                edge=(i==events ? "╰─" : (i==1 ? "╭─" : "├─"))
                printf "  \033[38;2;108;112;134m%s\033[0m %s\n",edge,row[i]
            }
            if (ENVIRON["_FZJ_FOOTER"]!="true") printf "\n  \033[2mEnter jump   Ctrl-Y terminal\033[0m\n"
        }
    '"$_FZJ_INBOX_AWK_SRC$_FZJ_CMD_AWK_SRC"
}

function preview_label() {
    local mode=Terminal
    if [[ "$1" != all ]]; then mode=History; fi
    if [[ -f "$_FZJ_PREVIEW_FILE" ]]; then
        if [[ "$mode" == History ]]; then mode=Terminal; else mode=History; fi
    fi
    if [[ "$mode" == History && ( "$1" == active || ( "$_FZJ_CARDS" == true && "$1" != all ) ) ]]; then mode=Details; fi
    if [[ "$mode" == History ]] && ! command -v tmux-attention >/dev/null; then
        mode=Terminal
    fi
    printf '%s' "$mode"
}

function select_pane() {
    local fzf_version has_border_styling=false
    local pane target preview_pane preview_min_width client_width preview_window
    local narrow_client=false input_hidden=false
    local initial_view="${12:-all}" list_label

    preview_pane="$1"
    preview_min_width="$2"
    client_width="$(tmux display-message -p '#{client_width}')"

    if [[ "${preview_min_width}" =~ ^[0-9]+$ && "${preview_min_width}" -gt 0 ]]; then
        if [[ "${client_width}" =~ ^[0-9]+$ && "${client_width}" -lt "${preview_min_width}" ]]; then
            narrow_client=true
        fi
    fi

    export _FZJ_NARROW="$narrow_client"
    local -a fzf_args
    # Keep the target and marker generation available to actions but hidden from search.
    fzf_args=(--reverse --ansi --tmux "${3}" --with-nth=3..)

    fzf_version=$(fzf --version | awk '{print $1}')

    if ! fzf_at_least '0.53.0'; then
        echo "tmux-fzf-jump requires fzf >= 0.53.0 (found ${fzf_version})" >&2
        return 1
    fi

    export _FZJ_WIDE=false _FZJ_CARDS=false _FZJ_FOOTER=false
    if [[ "$client_width" =~ ^[0-9]+$ && "$narrow_client" == false ]]; then
        if (( client_width >= 160 )); then _FZJ_WIDE=true; fi
        if (( client_width >= 120 )) && fzf_at_least '0.75.0' && [[ "$initial_view" != all ]]; then
            _FZJ_CARDS=true
            # Reserve the preview and popup margins when aligning the age column.
            local popup_width=80
            if [[ "$3" =~ ^center,([0-9]+)%, ]]; then
                popup_width=$((client_width * BASH_REMATCH[1] / 100))
            fi
            export _FZJ_ROW_WIDTH=$((popup_width * 56 / 100 - 4))
            fzf_args+=(--read0 --gap=0)
        fi
    fi

    if [[ "${narrow_client}" = true ]] && fzf_at_least '0.60.2'; then
        fzf_args+=(--no-input)
        input_hidden=true
    fi

    if fzf_at_least '0.58.0'; then
        if [[ "${input_hidden}" = false ]]; then
            if [[ "$initial_view" == all ]]; then
                fzf_args+=(--input-border --input-label=' Search (? for help) ' --info=inline-right)
            else
                fzf_args+=(--header-first --prompt='   ' --info=inline-right --no-separator)
            fi
        fi
        fzf_args+=(
            --preview-border
        )
        if [[ "$initial_view" != all ]]; then
            fzf_args+=(--list-border=top --highlight-line --pointer='▌'
                --color='header:#89b4fa,prompt:#89b4fa,pointer:#a6e3a1,hl:#f9e2af,hl+:#f9e2af,bg+:#313244,fg+:#cdd6f4,border:#585b70,label:#b4befe,info:#a6adc8')
            if fzf_at_least '0.75.0'; then
                _FZJ_FOOTER=true
                if [[ "$_FZJ_CARDS" == true ]]; then fzf_args+=(--pointer=""); fi
                # Scope the Mocha surfaces to inbox launches on modern fzf.
                fzf_args+=(
                    --color='bg:#181825,fg:#cdd6f4,list-bg:#1e1e2e,gutter:#1e1e2e,bg+:#45475a'
                    --color='input-border:#313244,input-bg:#313244,header-bg:#181825,footer-bg:#181825,preview-bg:#11111b,preview-fg:#cdd6f4'
                )
                # fzf only paints input-bg when the input has its own border.
                if [[ "$input_hidden" == false ]]; then fzf_args+=(--input-border=left); fi
                # shellcheck disable=SC2016  # fzf provides the counts at render time
                fzf_args+=(--info-command='printf "%s/%s" "$FZF_MATCH_COUNT" "$FZF_TOTAL_COUNT"')
            fi
        else
            fzf_args+=(--list-border)
        fi
        has_border_styling=true
    fi
    if [[ "${input_hidden}" = false ]] && fzf_at_least '0.61.0'; then
        fzf_args+=(--ghost 'type to search...')
    fi
    [[ "$has_border_styling" = false ]] && fzf_args+=(--preview-label="$(preview_label "$initial_view")")

    # Keep a preview command registered even when the panel starts closed.
    # Otherwise fzf has no pane preview for the toggle to reveal.
    preview_window="$4"
    if [[ "$initial_view" != all && "$preview_window" == "$default_fzf_preview_window_position" ]]; then
        preview_window='right,44%,wrap'
    fi
    if [[ "$preview_pane" != true || "$narrow_client" == true ]]; then
        preview_window+=",hidden"
    fi
    fzf_args+=(
        --preview "$(shell_quote "$_FZJ_DIR/select_pane.sh") --preview-row {1} {q}"
        --preview-window="$preview_window"
    )

    local session_icon="${5}" window_icon="${6}" pane_icon="${7}" indent="${8}" separator="${9}"
    local highlight_color="${10}" activity_color="${11}"
    local attention_icon_input attention_icon_blocked attention_icon_review attention_icon_done attention_icon_working
    attention_icon_input="$(get_tmux_option '@tmux_attention_icon_input' "${default_attention_icon_input}")"
    attention_icon_blocked="$(get_tmux_option '@tmux_attention_icon_blocked' "${default_attention_icon_blocked}")"
    attention_icon_review="$(get_tmux_option '@tmux_attention_icon_review' "${default_attention_icon_review}")"
    attention_icon_done="$(get_tmux_option '@tmux_attention_icon_done' "${default_attention_icon_done}")"
    attention_icon_working="$(get_tmux_option '@tmux_attention_icon_working' "${default_attention_icon_working}")"

    export _FZJ_SI="${session_icon}" _FZJ_WI="${window_icon}" _FZJ_PI="${pane_icon}"
    export _FZJ_IN="${indent}" _FZJ_SEP="${separator}"
    export _FZJ_HC="${highlight_color}" _FZJ_AC="${activity_color}"
    export _FZJ_AI="${attention_icon_input}" _FZJ_AB="${attention_icon_blocked}"
    export _FZJ_AR="${attention_icon_review}" _FZJ_AD="${attention_icon_done}"
    local idle_icon snoozed_icon
    idle_icon="$(get_tmux_option '@tmux_attention_icon_idle' "${default_attention_icon_idle}")"
    snoozed_icon="$(get_tmux_option '@tmux_attention_icon_snoozed' "${default_attention_icon_snoozed}")"
    export _FZJ_AIDLE="$idle_icon" _FZJ_AS="$snoozed_icon"
    export _FZJ_AW="${attention_icon_working}"
    _FZJ_RECENT="$(get_tmux_option '@fzf_pane_switch_recent-seconds' "${default_recent_seconds}")"
    [[ "${_FZJ_RECENT}" =~ ^[0-9]+$ ]] || _FZJ_RECENT="${default_recent_seconds}"
    export _FZJ_INBOX_AWK="$_FZJ_INBOX_AWK_SRC"
    export _FZJ_RECENT _FZJ_EC="${default_error_color}" _FZJ_CMD_AWK="${_FZJ_CMD_AWK_SRC}"

    _fzj_rows() {
        local cs cw cp view='all'
        if [[ -n "$1" ]]; then
            view="$1"
        elif [[ -n "${_FZJ_VIEW_FILE:-}" && -f "${_FZJ_VIEW_FILE}" ]]; then
            view="$(<"${_FZJ_VIEW_FILE}")"
        fi

        # One display-message for all three current-target fields rather than three.
        IFS=$'\t' read -r cs cw cp <<< "$(tmux display-message -p $'#{session_name}\t#{window_index}\t#{pane_id}')"
        # Optional: hide sessions whose name matches @fzf_pane_switch_exclude-sessions
        # (a glob such as "phone-*"). Empty by default, so nothing is hidden. Lets a
        # caller exclude derived/mirror sessions without this plugin knowing about them.
        local excl_pat; excl_pat="$(get_tmux_option '@fzf_pane_switch_exclude-sessions' '')"
        local -a excl=()
        [ -n "${excl_pat}" ] && excl=(-f "#{?#{m:${excl_pat},#{session_name}},0,1}")

        if [[ "$view" != all ]]; then
            # Attention is pane-scoped, so this view intentionally flattens the
            # hierarchy and includes marked panes even in single-pane windows.
            # Active uses fields 20-23 for turn state, project, start time
            # and activity. Fields 24-25 hold animation settings. The last
            # clear contributes its timestamp, state and reason in fields 26-28.
            tmux list-panes -a "${excl[@]}" -F $'#{session_name}\t#{window_index}\t#{pane_index}\t#{pane_id}\t#{window_name}\t#{pane_current_command}\t#{@agent_pane_attention}\t#{session_id}\t#{@agent_pane_attention_reason}\t#{@pane_name}\t#{@agent_pane_attention_updated_at}\t#{pane_command_running}\t#{pane_command_status}\t#{pane_command_duration}\t#{pane_command_end_time}\t#{@agent_pane_owner}\t#{@agent_pane_summary}\t#{@agent_pane_attention_id}\t#{@agent_pane_snooze_until}\t#{@agent_pane_context_active}\t#{@agent_pane_context_project}\t#{@agent_pane_context_updated_at}\t#{@agent_pane_activity}\t#{?#{==:#{@tmux_attention_working_animation},on},#{E:@tmux_attention_working_spinner},}\t#{@tmux_attention_input_animation}\t#{@agent_last_clear}' | \
                awk -F'\t' -v view="$view" -v working="$_FZJ_AW" -v pane_icon="${_FZJ_PI}" -v sep="${_FZJ_SEP}" -v cur="${cp}" -v hc="${_FZJ_HC}" -v ac="${_FZJ_AC}" -v ai="${_FZJ_AI}" -v ab="${_FZJ_AB}" -v ar="${_FZJ_AR}" -v ad="${_FZJ_AD}" -v ec="${_FZJ_EC}" -v recent="${_FZJ_RECENT}" -v now="$(date +%s)" '
                    BEGIN {
                        cards=(ENVIRON["_FZJ_CARDS"]=="true")
                        icons["snoozed"]=ENVIRON["_FZJ_AS"]
                        colors["snoozed"]="250;179;135"
                        icons["working"]=working
                        icons["idle"]=ENVIRON["_FZJ_AIDLE"]
                        icons["input"]=ai
                        icons["blocked"]=ab
                        icons["review"]=ar
                        icons["done"]=ad
                        colors["working"]="137;180;250"
                        colors["idle"]="166;173;200"
                        colors["input"]=(cards && ac=="249;226;175" ? "250;179;135" : ac)
                        colors["blocked"]=ec
                        colors["review"]="203;166;247"
                        colors["done"]=hc
                    }
                    function card(rank, updated, id, state, age, detail,    glyph,project,color,name,label,width,pad,meta) {
                        glyph=icons[state]
                        if (state=="working" && $24!="") glyph=$24
                        if (glyph=="") glyph=pane_icon
                        color=colors[state]
                        if (state=="input" && $25=="on" && int(now/3)%2) color="255;208;153"
                        name=identity($16,$6)
                        label=state_label(state)
                        if (view=="recent") {
                            label="Cleared · " toupper(substr(state,1,1)) substr(state,2)
                            color="166;173;200"
                        }
                        project=project_label($21!="" ? $21 : ($10!="" ? $10 : $5))
                        if ($21=="" && detail!="" && detail!=$6) {
                            project=reason_label(detail)
                            detail=""
                        }
                        meta=$1 " / " $5
                        if (detail!="" && detail!=$6 && detail!=project) meta=reason_label(detail) "  ·  " meta
                        width=ENVIRON["_FZJ_ROW_WIDTH"]+0
                        pad=width-length(name)-length(label)-length(glyph)-length(age)-7
                        if (pad<1) pad=1
                        printf "%d:%010d:%s:%05d:%05d %s %s ",rank,9999999999-updated,$8,$2,$3,$8 ":" $2 "." $4,id
                        printf "\033[38;2;%sm▌\033[0m \033[1m%s\033[0m  \033[38;2;%sm%s %s\033[0m%*s\033[38;2;186;194;222m%s\033[0m\034",color,name,color,glyph,label,pad,"",age
                        printf "   \033[1m%s\033[0m\034   \033[38;2;186;194;222m%s\033[0m\n",project,meta
                    }
                    END {
                        counts=ENVIRON["_FZJ_PICKER_DIR"] "/counts"
                        print pending+0, agents+0, snoozed+0, cleared+0, busy+0 > counts
                    }
                    function marker_age(updated) {
                        if (updated !~ /^[0-9]+$/ || updated == 0) return ""
                        return fzj_age(now - updated)
                    }'"${_FZJ_INBOX_AWK}${_FZJ_CMD_AWK}"'
                    {
                        if ($20=="1" || $16!="") agents++
                        if ($20=="1") busy++
                        if ($26) cleared++
                        if ($7 ~ /^(input|blocked|review|done)$/) {
                            if ($19) snoozed++
                            else pending++
                        }
                        id = ($18 ~ /^[0-9a-f]+$/) ? $18 : "-"
                        if (view == "active") {
                            if ($20 != "1" && $16 == "") next
                            running = ($20 == "1")
                            status = running ? "working" : "idle"
                            if ($7 in icons && $19 == "") status = $7
                            if ($19) status="snoozed"
                            if (cards) {
                                card(!running,$22+0,"-",status,marker_age($22),($17!="" ? $17 : $23))
                                next
                            }
                            glyph = icons[status] != "" ? icons[status] : pane_icon
                            color = colors[status]
                            project = ($21 != "" ? $21 : $5)
                            task = ($17 != "" ? $17 : ($23 != "" ? $23 : $6))
                            age = (running && $22) ? " · " marker_age($22) : ""
                            printf "%d:%010d:%s:%05d:%05d %s - \033[1;38;2;%sm%s %-7s\033[0m %s  %s \033[2m%s%s\033[0m\n", \
                                !running, 9999999999 - ($22+0), $8, $2, $3, $8 ":" $2 "." $4, color, glyph, status, project, task, $1, age
                            next
                        }
                        if (view == "recent") {
                            if (!$26) next
                            $11=$26
                            $7=$27
                            $9=$28
                            id="-"
                        } else if ((view == "snoozed") != ($19 != "")) next
                    }
                    $7=="input" || $7=="blocked" || $7=="review" || $7=="done" {
                        priority = ($7=="input") ? 0 : (($7=="blocked") ? 1 : (($7=="review") ? 2 : 3))
                        updated = ($11 ~ /^[0-9]+$/) ? $11 : 0
                        if (view == "recent") priority = 0
                        newest = 9999999999 - updated
                        b = ($4==cur) ? "\033[1;38;2;" hc "m" : ""; r = b!="" ? "\033[0m" : ""
                        state_icon = icons[$7] != "" ? icons[$7] : pane_icon
                        color = colors[view=="snoozed" ? "snoozed" : $7]
                        row_icon = "\033[38;2;" color "m" state_icon "\033[0m" b
                        label = $1 " " sep " " $5 " " sep " " (($10 != "") ? $10 : $6)
                        rsn = ($9 != "") ? " \033[2m(" $9 ")\033[0m" : ""
                        age = marker_age(updated)
                        if (view == "snoozed") age = "in " int(($19 > now ? $19-now+59 : 0)/60) "m"
                        if (cards) {
                            state=(view=="snoozed" ? "snoozed" : $7)
                            detail=(view=="recent" ? $9 : ($17!="" ? $17 : $9))
                            card(priority,updated,id,state,age,detail)
                            next
                        }
                        age_text = (age != "") ? " \033[2m" age "\033[0m" : ""
                        cmd = cmd_state($12, $13, $14, $15, $16 != "")
                        printf "%d:%010d:%s:%05d:%05d %s %s %s%s [%s] %s%s%s%s%s%s\n", priority, newest, $8, $2, $3, $8 ":" $2 "." $4, id, b, row_icon, $7, label, r, agent_details($17, ""), rsn, age_text, cmd
                    }' | sort | cut -d' ' -f2-
            return
        fi

        {
            # Sessions sorted by most recently attached (newest first via inverted timestamp).
            # "${excl[@]}" applies the @fzf_pane_switch_exclude-sessions filter when set.
            tmux list-sessions "${excl[@]}" -F $'#{session_last_attached}\t#{session_name}\t#{session_id}' | \
                awk -F'\t' -v icon="${_FZJ_SI}" -v cur="${cs}" -v hc="${_FZJ_HC}" '{
                    ts = 9999999999 - $1
                    b = ($2==cur) ? "\033[1;38;2;" hc "m" : ""; r = b!="" ? "\033[0m" : ""
                    printf "1:%010d:%s:00000:00000:0 %s %s%s %s%s\n", ts, $3, $3, b, icon, $2, r
                }'
            # Always list every window beneath its session — including the sole
            # window of a single-window session — so its activity and
            # tmux-attention marker are never hidden. (Panes below still collapse
            # when a window has only one.)
            tmux list-windows -a "${excl[@]}" -F $'#{session_last_attached}\t#{session_name}\t#{window_index}\t#{window_id}\t#{window_name}\t#{window_panes}\t#{session_windows}\t#{window_activity_flag}\t#{@agent_attention}\t#{session_id}\t#{@agent_attention_reason}\t#{@agent_context_active}\t#{pane_command_running}\t#{pane_command_status}\t#{pane_command_duration}\t#{pane_command_end_time}\t#{@agent_pane_owner}\t#{@agent_context_summary}\t#{@agent_context_pr}' | \
                awk -F'\t' -v indent="${_FZJ_IN}" -v window_icon="${_FZJ_WI}" -v sep="${_FZJ_SEP}" -v cur_s="${cs}" -v cur_w="${cw}" -v hc="${_FZJ_HC}" -v ac="${_FZJ_AC}" -v ai="${_FZJ_AI}" -v ab="${_FZJ_AB}" -v ar="${_FZJ_AR}" -v ad="${_FZJ_AD}" -v aw="${_FZJ_AW}" -v ec="${_FZJ_EC}" -v recent="${_FZJ_RECENT}" -v now="$(date +%s)" '{
                    ts = 9999999999 - $1
                    b = ($2==cur_s && $3==cur_w) ? "\033[1;38;2;" hc "m" : ""; r = b!="" ? "\033[0m" : ""
                    act = ($8=="1") ? " \033[38;2;" ac "m●\033[0m" : ""
                    known = ($9=="input" || $9=="blocked" || $9=="review" || $9=="done")
                    state_icon = known ? (($9=="input") ? ai : (($9=="blocked") ? ab : (($9=="review") ? ar : ad))) : (($12=="1") ? aw : "")
                    row_icon = indent window_icon
                    if (state_icon != "") row_icon = indent "\033[38;2;" ac "m" state_icon "\033[0m" b
                    rsn = (known && $11!="") ? " \033[2m(" $11 ")\033[0m" : ""
                    # Window names are deliberate, stable human labels. Agent context still
                    # controls the working icon, but it does not replace the chosen name.
                    wlbl = $5
                    # A single-pane window has no pane row, so it carries the command
                    # state of that pane (pane formats resolve to the active pane).
                    cmd = ($6 == "1") ? cmd_state($13, $14, $15, $16, $12 == "1" || $17 != "") : ""
                    printf "1:%010d:%s:%05d:00000:1 %s %s%s %s %s %s%s%s%s%s%s\n", ts, $10, $3, $10 ":" $4, b, row_icon, $2, sep, wlbl, r, agent_details($18, $19), act, rsn, cmd
                }'"${_FZJ_CMD_AWK}"
            tmux list-panes -a "${excl[@]}" -F $'#{session_last_attached}\t#{session_name}\t#{window_index}\t#{pane_index}\t#{pane_id}\t#{window_name}\t#{window_panes}\t#{pane_current_command}\t#{pane_unseen_changes}\t#{pane_current_path}\t#{?@agent_pane_snooze_until,,#{@agent_pane_attention}}\t#{session_id}\t#{@agent_pane_attention_reason}\t#{@agent_pane_context_active}\t#{@pane_name}\t#{@agent_pane_context_project}\t#{pane_command_running}\t#{pane_command_status}\t#{pane_command_duration}\t#{pane_command_end_time}\t#{@agent_pane_owner}\t#{@agent_pane_summary}' | \
                awk -F'\t' -v indent="${_FZJ_IN}${_FZJ_IN}" -v pane_icon="${_FZJ_PI}" -v sep="${_FZJ_SEP}" -v cur="${cp}" -v hc="${_FZJ_HC}" -v ac="${_FZJ_AC}" -v ai="${_FZJ_AI}" -v ab="${_FZJ_AB}" -v ar="${_FZJ_AR}" -v ad="${_FZJ_AD}" -v aw="${_FZJ_AW}" -v ec="${_FZJ_EC}" -v recent="${_FZJ_RECENT}" -v now="$(date +%s)" '{
                    agent = ($14 == "1" || $21 != "")
                    if ($7 <= 1) next
                    ts = 9999999999 - $1
                    b = ($5==cur) ? "\033[1;38;2;" hc "m" : ""; r = b!="" ? "\033[0m" : ""
                    act = ($9=="1") ? " \033[38;2;" ac "m●\033[0m" : ""
                    known = ($11=="input" || $11=="blocked" || $11=="review" || $11=="done")
                    state_icon = known ? (($11=="input") ? ai : (($11=="blocked") ? ab : (($11=="review") ? ar : ad))) : (($14=="1") ? aw : "")
                    row_icon = indent pane_icon
                    if (state_icon != "") row_icon = indent "\033[38;2;" ac "m" state_icon "\033[0m" b
                    rsn = (known && $13!="") ? " \033[2m(" $13 ")\033[0m" : ""
                    # A pane running an agent is identified by its ticket; otherwise keep the
                    # existing custom pane name, then the running command.
                    label = $2 " " sep " " (($14=="1" && $16!="") ? $16 : (($15 != "") ? $15 : $8))
                    cmd = cmd_state($17, $18, $19, $20, agent)
                    printf "1:%010d:%s:%05d:%05d:2 %s %s%s %s%s%s%s%s%s\n", ts, $12, $3, $4, $12 ":" $3 "." $5, b, row_icon, label, r, agent_details($22, ""), act, rsn, cmd
                }'"${_FZJ_CMD_AWK}"
        } | sort | cut -d' ' -f2- | sed 's/ / - /'
    }
    # Export get_tmux_option too: the reload() bindings run _fzj_list in a fresh
    # bash, which otherwise lacks it and silently drops the session-exclusion
    # filter after any kill/rename/new/detach action.
    # Keep each record on one line until after sorting. Bash variables cannot
    # hold NULs, so convert the line breaks only when piping records to fzf.
    _fzj_encode() {
        if [[ "$_FZJ_CARDS" == true ]]; then
            tr '\n\034' '\000\n'
        else
            cat
        fi
    }
    _fzj_list() {
        _fzj_rows | _fzj_encode
    }
    export -f _fzj_list _fzj_rows _fzj_encode get_tmux_option

    local _view_state picker_dir
    picker_dir=$(mktemp -d) || return 1
    _view_state="$picker_dir/view"
    export _FZJ_VIEW_FILE="${_view_state}"
    export _FZJ_PREVIEW_FILE="$_view_state.preview"
    export _FZJ_PICKER_DIR="$picker_dir"
    trap 'rm -f "$_FZJ_PICKER_DIR/help" "$_FZJ_PICKER_DIR/counts" "$_FZJ_VIEW_FILE" "$_FZJ_PREVIEW_FILE"; rmdir "$_FZJ_PICKER_DIR"' EXIT

    local initial_list agents
    initial_list="$(_fzj_rows "$initial_view")"
    # Only choose a fallback on entry. Refreshes must never move the user.
    if [[ "$initial_view" == attention && -z "$initial_list" ]]; then
        agents="$(_fzj_rows active)"
        if [[ -n "$agents" ]]; then
            initial_view=active
            initial_list="$agents"
        fi
    fi
    if [[ "$has_border_styling" == true ]]; then
        list_label="$(view_label "$initial_view")"
        fzf_args+=(--list-label="$list_label" --preview-label=" $(preview_label "$initial_view") ")
    fi

    printf '%s\n' "$initial_view" > "$_view_state"
    if [[ "$_FZJ_FOOTER" == true ]]; then
        fzf_args+=(--footer="$(view_footer "$initial_view")")
    fi
    local action_cmd toggle_cmd
    action_cmd="$(shell_quote "${BASH_SOURCE[0]}") --action"
    toggle_cmd="$(shell_quote "${BASH_SOURCE[0]}") --toggle-view $(shell_quote "${_view_state}") $(shell_quote "${has_border_styling}")"

    local inbox_cmd
    inbox_cmd="$(shell_quote "$_FZJ_DIR/select_pane.sh") --inbox"
    if fzf_at_least '0.75.0'; then
        fzf_args+=(--track --id-nth=1 --bind "every(3):transform($inbox_cmd refresh)")
    fi
    fzf_args+=(
        --bind "load:transform($inbox_cmd labels)"
        --header "$(view_header "$initial_view")"
        --bind "?:transform-header($inbox_cmd help)"
        --bind "ctrl-a:transform($toggle_cmd)"
        --bind "ctrl-t:transform($toggle_cmd agents)"
        --bind "tab:transform($toggle_cmd inbox)"
        --bind "shift-tab:transform($toggle_cmd back)"
        --bind "ctrl-y:transform($inbox_cmd preview)"
        --bind "ctrl-o:execute-silent($inbox_cmd resume {1} {2})+reload(bash -c _fzj_list)"
        --bind "ctrl-g:execute-silent($inbox_cmd ack {1} {2})+reload(bash -c _fzj_list)"
        --bind "ctrl-s:execute($inbox_cmd snooze {1} {2})+reload(bash -c _fzj_list)"
        --bind "ctrl-x:execute(${action_cmd} kill {1})+reload(bash -c _fzj_list)"
        --bind "ctrl-r:execute(${action_cmd} rename {1})+reload(bash -c _fzj_list)"
        --bind "ctrl-n:execute(${action_cmd} new {1})+reload(bash -c _fzj_list)"
        --bind "ctrl-d:execute-silent(${action_cmd} detach {1})+reload(bash -c _fzj_list)"
        --bind 'ctrl-p:toggle-preview' --bind 'f2:toggle-preview'
    )

    pane=$(
        if [[ -n "$initial_list" ]]; then printf '%s\n' "$initial_list"; fi |
        _fzj_encode | SHELL="$BASH" fzf "${fzf_args[@]}"
    )

    target="${pane%% *}"

    case "$(target_type "${target}")" in
        session|window)
            tmux switch-client -t "${target}"
            ;;
        pane)
            # switch-client moves to the pane's session; select-window and
            # select-pane ensure focus lands on that exact pane.
            tmux switch-client -t "${target}"
            tmux select-window -t "${target}"
            tmux select-pane -t "${target}"
            ;;
        *)
            # Empty or unrecognized target (e.g. fzf was cancelled with Esc):
            # the picker runs in a popup via `fzf --tmux`, so the client never
            # left the current pane and there's nothing to switch back to.
            ;;
    esac
}

function target_type() {
    local target="${1}"
    case "${target}" in
        \$*:*.*) printf "pane\n" ;;
        \$*:*) printf "window\n" ;;
        \$*) printf "session\n" ;;
        %*) printf "pane\n" ;;
        @*) printf "window\n" ;;
        *) printf "unknown\n" ;;
    esac
}

function action_kill() {
    local target="${1}"
    local type
    type="$(target_type "${target}")"

    case "${type}" in
        session|window|pane) ;;
        *) return 1 ;;
    esac

    printf "Kill %s %s? [y/N]: " "${type}" "${target}"
    local confirm
    read -r confirm
    case "${confirm}" in
        y|Y|yes|YES) ;;
        *) return 0 ;;
    esac

    case "${type}" in
        session) tmux kill-session -t "${target}" ;;
        pane) tmux kill-pane -t "${target}" ;;
        window) tmux kill-window -t "${target}" ;;
    esac
}

function action_rename() {
    local target="${1}"
    local current_name new_name

    case "$(target_type "${target}")" in
        session)
            current_name=$(tmux display-message -p -t "${target}" '#{session_name}')
            printf "Rename session [%s]: " "${current_name}"
            read -r new_name
            [[ -n "${new_name}" ]] && tmux rename-session -t "${target}" "${new_name}"
            ;;
        pane)
            current_name=$(tmux display-message -p -t "${target}" '#{@pane_name}')
            printf "Rename pane [%s]: " "${current_name}"
            read -r new_name
            if [[ -n "${new_name}" ]]; then
                tmux set-option -p -t "${target}" @pane_name "${new_name}"
                tmux select-pane -t "${target}" -T "${new_name}"
            fi
            ;;
        window)
            current_name=$(tmux display-message -p -t "${target}" '#{window_name}')
            printf "Rename window [%s]: " "${current_name}"
            read -r new_name
            [[ -n "${new_name}" ]] && tmux rename-window -t "${target}" "${new_name}"
            ;;
    esac
}

function action_new() {
    local target="${1}"
    local session_name new_name

    case "$(target_type "${target}")" in
        session)
            printf "New session name: "
            read -r new_name
            [[ -n "${new_name}" ]] && tmux new-session -d -s "${new_name}"
            ;;
        pane)
            tmux split-window -t "${target}" -d
            ;;
        window)
            session_name=$(tmux display-message -p -t "${target}" '#{session_name}')
            printf "New window name: "
            read -r new_name
            if [[ -n "${new_name}" ]]; then
                tmux new-window -t "${session_name}:" -n "${new_name}" -d
            else
                tmux new-window -t "${session_name}:" -d
            fi
            ;;
    esac
}

function action_detach() {
    local target="${1}"
    [[ "$(target_type "${target}")" = "session" ]] && tmux detach-client -s "${target}"
}

function run_action() {
    local action="${1}"
    local target="${2}"

    [[ -n "${target}" ]] || return 0

    case "${action}" in
        kill) action_kill "${target}" ;;
        rename) action_rename "${target}" ;;
        new) action_new "${target}" ;;
        detach) action_detach "${target}" ;;
        *) return 1 ;;
    esac
}

function usage() {
    cat <<EOF
Usage:
  ${0##*/} [--version|--fixture|--fixture-fzf|--test]
  ${0##*/} [--view all|attention|active|snoozed|recent] [--test]
  ${0##*/} --action <kill|rename|new|detach> <target>
  ${0##*/} <preview-pane> <preview-min-width> <fzf-window-position> <preview-window-position> <session-icon> <window-icon> <pane-icon> <indent> <separator> <highlight-color> <activity-color>

Run with no arguments to resolve the @fzf_pane_switch_* options, the same way
the key binding does. Passing all eleven positionally overrides that.
EOF
}

function print_toggle_view_action() {
    local state_file="${1}" has_border_styling="${2}" current_view next_view

    [[ -f "${state_file}" && ! -L "${state_file}" ]] || return 1
    current_view="$(<"${state_file}")"
    case "$current_view:${3:-}" in
        active:back) next_view=attention ;;
        snoozed:back) next_view=active ;;
        recent:back) next_view=snoozed ;;
        attention:back) next_view=recent ;;
        *:agents|attention:inbox) next_view=active ;;
        active:inbox) next_view=snoozed ;;
        snoozed:inbox) next_view=recent ;;
        recent:inbox|all:*) next_view=attention ;;
        attention:*|active:*|snoozed:*|recent:*) next_view=all ;;
        *) return 1 ;;
    esac

    printf '%s\n' "$next_view" > "$state_file"
    if [[ -n "$_FZJ_PICKER_DIR" ]]; then
        rm -f "$_FZJ_PICKER_DIR/help"
        if [[ "$current_view" == all || "$next_view" == all ]]; then
            rm -f "$_FZJ_PREVIEW_FILE"
        fi
    fi
    # Apply labels before reload so even an empty result redraws the header.
    printf 'change-header(%s)' "$(view_header "$next_view")"
    if [[ "$has_border_styling" == true ]]; then
        printf '+change-list-label(%s)' "$(view_label "$next_view")"
    fi
    if [[ "$_FZJ_FOOTER" == true ]]; then
        printf '+change-footer(%s)' "$(view_footer "$next_view")"
    fi
    printf '+change-preview-label( %s )+reload(bash -c _fzj_list)\n' "$(preview_label "$next_view")"
}

function vercomp() {
  local v1="$1"
  local v2="$2"

  IFS='.' read -r -a ver1 <<< "$v1"
  IFS='.' read -r -a ver2 <<< "$v2"

  for i in 0 1 2; do
    local num1="${ver1[i]:-0}"
    local num2="${ver2[i]:-0}"
    # Strip any non-numeric suffix (e.g. a packager's "0.65.1-1") so the
    # arithmetic comparison below never chokes on a build-metadata tag.
    num1="${num1%%[!0-9]*}"; num1="${num1:-0}"
    num2="${num2%%[!0-9]*}"; num2="${num2:-0}"

    if (( num1 > num2 )); then
      return 1
    elif (( num1 < num2 )); then
      return 2
    fi
  done

  return 0
}

# True when the detected fzf version (${fzf_version}, a local of the calling
# select_pane, visible here via bash dynamic scoping) is >= the given minimum.
# vercomp returns 1 only when its first argument is the newer version.
function fzf_at_least() {
    vercomp "$1" "${fzf_version}"
    [[ $? -ne 1 ]]
}

function print_fixture() {
    local session_icon="${default_session_icon}" window_icon="${default_window_icon}" pane_icon="${default_pane_icon}"
    local indent="${default_indent}" separator="${default_separator}"
    local highlight_color="${default_highlight_color}" activity_color="${default_activity_color}"
    local reset=$'\033[0m'
    local highlight=$'\033[1;38;2;166;227;161m'
    local activity=$'\033[38;2;249;226;175m'
    local dim=$'\033[2m'

    printf "\$1 %s%s workspace%s\n" "${highlight}" "${session_icon}" "${reset}"
    printf "@1 %s workspace %s dashboard%s %s●%s\n" "${highlight}${indent}${activity}${default_attention_icon_input}${reset}${highlight}" "${separator}" "${reset}" "${activity}" "${reset}"
    printf "%%1 %s workspace %s api-agent%s %s(task_running)%s\n" "${highlight}${indent}${indent}${activity}${default_attention_icon_input}${reset}${highlight}" "${separator}" "${reset}" "${dim}" "${reset}"
    printf "%%2 %s workspace %s codex\n" "${indent}${indent}${activity}${default_attention_icon_working}${reset}" "${separator}"
    printf "%%3 %s workspace %s fish\n" "${indent}${indent}${pane_icon}" "${separator}"
    printf "@2 %s project %s api %s(approval_required)%s\n" "${indent}${window_icon}" "${separator}" "${dim}" "${reset}"
    printf "@3 %s project %s review\n" "${indent}${activity}${default_attention_icon_review}${reset}" "${separator}"
    printf "@5 %s project %s active-agent\n" "${indent}${activity}${default_attention_icon_working}${reset}" "${separator}"
    printf "\$2 %s archive\n" "${session_icon}"
    printf "@4 %s archive %s done\n" "${indent}${window_icon}" "${separator}"
}

if [[ "${1:-}" == '--version' ]]; then
    cat "${_FZJ_DIR}/VERSION"
    exit
fi

if [[ "${1:-}" == '--fixture' ]]; then
    print_fixture
    exit
fi

if [[ "${1:-}" == '--fixture-fzf' ]]; then
    print_fixture | fzf --ansi --with-nth=2.. --reverse
    exit
fi

if [[ "${1:-}" == '--toggle-view' ]]; then
    if [[ $# -ne 3 && $# -ne 4 ]]; then
        usage >&2
        exit 2
    fi
    print_toggle_view_action "$2" "$3" "${4:-}"
    exit
fi

command -v tmux >/dev/null 2>&1 || { echo "tmux not found"; exit 1; }

if [[ "$1" == --preview-row || "$1" == --inbox ]]; then
    view="$(cat "$_FZJ_VIEW_FILE")" || exit 1
    if [[ "$1" == --preview-row ]]; then
        if [[ -z "$2" || "$FZF_MATCH_COUNT" == 0 ]]; then
            empty_preview "$view" "$3"
            exit 0
        fi
        mode="$(preview_label "$view")"
        if [[ "$mode" == Details ]]; then
            agent_details_preview "$2"
            exit
        fi
        if [[ "$mode" == History && "$2" == *%* ]]; then
            tmux-attention why --target "$2" && exit 0
        fi
        lines="${FZF_PREVIEW_LINES:-30}"
        tmux capture-pane -ep -S "-$lines" -t "$2" |
            awk '{a[NR]=$0; if ($0 ~ /[^ \t]/) last=NR} END {for(i=1;i<=last;i++) print a[i]}' |
            tail -n "$lines"
        exit
    fi
    case "$2" in
        labels)
            if [[ "$view" != all && ! -f "$_FZJ_PICKER_DIR/help" ]]; then
                printf 'change-header(%s)+refresh-preview\n' "$(view_header "$view")"
            fi
            ;;
        refresh)
            # Only refresh inbox views while the picker is open.
            [[ "$view" == all ]] || echo 'reload-sync(bash -c _fzj_list)'
            ;;
        help)
            view_header "$view"
            if [[ -f "$_FZJ_PICKER_DIR/help" ]]; then
                rm -f "$_FZJ_PICKER_DIR/help"
            else
                touch "$_FZJ_PICKER_DIR/help"
                printf '\n%b\n' '  ctrl-a : all / attention\n  tab    : next view   shift-tab : previous\n  ctrl-t : active agents\n  ctrl-g : acknowledge\n  ctrl-s : snooze\n  ctrl-o : resume snoozed request\n  ctrl-y : details or history / terminal\n  ctrl-x : kill\n  ctrl-r : rename\n  ctrl-n : new\n  ctrl-d : detach\n  ctrl-p / F2 : show or hide preview panel\n  ?      : close'
            fi
            ;;
        preview)
            if [[ -f "$_FZJ_PREVIEW_FILE" ]]; then
                rm -f "$_FZJ_PREVIEW_FILE"
            else
                touch "$_FZJ_PREVIEW_FILE"
            fi
            printf 'change-preview-label( %s )+refresh-preview\n' "$(preview_label "$view")"
            ;;
        resume)
            [[ "$view" == snoozed && "$4" =~ ^[0-9a-f]+$ && "$3" == *%* ]] || exit 0
            deadline="$(tmux show-options -pqv -t "$3" @agent_pane_snooze_until)"
            [[ "$deadline" =~ ^[0-9]+$ ]] || exit 0
            TMUX_ATTENTION_OWNER='' tmux-attention wake --target "$3" --marker-id "$4" --until "$deadline" ||
                tmux display-message 'Could not resume request. Check tmux-attention version.'
            ;;
        ack|snooze)
            [[ "$view" == attention || "$view" == snoozed ]] || exit 0
            [[ "$4" =~ ^[0-9a-f]+$ && "$3" == *%* ]] || exit 0
            args=("$2" --target "$3" --marker-id "$4")
            if [[ "$2" == snooze ]]; then
                printf 'Snooze   1) 5m   2) 15m   3) 30m   4) 1h   Esc) cancel  '
                read -rsn1 choice || exit 0
                case "$choice" in
                    1) minutes=5 ;;
                    2) minutes=15 ;;
                    3) minutes=30 ;;
                    4) minutes=60 ;;
                    *) exit 0 ;;
                esac
                args+=(--minutes "$minutes")
            fi
            TMUX_ATTENTION_OWNER='' tmux-attention "${args[@]}" ||
                tmux display-message 'Attention action failed. Check tmux-attention version.'
            ;;
    esac
    exit 0
fi

if [[ "${1:-}" == '--action' ]]; then
    if [[ $# -ne 3 ]]; then
        usage >&2
        exit 2
    fi
    run_action "${2}" "${3}"
    exit
fi

command -v fzf >/dev/null 2>&1 || { echo "fzf not found"; exit 1; }

initial_view='all'
if [[ "${1:-}" == '--view' ]]; then
    if [[ $# -lt 2 ]]; then
        usage >&2
        exit 2
    fi
    initial_view="${2}"
    shift 2
elif [[ "${1:-}" == --view=* ]]; then
    initial_view="${1#--view=}"
    shift
fi

case "${initial_view}" in
    all|attention|active|snoozed|recent) ;;
    *)
        printf 'Unknown picker view: %s\n' "${initial_view}" >&2
        usage >&2
        exit 2
        ;;
esac

# --test is an alias of the no-argument invocation: both resolve the
# @fzf_pane_switch_* options exactly as select_pane.tmux does when it builds the
# key binding, so running this script directly and pressing the bound key render
# identically. Eleven arguments come from select_pane.tmux and pass through
# positionally unchanged.
if [[ $# -eq 0 || "${1:-}" == '--test' ]]; then
    resolve_fzj_options
    resolved_args=()
    while IFS= read -r resolved_arg; do
        resolved_args+=("${resolved_arg}")
    done < <(fzj_option_args)
    select_pane "${resolved_args[@]}" "${initial_view}"
elif [[ $# -eq 11 ]]; then
    select_pane "$@" "${initial_view}"
else
    usage >&2
    exit 2
fi
